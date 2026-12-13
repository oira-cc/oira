defmodule Oira.Motor.Actuator do
  @moduledoc """
  Independent GenServer for a single motor.

  ## BB Pattern

  Follows the BeamBots (BB) actuator wrapper pattern.

  ## Design Decisions

  1. **One GenServer per motor** - enables true OTP parallelism
  2. **Uses Controller for bus access** - doesn't own bus directly
  3. **Tracks home position from runtime read** - not static config
  4. **Clamps positions to limits before sending** - prevents error 6
  5. **Updates ETS state after movements** - fast concurrent reads

  ## The Key Pattern (Validated 2026-01-02)

  ```
  Actuator.move_relative(17, 300)
    -> GenServer.call via Registry
    -> Reads home from own state (2000)
    -> Calculates target: 2000 + 300 = 2300
    -> Clamps to config limits
    -> Calls Controller.write_position(17, 2300)
    -> Controller serializes bus write
    -> Updates ETS state
  ```

  Multiple actuators can call Controller in parallel - Controller serializes.
  """
  use GenServer
  require Logger

  alias Oira.Motor.{Controller, Config, StateTable, State, Math}

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Start an actuator for a motor.

  ## Options

  - Motor ID as integer, or
  - `{motor_id, opts}` tuple with options
  """
  def start_link(motor_id) when is_integer(motor_id) do
    GenServer.start_link(__MODULE__, motor_id, name: via(motor_id))
  end

  def start_link({motor_id, opts}) when is_integer(motor_id) do
    GenServer.start_link(__MODULE__, {motor_id, opts}, name: via(motor_id))
  end

  @doc "Registry via tuple for process lookup"
  @spec via(non_neg_integer()) :: {:via, Registry, {Oira.Motor.Registry, non_neg_integer()}}
  def via(motor_id) do
    {:via, Registry, {Oira.Motor.Registry, motor_id}}
  end

  @doc "Check if actuator exists for motor"
  @spec exists?(non_neg_integer()) :: boolean()
  def exists?(motor_id) do
    case Registry.lookup(Oira.Motor.Registry, motor_id) do
      [{_pid, _}] -> true
      [] -> false
    end
  end

  @doc "Get actuator state"
  @spec get_state(non_neg_integer()) :: {:ok, map()} | {:error, :not_found}
  def get_state(motor_id) do
    try do
      {:ok, GenServer.call(via(motor_id), :get_state)}
    catch
      :exit, _ -> {:error, :not_found}
    end
  end

  @doc """
  Enable torque and hold at current position.

  This is the safe enable sequence:
  1. Read current position from hardware
  2. Set goal position to current (prevents jump)
  3. Enable torque
  """
  @spec enable(non_neg_integer()) :: :ok | {:error, term()}
  def enable(motor_id) do
    GenServer.call(via(motor_id), :enable)
  end

  @doc "Disable torque"
  @spec disable(non_neg_integer()) :: :ok | {:error, term()}
  def disable(motor_id) do
    GenServer.call(via(motor_id), :disable)
  end

  @doc """
  Move relative to home position.

  ## Examples

      Actuator.move_relative(17, 300)   # Move 300 ticks from home
      Actuator.move_relative(17, -300)  # Move -300 ticks from home
  """
  @spec move_relative(non_neg_integer(), integer()) :: :ok | {:error, term()}
  def move_relative(motor_id, delta) do
    GenServer.call(via(motor_id), {:move_relative, delta})
  end

  @doc "Move to absolute position"
  @spec move_absolute(non_neg_integer(), integer()) :: :ok | {:error, term()}
  def move_absolute(motor_id, position) do
    GenServer.call(via(motor_id), {:move_absolute, position})
  end

  @doc "Return to home position"
  @spec go_home(non_neg_integer()) :: :ok | {:error, term()}
  def go_home(motor_id) do
    GenServer.call(via(motor_id), :go_home)
  end

  @doc "Update home position to current"
  @spec capture_home(non_neg_integer()) :: :ok | {:error, term()}
  def capture_home(motor_id) do
    GenServer.call(via(motor_id), :capture_home)
  end

  @doc "Get current position from ETS (fast, no GenServer call)"
  @spec position(non_neg_integer()) :: {:ok, integer()} | :error
  def position(motor_id) do
    StateTable.get_position(motor_id)
  end

  @doc "Get home position from ETS (fast, no GenServer call)"
  @spec home(non_neg_integer()) :: {:ok, integer()} | :error
  def home(motor_id) do
    StateTable.get_home(motor_id)
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(motor_id) when is_integer(motor_id) do
    init({motor_id, []})
  end

  def init({motor_id, _opts}) do
    config = Config.get(motor_id)

    if config == nil do
      Logger.error("[Actuator #{motor_id}] Unknown motor ID")
      {:stop, {:unknown_motor, motor_id}}
    else
      # Read current position from hardware via Controller
      case Controller.read_position(motor_id) do
        {:ok, current_pos} ->
          Logger.info("[Actuator #{motor_id}] Started at position #{current_pos}")

          # Initialize ETS state
          StateTable.put(motor_id, State.from_position(motor_id, current_pos))

          {:ok,
           %{
             id: motor_id,
             config: config,
             home: current_pos,
             enabled: false
           }}

        {:error, reason} ->
          Logger.error("[Actuator #{motor_id}] Failed to read position: #{inspect(reason)}")
          {:stop, reason}
      end
    end
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, %{state | enabled: StateTable.enabled?(state.id)}, state}
  end

  def handle_call(:enable, _from, state) do
    with {:ok, current} <- Controller.read_position(state.id),
         clamped = clamp_and_warn(current, state),
         :ok <- Controller.write_position(state.id, clamped),
         :ok <- Controller.enable_torque(state.id) do
      Logger.info("[Actuator #{state.id}] Enabled at #{clamped}")
      {:reply, :ok, %{state | enabled: true}}
    else
      {:error, reason} ->
        Logger.error("[Actuator #{state.id}] Enable failed: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:disable, _from, state) do
    case Controller.disable_torque(state.id) do
      :ok ->
        Logger.info("[Actuator #{state.id}] Disabled")
        {:reply, :ok, %{state | enabled: false}}

      {:error, reason} ->
        Logger.error("[Actuator #{state.id}] Failed to disable: #{inspect(reason)}")
        # Still mark as disabled in state, hardware may be in unknown state
        {:reply, {:error, reason}, %{state | enabled: false}}
    end
  end

  def handle_call({:move_relative, delta}, _from, state) do
    target = Math.relative(state.home, delta)
    do_move(target, state)
  end

  def handle_call({:move_absolute, position}, _from, state) do
    do_move(position, state)
  end

  def handle_call(:go_home, _from, state) do
    do_move(state.home, state)
  end

  def handle_call(:capture_home, _from, state) do
    case Controller.read_position(state.id) do
      {:ok, current} ->
        Logger.info("[Actuator #{state.id}] Captured home: #{current}")
        StateTable.capture_home(state.id)
        {:reply, :ok, %{state | home: current}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("[Actuator #{state.id}] Terminating: #{inspect(reason)}")
    # Disable torque on termination if enabled
    if StateTable.enabled?(state.id) do
      Controller.disable_torque(state.id)
    end

    :ok
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp clamp_and_warn(current, state) do
    clamped = Math.clamp_to_config(current, state.config)

    if clamped != current do
      Logger.warning(
        "[Actuator #{state.id}] Position #{current} outside limits, clamping to #{clamped}"
      )
    end

    clamped
  end

  defp do_move(target, state) do
    # Clamp to motor limits (prevents error 6)
    clamped = Math.clamp_to_config(target, state.config)

    if clamped != target do
      Logger.warning("[Actuator #{state.id}] Clamped #{target} to #{clamped}")
    end

    result = Controller.write_position(state.id, clamped)

    case result do
      :ok ->
        {:reply, :ok, state}

      {:error, reason} ->
        Logger.warning("[Actuator #{state.id}] write_position failed: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end
end
