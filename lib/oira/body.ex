defmodule Oira.Body do
  @moduledoc """
  Body coordinator - thin facade that delegates to Motor subsystem.

  This is Phase 3 architecture: Body is NOT a GenServer.
  State lives in ETS (Motor.StateTable), commands go through Runtime,
  **behaviors are DATA interpreted by Motion.Manager**.

  ## Design

  - No GenServer needed - pure delegation
  - State lives in ETS (Motor.StateTable)
  - Commands go through Motor Runtime
  - **Behaviors are DATA** (new unified behavior system)

  ## Usage

      # State queries (from ETS - fast!)
      Body.get_positions()
      Body.get_state()

      # Control (through Runtime)
      Body.enable()
      Body.execute(:nod)
      Body.disable()

      # New behavior system
      Body.execute_behavior("celebration")
      Body.queue_behavior("nod", priority: :high)

  ## Architecture

      ┌───────────────────────────────────────────┐
      │               Body (this module)          │
      │           (thin facade, no state)         │
      ├───────────────────────────────────────────┤
      │                    ↓                      │
      │   ┌─────────────────────────────────────┐ │
      │   │  Motion.Manager (50Hz tick)       │ │
      │   │  interprets behavior DATA           │ │
      │   └─────────────────────────────────────┘ │
      │                    ↓                      │
      │   ┌─────────────────────────────────────┐ │
      │   │  Actuators (per-motor GenServers)   │ │
      │   │  move_absolute/move_relative        │ │
      │   └─────────────────────────────────────┘ │
      │                    ↓                      │
      │   ┌─────────────────────────────────────┐ │
      │   │  StateTable (ETS)                   │ │
      │   │  fast reads, concurrent access      │ │
      │   └─────────────────────────────────────┘ │
      └───────────────────────────────────────────┘
  """
  alias Oira.Motor.{Actuator, StateTable, Config, Math, Controller}
  alias Oira.PubSub
  alias Oira.PubSub.Message

  # Motor Runtime for arm/disarm
  alias Oira.Runtime, as: MotorRuntime

  require Logger

  # ============================================================================
  # Supervisor Integration (Body is a facade, not a GenServer)
  # ============================================================================

  @doc """
  Child specification for supervision tree.

  Body is a facade module, not a GenServer. This allows it to be
  supervised without actually running a process.
  """
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5000
    }
  end

  @doc """
  Start link for supervisor (Body is a facade, returns :ignore).

  The Body module is a pure facade that delegates to StateTable and Runtime.
  No process is needed. This function exists only for supervisor compatibility.
  """
  def start_link(_opts \\ []) do
    Logger.info("[Body] Facade initialized (no process needed)")
    :ignore
  end

  @doc "True when the active motor/daemon backend is live."
  @spec ready?() :: boolean()
  def ready? do
    Process.whereis(Controller) != nil and
      Process.whereis(MotorRuntime) != nil and
      :ets.whereis(:oira_motor_state) != :undefined
  end

  @doc "True when the body subsystem is live AND armed for motion."
  @spec armed_ready?() :: boolean()
  def armed_ready? do
    ready?() and MotorRuntime.armed?()
  end

  # ============================================================================
  # State Queries (from ETS - fast, no GenServer call)
  # ============================================================================

  @doc "Get all motor positions"
  @spec get_positions() :: %{non_neg_integer() => integer()}
  def get_positions do
    StateTable.get_all_positions()
  end

  @doc "Get position for single motor"
  @spec get_position(non_neg_integer()) :: {:ok, integer()} | :error
  def get_position(motor_id) do
    StateTable.get_position(motor_id)
  end

  @doc "Get full body state (includes legacy fields for backward compatibility)"
  @spec get_state() :: map()
  def get_state do
    runtime_state = MotorRuntime.state()

    %{
      positions: get_positions(),
      runtime_state: runtime_state,
      armed: MotorRuntime.armed?(),
      mode: runtime_state_to_mode(runtime_state),
      temperatures: StateTable.get_all_temperatures(),
      enabled: MotorRuntime.armed?(),
      backend: Application.get_env(:oira, :backend, :hardware)
    }
  end

  # Convert Runtime state to legacy mode atom
  defp runtime_state_to_mode(:disarmed), do: :idle
  defp runtime_state_to_mode(:armed), do: :idle
  defp runtime_state_to_mode(:executing), do: :executing

  # ============================================================================
  # Control (through Runtime)
  # ============================================================================

  @doc "Enable all motors (arm)"
  @spec enable() :: :ok | {:error, term()}
  def enable do
    result = MotorRuntime.arm()

    if result == :ok do
      PubSub.publish([:safety, :armed], %Message.Safety.StateChanged{
        from_state: :disarmed,
        to_state: :armed,
        reason: :user_request
      })

      if Process.whereis(Oira.PubSub) do
        Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:body, :armed})
      end
    end

    result
  end

  @doc "Disable all motors (disarm)"
  @spec disable() :: :ok | {:error, term()}
  def disable do
    previous = MotorRuntime.state()

    with :ok <- MotorRuntime.disarm() do
      PubSub.publish([:safety, :disarmed], %Message.Safety.StateChanged{
        from_state: previous,
        to_state: :disarmed,
        reason: :user_request
      })

      if Process.whereis(Oira.PubSub) do
        Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:body, :disarmed})
      end

      :ok
    end
  end

  @doc """
  Set motor positions directly.

  Called by Motion.Manager to execute poses.
  """
  @spec set_positions(map()) :: :ok | {:error, term()}
  def set_positions(positions) when is_map(positions) do
    # Normalize motor IDs (string -> integer) and clamp to limits
    normalized =
      positions
      |> Enum.map(fn {motor_id, position} ->
        id = if is_binary(motor_id), do: String.to_integer(motor_id), else: motor_id
        # Clamp position to motor limits
        clamped = Math.clamp_to_config(position, Config.get(id))
        {id, clamped}
      end)
      |> Map.new()

    Controller.write_positions(normalized)
  end

  @doc """
  Smoothly glide all motors from their current positions to `target_positions`
  using a minimum-jerk curve at 50 Hz so large posture changes (like lifting
  from a resting pose) never draw a simultaneous 9-motor stall-current spike.
  """
  @spec glide_to(map(), keyword()) :: :ok | {:error, term()}
  def glide_to(target_positions, opts \\ []) when is_map(target_positions) do
    current = get_positions()
    max_delta = max_position_delta(current, target_positions)

    cond do
      map_size(current) == 0 or max_delta <= 40 ->
        set_positions(target_positions)

      true ->
        min_ms = Keyword.get(opts, :min_ms, 350)
        max_ms = Keyword.get(opts, :max_ms, 1_800)
        step_ms = Keyword.get(opts, :step_ms, 20)
        duration_ms = Keyword.get(opts, :duration_ms, min(max_ms, max(min_ms, max_delta * 2)))
        steps = max(div(duration_ms, step_ms), 1)

        Enum.reduce_while(1..steps, :ok, fn i, _acc ->
          if Process.whereis(MotorRuntime) == nil or armed_ready?() do
            t = i / steps
            s = t * t * t * (10.0 + t * (-15.0 + 6.0 * t))

            frame =
              Map.new(target_positions, fn {id, goal} ->
                start = Map.get(current, id, goal)
                {id, round(start + (goal - start) * s)}
              end)

            case set_positions(frame) do
              :ok ->
                if i < steps, do: Process.sleep(step_ms)
                {:cont, :ok}

              {:error, _} = err ->
                {:halt, err}
            end
          else
            {:halt, {:error, :not_armed}}
          end
        end)
    end
  end

  @doc "Go to home position smoothly (all motors, minjerk-ramped to prevent inrush brownouts)."
  @spec go_home() :: :ok | {:error, term()}
  def go_home do
    target = Oira.Sleep.awake_home()

    if Controller.alive?() do
      glide_to(target)
    else
      for id <- Config.all_ids() do
        if Actuator.exists?(id) do
          Actuator.go_home(id)
        end
      end

      :ok
    end
  end

  defp max_position_delta(current, target) do
    Enum.reduce(target, 0, fn {id, goal}, acc ->
      case Map.get(current, id) do
        cur when is_integer(cur) -> max(acc, abs(goal - cur))
        _ -> acc
      end
    end)
  end

  # ============================================================================
  # Direct Motor Access (for manual control)
  # ============================================================================

  @doc "Move motor to absolute position"
  @spec move_motor(non_neg_integer(), integer()) :: :ok | {:error, term()}
  def move_motor(motor_id, position) do
    Actuator.move_absolute(motor_id, position)
  end

  @doc "Move motor relative to home"
  @spec move_relative(non_neg_integer(), integer()) :: :ok | {:error, term()}
  def move_relative(motor_id, delta) do
    Actuator.move_relative(motor_id, delta)
  end

  @doc "Capture current positions as home for all motors"
  @spec capture_home() :: :ok
  def capture_home do
    for id <- Config.all_ids() do
      if Actuator.exists?(id) do
        Actuator.capture_home(id)
      end
    end

    :ok
  end

  # ============================================================================
  # Parallel Behavior Execution
  # ============================================================================

  # ============================================================================
  # Convenience Functions
  # ============================================================================

  @doc "Check if robot is armed"
  @spec armed?() :: boolean()
  def armed?, do: MotorRuntime.armed?()

  @doc "Check if robot is currently executing a behavior"
  @spec busy?() :: boolean()
  def busy? do
    MotorRuntime.state() == :executing
  end

  @doc "List available behaviors"
  @spec available_behaviors() :: [String.t()]
  def available_behaviors, do: []

  @doc "Stop current behavior and return to idle"
  @spec stop() :: :ok
  def stop do
    if Process.whereis(Oira.Motion.Manager), do: Oira.Motion.Manager.clear()
    :ok
  end

  @doc "Stop behavior and disarm motors (full stop)"
  @spec emergency_stop() :: :ok | {:error, term()}
  def emergency_stop do
    result = disable()
    result
  end
end
