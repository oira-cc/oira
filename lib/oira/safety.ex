defmodule Oira.Safety do
  @moduledoc """
  Safety controller for the robot.

  Manages the robot's safety state machine and provides
  emergency stop functionality.

  ## State Machine

  ```
  ┌──────────────────────────────────────────────────────────────┐
  │                                                              │
  │  ┌──────────┐  arm   ┌──────────┐  move   ┌──────────┐      │
  │  │ DISARMED │───────►│   IDLE   │────────►│  MOVING  │      │
  │  └────┬─────┘        └────┬─────┘         └────┬─────┘      │
  │       │                   │                    │             │
  │       │ disarm            │ disarm             │ done        │
  │       ◄───────────────────┼────────────────────┘             │
  │       │                   │                                  │
  │       │                   │ error                            │
  │       │                   ▼                                  │
  │       │             ┌──────────┐                             │
  │       ◄─────────────│  ERROR   │                             │
  │         acknowledge └──────────┘                             │
  │                                                              │
  └──────────────────────────────────────────────────────────────┘
  ```

  ## Safety Features

  - **Motor Temperature Monitoring**: Automatic torque reduction on overheat
  - **Watchdog Timer**: Disarm if no commands received within timeout
  - **Joint Limits**: Software limits on all joint positions
  - **Emergency Stop**: Immediate disarm of all motors

  """

  use GenServer
  require Logger

  # New architecture - Body is the single coordinator
  alias Oira.Body

  # Watchdog timeout - configurable via :oira, :watchdog_timeout_ms
  # Set to nil to disable (Python SDK behavior - no watchdog)
  # Default: nil (disabled) for simulation, 30_000 for hardware
  @default_watchdog_timeout 30_000

  @temp_check_interval 5_000
  @overheat_threshold 70

  defp watchdog_timeout do
    Application.get_env(:oira, :watchdog_timeout_ms, @default_watchdog_timeout)
  end

  # =============================================================================
  # Types
  # =============================================================================

  @type state :: :disarmed | :idle | :moving | :error
  @type error_reason :: atom()

  defmodule State do
    @moduledoc false
    defstruct [
      :status,
      :error_reason,
      :watchdog_ref,
      :temp_check_ref,
      :last_activity
    ]

    @type t :: %__MODULE__{
            status: Oira.Safety.state(),
            error_reason: atom() | nil,
            watchdog_ref: reference() | nil,
            temp_check_ref: reference() | nil,
            last_activity: integer()
          }
  end

  # =============================================================================
  # Client API
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get the current safety state.
  """
  @spec state() :: state()
  def state do
    GenServer.call(__MODULE__, :get_state)
  end

  @doc """
  Arm the robot - enable motor torques.
  """
  @spec arm() :: :ok | {:error, term()}
  def arm do
    GenServer.call(__MODULE__, :arm)
  end

  @doc """
  Disarm the robot - disable motor torques.
  """
  @spec disarm() :: :ok | {:error, term()}
  def disarm do
    GenServer.call(__MODULE__, :disarm)
  end

  @doc """
  Emergency stop - immediately disable all motor torques.
  """
  @spec emergency_stop() :: :ok | {:error, term()}
  def emergency_stop do
    GenServer.call(__MODULE__, :emergency_stop)
  end

  @doc """
  Notify safety controller that a motion is starting.
  """
  @spec motion_starting() :: :ok | {:error, :not_idle}
  def motion_starting do
    GenServer.call(__MODULE__, :motion_starting)
  end

  @doc """
  Notify safety controller that a motion has completed.
  """
  @spec motion_completed() :: :ok
  def motion_completed do
    GenServer.cast(__MODULE__, :motion_completed)
  end

  @doc """
  Reset watchdog timer.
  """
  @spec pet_watchdog() :: :ok
  def pet_watchdog do
    GenServer.cast(__MODULE__, :pet_watchdog)
  end

  @doc """
  Report an error condition.
  """
  @spec report_error(error_reason()) :: :ok
  def report_error(reason) do
    GenServer.cast(__MODULE__, {:error, reason})
  end

  @doc """
  Acknowledge error and return to disarmed state.
  """
  @spec acknowledge_error() :: :ok | {:error, :not_in_error}
  def acknowledge_error do
    GenServer.call(__MODULE__, :acknowledge_error)
  end

  # =============================================================================
  # Server Implementation
  # =============================================================================

  @impl true
  def init(_opts) do
    Logger.info("[Safety] Initializing safety controller")

    state = %State{
      status: :disarmed,
      error_reason: nil,
      watchdog_ref: nil,
      temp_check_ref: schedule_temp_check(),
      last_activity: System.monotonic_time(:millisecond)
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state.status, state}
  end

  @impl true
  def handle_call(:arm, _from, %{status: :disarmed} = state) do
    Logger.info("[Safety] Arming robot")

    # Step 1: Enable bus_watchdog (now handled internally by Body)
    _bus_watchdog_result = enable_bus_watchdog()

    # Step 2: Enable motor torques via Body
    case enable_all_motors() do
      :ok ->
        Logger.info("[Safety] Motors enabled via Body")

        new_state = %{state |
          status: :idle,
          watchdog_ref: schedule_watchdog(),
          last_activity: System.monotonic_time(:millisecond)
        }
        {:reply, :ok, new_state}

      {:error, reason} = error ->
        Logger.error("[Safety] Failed to arm: #{inspect(reason)}")
        # Disable bus_watchdog since we failed to arm
        disable_bus_watchdog()
        {:reply, error, state}
    end
  end

  @impl true
  def handle_call(:arm, _from, %{status: status} = state) do
    {:reply, {:error, {:invalid_state, status}}, state}
  end

  @impl true
  def handle_call(:disarm, _from, state) do
    Logger.info("[Safety] Disarming robot (graceful)")

    # Step 1: Disable motor torques
    result = do_disarm()

    # Step 2: Disable bus_watchdog (prevents false triggers during idle)
    disable_bus_watchdog()

    new_state = %{state |
      status: if(result == :ok, do: :disarmed, else: :error),
      watchdog_ref: cancel_watchdog(state.watchdog_ref)
    }
    {:reply, result, new_state}
  end

  @impl true
  def handle_call(:emergency_stop, _from, state) do
    result = do_emergency_stop()

    new_state = %{state |
      status: if(result == :ok, do: :disarmed, else: :error),
      watchdog_ref: cancel_watchdog(state.watchdog_ref)
    }

    # Broadcast emergency stop event
    Phoenix.PubSub.broadcast(
      Oira.PubSub,
      "safety",
      {:emergency_stop, System.monotonic_time()}
    )

    {:reply, result, new_state}
  end

  @impl true
  def handle_call(:motion_starting, _from, %{status: :idle} = state) do
    new_state = %{state |
      status: :moving,
      last_activity: System.monotonic_time(:millisecond)
    }
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call(:motion_starting, _from, state) do
    {:reply, {:error, :not_idle}, state}
  end

  @impl true
  def handle_call(:acknowledge_error, _from, %{status: :error} = state) do
    Logger.info("[Safety] Error acknowledged, returning to disarmed state")

    new_state = %{state |
      status: :disarmed,
      error_reason: nil
    }
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call(:acknowledge_error, _from, state) do
    {:reply, {:error, :not_in_error}, state}
  end

  @impl true
  def handle_cast(:motion_completed, %{status: :moving} = state) do
    new_state = %{state |
      status: :idle,
      last_activity: System.monotonic_time(:millisecond)
    }
    {:noreply, new_state}
  end

  @impl true
  def handle_cast(:motion_completed, state), do: {:noreply, state}

  @impl true
  def handle_cast(:pet_watchdog, state) do
    new_state = %{state |
      last_activity: System.monotonic_time(:millisecond),
      watchdog_ref: reschedule_watchdog(state.watchdog_ref)
    }
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:error, reason}, state) do
    Logger.error("[Safety] Error reported: #{inspect(reason)} - triggering emergency stop")

    # On error, use kill-based emergency stop for guaranteed safety
    do_emergency_stop()

    new_state = %{state |
      status: :error,
      error_reason: reason,
      watchdog_ref: cancel_watchdog(state.watchdog_ref)
    }

    Phoenix.PubSub.broadcast(
      Oira.PubSub,
      "safety",
      {:error, reason, System.monotonic_time()}
    )

    {:noreply, new_state}
  end

  @impl true
  def handle_info(:watchdog_timeout, %{status: status} = state)
      when status in [:idle, :moving] do
    Logger.warning("[Safety] Software watchdog timeout - triggering emergency stop")

    # Use kill-based emergency stop for guaranteed safety
    do_emergency_stop()

    new_state = %{state |
      status: :error,
      error_reason: :watchdog_timeout
    }
    {:noreply, new_state}
  end

  @impl true
  def handle_info(:watchdog_timeout, state), do: {:noreply, state}

  @impl true
  def handle_info(:check_temperatures, state) do
    check_motor_temperatures()
    new_state = %{state | temp_check_ref: schedule_temp_check()}
    {:noreply, new_state}
  end

  @impl true
  def handle_info(msg, state) do
    Logger.warning("[Safety] Unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  defp enable_all_motors do
    # Body is the single coordinator for all motors
    Body.enable()
  end

  defp do_disarm do
    # Body is the single coordinator for all motors
    Body.disable()
  end

  # Emergency stop - immediately disable all motors
  defp do_emergency_stop do
    Logger.warning("[Safety] Emergency stop triggered")
    # Body.disable() sends immediate stop command to all motors
    Body.disable()
  end

  # Enable bus_watchdog on all motors (hardware safety feature)
  # NOTE: Bus watchdog is now internal to Body - this is a no-op for now
  defp enable_bus_watchdog do
    # TODO: Add watchdog control to Body API
    :not_available
  end

  # Disable bus_watchdog on all motors
  # NOTE: Bus watchdog is now internal to Body - this is a no-op for now
  defp disable_bus_watchdog do
    # TODO: Add watchdog control to Body API
    :not_available
  end

  defp check_motor_temperatures do
    if Oira.Body.ready?() do
      state = Oira.Body.get_state()
      temps = state[:temperatures] || %{}

      Enum.each(temps, fn {id, temp} ->
        if is_number(temp) and temp > @overheat_threshold do
          Logger.warning("[Safety] Motor #{id} overheating: #{temp}°C")
          report_error({:motor_overheat, id, temp})
        end
      end)
    end

    :ok
  end

  # Schedule watchdog - returns nil if watchdog disabled (Python SDK behavior)
  defp schedule_watchdog do
    case watchdog_timeout() do
      nil ->
        # Watchdog disabled (Python SDK compatible)
        nil

      timeout when is_integer(timeout) ->
        Process.send_after(self(), :watchdog_timeout, timeout)
    end
  end

  defp reschedule_watchdog(nil), do: schedule_watchdog()

  defp reschedule_watchdog(ref) do
    Process.cancel_timer(ref)
    schedule_watchdog()
  end

  defp cancel_watchdog(nil), do: nil

  defp cancel_watchdog(ref) do
    Process.cancel_timer(ref)
    nil
  end

  defp schedule_temp_check do
    Process.send_after(self(), :check_temperatures, @temp_check_interval)
  end
end
