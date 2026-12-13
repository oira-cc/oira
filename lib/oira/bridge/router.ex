defmodule Oira.Bridge.Router do
  @moduledoc """
  Phoenix Router for Oira Open Core.
  """

  use OiraWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug :fetch_session
  end

  pipeline :api_viewer do
    plug Oira.Bridge.Plugs.RequireAccess, :viewer
  end

  pipeline :api_controller do
    plug Oira.Bridge.Plugs.RequireAccess, :controller
  end

  pipeline :api_admin do
    plug Oira.Bridge.Plugs.RequireAccess, :admin
  end

  pipeline :api_valid_grant do
    plug Oira.Bridge.Plugs.RequireAccess, :valid
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OiraWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug OiraWeb.AccessAuth, :store_return_to
  end

  pipeline :media_viewer do
    plug :fetch_session
    plug Oira.Bridge.Plugs.RequireAccess, :viewer
  end

  # Authenticated camera snapshots (viewer+)
  scope "/", Oira.Bridge do
    pipe_through :media_viewer
    get "/snapshots/*path", MediaController, :snapshot
  end

  # Read-only API routes
  scope "/api", Oira.Bridge do
    pipe_through [:api, :api_viewer]

    get "/state", StateController, :index
    get "/state/head", StateController, :head
    get "/state/motors", StateController, :motors
    get "/state/diagnostics", StateController, :diagnostics
  end

  # Motion APIs
  scope "/api", Oira.Bridge do
    pipe_through [:api, :api_controller]

    post "/move/head", MotionController, :head
    post "/move/look_at", MotionController, :look_at
    post "/move/body", MotionController, :body
    post "/move/antennas", MotionController, :antennas
    post "/move/center", MotionController, :center
  end

  # Safety & OS switching (admin only)
  scope "/api", Oira.Bridge do
    pipe_through [:api, :api_admin]

    post "/arm", SafetyController, :arm
    post "/disarm", SafetyController, :disarm
    post "/companion/switch_os", SystemController, :switch_os
  end

  # Safety exception: any live grant may trigger emergency stop
  scope "/api", Oira.Bridge do
    pipe_through [:api, :api_valid_grant]

    post "/emergency_stop", SafetyController, :emergency_stop
  end

  # Hugging Face OAuth callback
  scope "/", Oira.Bridge do
    pipe_through :browser
    get "/api/hf-auth/oauth/callback", SystemController, :hf_oauth_callback
  end

  # Public access entry & token/PIN redemption
  scope "/", OiraWeb do
    pipe_through :browser

    live_session :access_public do
      live "/access", AccessLive, :index
    end

    get "/access/link/:token", AccessController, :redeem_link
    get "/access/redeem", AccessController, :redeem_link
    post "/access/pin", AccessController, :redeem_pin
  end

  # Main Oira Live Showcase UI
  scope "/", OiraWeb do
    pipe_through :browser

    @metrics_hook {OiraWeb.Live.Hooks.SystemMetricsHook, :default}
    @viewer_hooks [@metrics_hook, {OiraWeb.AccessAuth, :require_viewer}]

    live_session :showcase, on_mount: @viewer_hooks do
      live "/", ShowcaseLive, :index
      live "/showcase", ShowcaseLive, :index
    end
  end
end
