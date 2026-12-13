defmodule OiraWeb.AccessAuth do
  @moduledoc """
  Browser and LiveView authorization backed by `Oira.Access`.
  """

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, push_navigate: 2, redirect: 2]
  import Plug.Conn

  alias Oira.Access
  alias Oira.Access.Grant

  @access_prefix "/access"
  @cert_prefix "/cert"

  def init(action), do: action

  def call(conn, :store_return_to) do
    if conn.method in ["GET", "HEAD"] and not public_path?(conn.request_path) do
      put_session(conn, "access_return_to", request_target(conn))
    else
      conn
    end
  end

  def call(conn, required_role)
      when required_role in [:require_viewer, :require_controller, :require_admin] do
    role = role_for_hook(required_role)

    case verified_session(conn) do
      {:ok, grant} ->
        if Grant.role_allows?(grant.role, role) do
          assign(conn, :access_grant, grant)
        else
          redirect_browser(conn)
        end

      {:error, _reason} ->
        redirect_browser(conn)
    end
  end

  def on_mount(hook, _params, session, socket)
      when hook in [:require_viewer, :require_controller, :require_admin] do
    required_role = role_for_hook(hook)

    case verified_session(session) do
      {:ok, grant} ->
        if Grant.role_allows?(grant.role, required_role) do
          socket =
            socket
            |> Phoenix.Component.assign(:access_grant, grant)
            |> attach_revocation_hook(grant)

          {:cont, socket}
        else
          halt_to_access(socket, session)
        end

      {:error, _reason} ->
        halt_to_access(socket, session)
    end
  end

  @spec safe_return_to(term(), String.t()) :: String.t()
  def safe_return_to(value, default \\ nil)

  def safe_return_to("/" <> rest = value, _default) when is_binary(rest) do
    if String.starts_with?(value, "//"), do: Oira.Edition.home_path(), else: value
  end

  def safe_return_to(_value, nil), do: Oira.Edition.home_path()
  def safe_return_to(_value, default), do: default

  @spec access_path(map()) :: String.t()
  def access_path(session) do
    return_to = session |> Map.get("access_return_to", "/") |> safe_return_to()
    "/access?" <> URI.encode_query(%{"return_to" => return_to})
  end

  @doc """
  Verify a Phoenix Socket connection using either a bearer `params["token"]`
  or the signed browser session cookie from `connect_info[:session]`.
  """
  @spec verify_socket(map(), map(), Grant.role() | :valid) :: {:ok, Grant.t()} | :error
  def verify_socket(params, connect_info, required_role)
      when is_map(params) and is_map(connect_info) and
             required_role in [:viewer, :controller, :admin, :valid] do
    result =
      case Map.get(params, "token") do
        raw_token when is_binary(raw_token) and raw_token != "" ->
          Access.verify(raw_token)

        _ ->
          case Map.get(connect_info, :session) do
            session when is_map(session) -> verified_session(session)
            _ -> {:error, :invalid}
          end
      end

    case result do
      {:ok, %Grant{} = grant} ->
        if required_role == :valid or Grant.role_allows?(grant.role, required_role) do
          {:ok, grant}
        else
          :error
        end

      {:error, _reason} ->
        :error
    end
  end

  def verify_socket(_params, _connect_info, _required_role), do: :error

  @doc """
  Canonical Phoenix Socket ID for a grant, enabling immediate disconnect on revocation.
  """
  @spec socket_id(Grant.t() | %{assigns: map()}) :: String.t() | nil
  def socket_id(%Grant{id: id}) when is_binary(id), do: "access_socket:#{id}"
  def socket_id(%{assigns: %{access_grant: %Grant{id: id}}}), do: "access_socket:#{id}"
  def socket_id(_), do: nil

  defp verified_session(%Plug.Conn{} = conn) do
    verify_session_values(get_session(conn, "access_grant_id"), get_session(conn, "access_token"))
  end

  defp verified_session(session) when is_map(session) do
    verify_session_values(session["access_grant_id"], session["access_token"])
  end

  defp verify_session_values(grant_id, raw_token)
       when is_binary(grant_id) and is_binary(raw_token) do
    case Access.verify(raw_token) do
      {:ok, %Grant{id: ^grant_id} = grant} -> {:ok, grant}
      {:ok, %Grant{}} -> {:error, :invalid}
      {:error, _reason} = error -> error
    end
  end

  defp verify_session_values(_grant_id, _raw_token), do: {:error, :invalid}

  defp attach_revocation_hook(socket, grant) do
    if connected?(socket) do
      :ok = Phoenix.PubSub.subscribe(Oira.PubSub, "access:revoked")

      attach_hook(socket, :access_revocation, :handle_info, fn
        {:revoked, grant_id}, socket when grant_id == grant.id ->
          {:halt, push_navigate(socket, to: "/access")}

        _message, socket ->
          {:cont, socket}
      end)
    else
      socket
    end
  end

  defp halt_to_access(socket, session) do
    {:halt, redirect(socket, to: access_path(session))}
  end

  defp redirect_browser(conn) do
    conn
    |> Phoenix.Controller.redirect(to: access_path(conn.private.plug_session))
    |> halt()
  end

  defp request_target(conn) do
    case conn.query_string do
      "" -> conn.request_path
      query -> conn.request_path <> "?" <> query
    end
  end

  defp public_path?(@access_prefix <> _rest), do: true
  defp public_path?(@cert_prefix <> _rest), do: true
  defp public_path?(_path), do: false

  defp role_for_hook(:require_viewer), do: :viewer
  defp role_for_hook(:require_controller), do: :controller
  defp role_for_hook(:require_admin), do: :admin
end
