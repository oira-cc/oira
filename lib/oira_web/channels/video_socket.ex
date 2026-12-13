defmodule OiraWeb.VideoSocket do
  @moduledoc """
  Phoenix Socket for video WebRTC signaling.

  Handles WebRTC SDP offer/answer and ICE candidate exchange
  for the video streaming pipeline.
  """

  use Phoenix.Socket

  require Logger

  alias OiraWeb.AccessAuth

  # Channels
  channel "video:*", OiraWeb.VideoChannel

  @impl true
  def connect(params, socket, connect_info) do
    case AccessAuth.verify_socket(params, connect_info, :viewer) do
      {:ok, grant} ->
        Logger.info("[VideoSocket] Client connected (grant=#{grant.id})")
        {:ok, assign(socket, :access_grant, grant)}

      :error ->
        Logger.warning("[VideoSocket] Rejected unauthorized connection")
        :error
    end
  end

  @impl true
  def id(socket), do: AccessAuth.socket_id(socket)
end
