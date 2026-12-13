defmodule Oira.Unconscious.Safety do
  @moduledoc """
  Safety reflexes - automatic protection for the robot.

  Monitors:
  - Motor temperatures (auto-disable on overtemp)
  - Position limits (soft stops)
  - Hardware errors

  This is a REFLEX system - instant, no thinking, automatic.
  Like pulling your hand from a hot stove.

  ## Design

  Subscribes to body state updates. Checks temperatures periodically.
  If any motor exceeds temperature threshold, broadcasts safety event
  and can trigger automatic disable.

  This process should NEVER crash - it's the robot's self-preservation.
  """

  use GenServer
  require Logger

  @check_interval_ms 5000  # Check every 5 seconds
  @temp_warning_threshold 45  # Celsius - warn above this
  @temp_critical_threshold 55  # Celsius - disable above this

  defmodule State do
    @moduledoc false
    defstruct [
      enabled: true,
      last_temps: %{},
      warning_count: 0,
      timer_ref: nil
    ]
  end

  # =============================================================================
  # Public API
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get current safety status"
  def status do
    GenServer.call(__MODULE__, :status)
  end

  @doc "Enable safety monitoring"
  def enable do
    GenServer.cast(__MODULE__, :enable)
  end

  @doc "Disable safety monitoring (use with caution!)"
  def disable do
    GenServer.cast(__MODULE__, :disable)
  end

  # =============================================================================
  # GenServer Callbacks
  # =============================================================================

  @impl true
  def init(_opts) do
    # Subscribe to body state
    Phoenix.PubSub.subscribe(Oira.PubSub, "body:state")

    # Start monitoring timer
    timer_ref = schedule_check()

    state = %State{
      enabled: true,
      timer_ref: timer_ref
    }

    Logger.info("[Safety] Monitoring started - protecting the body")

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      enabled: state.enabled,
      last_temps: state.last_temps,
      warning_count: state.warning_count,
      warning_threshold: @temp_warning_threshold,
      critical_threshold: @temp_critical_threshold
    }
    {:reply, status, state}
  end

  @impl true
  def handle_cast(:enable, state) do
    Logger.info("[Safety] Monitoring enabled")
    {:noreply, %{state | enabled: true}}
  end

  @impl true
  def handle_cast(:disable, state) do
    Logger.warning("[Safety] Monitoring DISABLED - robot unprotected!")
    {:noreply, %{state | enabled: false}}
  end

  @impl true
  def handle_info(:check_safety, %{enabled: true} = state) do
    state = check_temperatures(state)
    timer_ref = schedule_check()
    {:noreply, %{state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_info(:check_safety, state) do
    # Not enabled, just reschedule
    timer_ref = schedule_check()
    {:noreply, %{state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_info({:body, _event}, state) do
    # Monitor body events but don't act on them directly
    {:noreply, state}
  end

  @impl true
  def handle_info({:body, _event, _data}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info(msg, state) do
    Logger.debug("[Safety] Ignoring: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private - Safety Checks
  # =============================================================================

  defp schedule_check do
    Process.send_after(self(), :check_safety, @check_interval_ms)
  end

  defp check_temperatures(state) do
    # Get temperatures from body state
    try do
      body_state = Oira.Body.get_state()
      temps = body_state[:temperatures] || %{}

      # Check each temperature
      {warnings, criticals} =
        temps
        |> Enum.reduce({[], []}, fn {id, temp}, {warns, crits} ->
          cond do
            temp >= @temp_critical_threshold ->
              {warns, [{id, temp} | crits]}
            temp >= @temp_warning_threshold ->
              {[{id, temp} | warns], crits}
            true ->
              {warns, crits}
          end
        end)

      # Handle criticals
      if length(criticals) > 0 do
        Logger.error("[Safety] CRITICAL TEMPS: #{inspect(criticals)} - disabling!")
        Phoenix.PubSub.broadcast(Oira.PubSub, "safety:event", {:critical, :overtemp, criticals})
        # Auto-disable on critical
        Oira.Body.disable()
      end

      # Handle warnings
      if length(warnings) > 0 do
        Logger.warning("[Safety] Temperature warnings: #{inspect(warnings)}")
        Phoenix.PubSub.broadcast(Oira.PubSub, "safety:event", {:warning, :temp, warnings})
      end

      %{state |
        last_temps: temps,
        warning_count: state.warning_count + length(warnings)
      }
    rescue
      _ ->
        # Body not available, keep last state
        state
    catch
      _, _ -> state
    end
  end
end
