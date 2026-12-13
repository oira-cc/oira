defmodule Oira.Unconscious.Breathing do
  @moduledoc """
  Subtle idle movements - makes robot look alive when idle.

  Subscribes to body state via PubSub. When body is idle, performs
  micro-movements on antennas and subtle head shifts. Pauses during
  conscious actions.

  ## Why This Matters

  A robot that sits perfectly still looks "dead" or "off". Subtle
  breathing movements give the impression of life, awareness, presence.

  ## Pattern

  - Subscribe to "body:state"
  - When {:body, :idle} → start subtle movements
  - When {:body, :busy, _} → pause and wait
  - Movements are LOW amplitude, SLOW timing
  - Never interfere with conscious actions
  """

  use GenServer
  require Logger

  alias Oira.Behaviors.ConversationProsody

  @breathing_interval_ms 4200  # Gentle natural breath every ~4.2s
  @micro_movement_amplitude 18  # Subtle ~1.5 degrees antenna drift

  defmodule State do
    @moduledoc false
    defstruct [
      active: false,      # Are we actively breathing?
      enabled: true,      # Is breathing enabled at all?
      breath_count: 0,    # Track breath cycles
      timer_ref: nil      # Breathing timer
    ]
  end

  # =============================================================================
  # Public API
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Enable breathing (default)"
  def enable do
    GenServer.cast(__MODULE__, :enable)
  end

  @doc "Disable breathing entirely"
  def disable do
    GenServer.cast(__MODULE__, :disable)
  end

  @doc "Check if breathing is active"
  def active? do
    GenServer.call(__MODULE__, :active?)
  end

  # =============================================================================
  # GenServer Callbacks
  # =============================================================================

  @impl true
  def init(_opts) do
    # Subscribe to both legacy body state and unified behavior runtime events
    Phoenix.PubSub.subscribe(Oira.PubSub, "body:state")
    Phoenix.PubSub.subscribe(Oira.PubSub, "behavior:events")

    # Start breathing timer
    timer_ref = schedule_breath()

    state = %State{
      active: true,  # Start active, will pause if body is busy
      enabled: true,
      timer_ref: timer_ref
    }

    Logger.info("[Breathing] Started - subtle life awaits idle moments")

    {:ok, state}
  end

  @impl true
  def handle_call(:active?, _from, state) do
    {:reply, state.active and state.enabled, state}
  end

  @impl true
  def handle_cast(:enable, state) do
    Logger.debug("[Breathing] Enabled")
    {:noreply, %{state | enabled: true}}
  end

  @impl true
  def handle_cast(:disable, state) do
    Logger.debug("[Breathing] Disabled")
    {:noreply, %{state | enabled: false}}
  end

  @impl true
  def handle_info({:body, :busy, behavior}, state) do
    # Body is executing something, pause breathing
    Logger.debug("[Breathing] Pausing for #{inspect(behavior)}")
    {:noreply, %{state | active: false}}
  end

  @impl true
  def handle_info({:body, :idle}, state) do
    # Body is free, resume subtle movements
    Logger.debug("[Breathing] Resuming")
    {:noreply, %{state | active: true}}
  end

  @impl true
  def handle_info({:behavior_started, name}, state) do
    Logger.debug("[Breathing] Pausing for behavior #{inspect(name)}")
    {:noreply, %{state | active: false}}
  end

  @impl true
  def handle_info({:behavior_resumed, name}, state) do
    Logger.debug("[Breathing] Pausing for resumed behavior #{inspect(name)}")
    {:noreply, %{state | active: false}}
  end

  @impl true
  def handle_info({:behavior_finished, _name}, state) do
    Logger.debug("[Breathing] Resuming after behavior finished")
    {:noreply, %{state | active: true}}
  end

  @impl true
  def handle_info({:behavior_paused, _name}, state) do
    Logger.debug("[Breathing] Resuming after behavior paused")
    {:noreply, %{state | active: true}}
  end

  @impl true
  def handle_info(:breathe, %{active: true, enabled: true} = state) do
    # Spawn breath movement to avoid blocking GenServer
    count = state.breath_count
    spawn(fn -> do_breath(count) end)

    # Schedule next breath
    timer_ref = schedule_breath()

    {:noreply, %{state |
      breath_count: state.breath_count + 1,
      timer_ref: timer_ref
    }}
  end

  @impl true
  def handle_info(:breathe, state) do
    # Not active or not enabled, just reschedule
    timer_ref = schedule_breath()
    {:noreply, %{state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_info(msg, state) do
    Logger.debug("[Breathing] Ignoring: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private - Breathing Movements
  # =============================================================================

  defp schedule_breath do
    # Add some randomness to feel more organic
    jitter = :rand.uniform(1000)
    Process.send_after(self(), :breathe, @breathing_interval_ms + jitter)
  end

  defp do_breath(count) do
    # Only perform subtle movements when Body is running and armed.
    # Let unexpected Body errors surface rather than silently swallowing them.
    if body_ready_for_breath?() do
      case rem(count, 4) do
        0 -> subtle_antenna_shift()
        1 -> subtle_head_micro()
        2 -> subtle_antenna_shift()
        3 -> :rest  # Sometimes just rest
      end
    end
  end

  defp body_ready_for_breath? do
    manager_active? =
      Process.whereis(Oira.Motion.Manager) != nil and
        try do
          Oira.Motion.Manager.playing?()
        catch
          _, _ -> false
        end

    Oira.Body.armed_ready?() and Oira.Sleep.phase() == :awake and not manager_active?
  end

  defp subtle_antenna_shift do
    # Smooth, gentle ear-perk breath via 50Hz minjerk interpolation.
    # Always start from measured positions so freshly armed resting poses glide
    # upright smoothly instead of sending an instant 9-motor stall-current step.
    offset_rad = ((:rand.uniform(@micro_movement_amplitude) - div(@micro_movement_amplitude, 2)) / 100.0)
    neutral = ConversationProsody.pose_to_positions(%{})
    shifted = ConversationProsody.pose_to_positions(%{antenna_right: offset_rad, antenna_left: -offset_rad})

    if ensure_near_neutral(neutral) == :ok do
      current = current_or_neutral(neutral)
      glide_breath(current, shifted, 550)
      Process.sleep(350)

      if body_ready_for_breath?() do
        glide_breath(shifted, neutral, 600)
      end
    end
  end

  defp subtle_head_micro do
    # Gentle, kinematically pure breath pitch + height via 6-DOF Stewart IK
    inhale = ConversationProsody.pose_to_positions(%{z: 0.003, pitch: -0.025, antenna_right: 0.04, antenna_left: -0.04})
    neutral = ConversationProsody.pose_to_positions(%{})

    if ensure_near_neutral(neutral) == :ok do
      current = current_or_neutral(neutral)
      glide_breath(current, inhale, 700)
      Process.sleep(400)

      if body_ready_for_breath?() do
        glide_breath(inhale, neutral, 800)
      end
    end
  end

  defp ensure_near_neutral(neutral) do
    current = current_or_neutral(neutral)

    max_delta =
      Enum.reduce(neutral, 0, fn {id, goal}, acc ->
        max(acc, abs(goal - Map.get(current, id, goal)))
      end)

    if max_delta > 90 do
      duration = min(2_000, max(900, max_delta * 2))
      glide_breath(current, neutral, duration)
    end

    if body_ready_for_breath?(), do: :ok, else: :paused
  end

  defp current_or_neutral(neutral) do
    case Oira.Body.get_positions() do
      pos when is_map(pos) and map_size(pos) > 0 -> Map.merge(neutral, pos)
      _ -> neutral
    end
  end

  defp glide_breath(from_pos, to_pos, duration_ms) do
    max_delta =
      Enum.reduce(to_pos, 0, fn {id, goal}, acc ->
        max(acc, abs(goal - Map.get(from_pos, id, goal)))
      end)

    safe_ms = max(duration_ms, min(2_000, max_delta * 2))
    steps = max(div(safe_ms, 25), 1)

    Enum.each(1..steps, fn i ->
      if body_ready_for_breath?() do
        t = i / steps
        s = t * t * t * (10.0 + t * (-15.0 + 6.0 * t))

        frame =
          Map.new(to_pos, fn {id, goal} ->
            start = Map.get(from_pos, id, goal)
            {id, round(start + (goal - start) * s)}
          end)

        Oira.Body.set_positions(frame)
        Process.sleep(25)
      end
    end)
  end
end
