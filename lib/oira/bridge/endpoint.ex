defmodule Oira.Bridge.Endpoint do
  @moduledoc """
  Phoenix Endpoint for Oira Open Core (LiveView Showcase, WebRTC Live Eyes, REST API).
  """

  use Phoenix.Endpoint, otp_app: :oira

  @session_options [
    store: :cookie,
    key: "_oira_live_session",
    signing_salt: "7zLxECTZQddNmyRVbjC8qk4R4ZfxrR7k",
    same_site: "Lax",
    secure: false
  ]

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false

  socket "/video/socket", OiraWeb.VideoSocket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false

  plug Plug.Static,
    at: "/",
    from: :oira,
    gzip: not code_reloading?,
    only: OiraWeb.static_paths(),
    raise_on_missing_only: code_reloading?

  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
  end

  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options

  plug CORSPlug,
    origin: ["*"],
    methods: ["GET", "POST", "PUT", "DELETE", "OPTIONS"],
    headers: ["*"]

  plug Oira.Bridge.Router
end
