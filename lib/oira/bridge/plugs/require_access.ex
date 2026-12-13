defmodule Oira.Bridge.Plugs.RequireAccess do
  @moduledoc """
  Requires a live bearer or session grant for an API request.
  """

  import Plug.Conn

  alias Oira.Access
  alias Oira.Access.Grant

  @roles [:viewer, :controller, :admin, :valid]

  def init(role) when role in @roles, do: role

  def call(conn, required_role) do
    case grant_from_conn(conn) do
      {:ok, grant} ->
        if authorized_role?(grant.role, required_role) do
          assign(conn, :access_grant, grant)
        else
          reject(conn, 403, "forbidden")
        end

      {:error, _reason} ->
        reject(conn, 401, "unauthorized")
    end
  end

  @doc false
  def grant_from_conn(conn) do
    case bearer_token(conn) do
      {:ok, raw_token} ->
        verify_token(raw_token, nil)

      :none ->
        verify_token(get_session(conn, "access_token"), get_session(conn, "access_grant_id"))

      :invalid ->
        {:error, :invalid}
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      [] -> :none
      ["Bearer " <> raw_token] when raw_token != "" -> {:ok, raw_token}
      _headers -> :invalid
    end
  end

  defp verify_token(raw_token, expected_id) when is_binary(raw_token) do
    case Access.verify(raw_token) do
      {:ok, %Grant{} = grant} when is_nil(expected_id) or grant.id == expected_id -> {:ok, grant}
      {:ok, %Grant{}} -> {:error, :invalid}
      {:error, _reason} = error -> error
    end
  end

  defp verify_token(_raw_token, _expected_id), do: {:error, :invalid}

  defp authorized_role?(actual, required), do: Grant.role_permits?(actual, required)

  defp reject(conn, status, error) do
    body = Jason.encode!(%{"error" => error})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end
end
