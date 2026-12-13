defmodule Oira.Bridge.MediaController do
  @moduledoc """
  Authenticated media controller for explicit on-demand camera snapshots
  (`/snapshots/*`) behind `:viewer` access control and path-traversal guards.
  """

  use OiraWeb, :controller

  import Plug.Conn

  alias Oira.Storage

  @spec snapshot(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def snapshot(conn, %{"path" => segments}) do
    serve_contained(conn, Storage.snapshots_dir(), segments)
  end

  defp serve_contained(conn, root_dir, segments) when is_list(segments) do
    case resolve_safe_path(root_dir, segments) do
      {:ok, full_path} ->
        if File.regular?(full_path) do
          content_type = MIME.from_path(full_path)

          conn
          |> put_resp_header("cache-control", "private, no-store")
          |> put_resp_header("x-content-type-options", "nosniff")
          |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
          |> put_resp_content_type(content_type)
          |> send_file(200, full_path)
        else
          send_resp(conn, 404, "not found")
        end

      :error ->
        send_resp(conn, 400, "invalid path")
    end
  end

  defp serve_contained(conn, _root_dir, _segments), do: send_resp(conn, 400, "invalid path")

  @doc false
  @spec resolve_safe_path(String.t(), [String.t()]) :: {:ok, String.t()} | :error
  def resolve_safe_path(_root_dir, []), do: :error

  def resolve_safe_path(root_dir, segments) when is_list(segments) do
    if Enum.any?(segments, &unsafe_segment?/1) do
      :error
    else
      root = Path.expand(root_dir)
      target = Path.expand(Path.join([root | segments]))

      linked? =
        segments
        |> Enum.scan(root, &Path.join(&2, &1))
        |> Enum.any?(fn path ->
          case File.lstat(path) do
            {:ok, %File.Stat{type: :symlink}} -> true
            _ -> false
          end
        end)

      if not linked? and String.starts_with?(target, root <> "/") do
        {:ok, target}
      else
        :error
      end
    end
  end

  defp unsafe_segment?(seg) when is_binary(seg) do
    seg == "" or seg in [".", ".."] or String.contains?(seg, ["/", "\\", <<0>>])
  end

  defp unsafe_segment?(_), do: true
end
