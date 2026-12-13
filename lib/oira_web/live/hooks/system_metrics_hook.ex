defmodule OiraWeb.Live.Hooks.SystemMetricsHook do
  @moduledoc """
  Global on_mount hook for system metrics.

  Attaches to all LiveViews in a live_session to provide real-time
  CPU, RAM, temperature data from the Pi4.

  Uses `attach_hook` to intercept handle_info for ALL LiveViews automatically.
  No per-LiveView handler needed!

  ## Usage in router

      live_session :default, on_mount: {OiraWeb.Live.Hooks.SystemMetricsHook, :default} do
        live "/page", PageLive
      end

  ## In LiveView

  The hook automatically subscribes, attaches a handler, and provides @system_metrics assign.
  No additional code needed in your LiveView!

  """

  import Phoenix.LiveView
  import Phoenix.Component

  @pubsub_topic "system:metrics"

  def on_mount(:default, _params, _session, socket) do
    socket = if connected?(socket) do
      # Subscribe to metrics updates
      Phoenix.PubSub.subscribe(Oira.PubSub, @pubsub_topic)

      # Attach hook to handle metrics for ALL LiveViews automatically
      # This is the LiveView 1.1 pattern for cross-cutting concerns.
      # :halt — the metrics message is fully handled here; leaking it with
      # :cont forces every view to carry a boilerplate ignore clause and
      # crashes any view that forgot one (FunctionClauseError once a second).
      attach_hook(socket, :system_metrics_handler, :handle_info, fn
        {:system_metrics, metrics}, socket ->
          {:halt, assign(socket, :system_metrics, metrics)}
        _other_msg, socket ->
          {:cont, socket}
      end)
    else
      socket
    end

    # Get initial metrics
    initial_metrics = try do
      Oira.SystemMetrics.get()
    catch
      :exit, _ -> default_metrics()
    end

    {:cont, assign(socket, :system_metrics, initial_metrics)}
  end

  defp default_metrics do
    %{
      cpu_percent: 0.0,
      mem_percent: 0.0,
      mem_used_mb: 0,
      mem_total_mb: 0,
      temperature_c: 0.0,
      cpu_freq_mhz: 0,
      throttling: false,
      load_1m: 0.0,
      beam_total_mb: 0,
      is_pi4: false
    }
  end
end
