defmodule Oira.Motor.Controller do
  @moduledoc """
  Controller that owns the DynamixelBus and serializes all access.

  ## BB Pattern

  Follows the BeamBots (BB) single-bus controller pattern.

  ## Design Decisions

  1. **Single point of bus ownership** - prevents contention on half-duplex serial
  2. **Synchronous calls** - actuators block until bus operation complete
  3. **Error handling** - returns tagged tuples, doesn't crash on motor errors
  4. **Updates ETS** - position reads update StateTable for fast access

  ## Key Insight (Validated 2026-01-02)

  "Controllers own buses. Actuators own commands."

  This inverts what seems intuitive but is correct given half-duplex serial physics:
  - One Controller GenServer owns `/dev/ttyAMA3`
  - Multiple Actuator GenServers send commands through the Controller
  - The Controller serializes bus access automatically
  - True OTP parallelism is achieved at the command level
  """
  use GenServer
  require Logger

  alias Oira.Protocol.DynamixelBus
  alias Oira.Motor.{Math, StateTable}

  # Dynamixel Protocol 2.0 Control Table addresses
  @torque_enable_addr 64
  @goal_position_addr 116
  @present_position_addr 132
  @present_velocity_addr 128
  @present_input_voltage_addr 144
  @present_temperature_addr 146
  @homing_offset_addr 20

  # Matches Pollen Robotics Reachy Mini Wireless operating voltage envelope
  # (`backend.py`: allowed_max_voltage = 7.8V; XL330 EEPROM min = 3.5V,
  # shutdown_error = 52 masks bit 0 while 7.4-7.6V normal rail sets hw_err bit 0).
  @allowed_min_voltage_dv 35
  @allowed_max_voltage_dv 78

  # ============================================================================
  # Client API
  # ============================================================================

  @doc """
  Start the Controller.

  ## Options

  - `:port` - Serial port (default: "/dev/ttyAMA3")
  - `:baudrate` - Baud rate (default: 1_000_000)
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Check if controller is running"
  @spec alive?() :: boolean()
  def alive? do
    case GenServer.whereis(__MODULE__) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end

  @doc "Read current position from motor"
  @spec read_position(non_neg_integer()) :: {:ok, integer()} | {:error, term()}
  def read_position(motor_id) do
    GenServer.call(__MODULE__, {:read_position, motor_id})
  end

  @doc "Read positions from multiple motors"
  @spec read_positions([non_neg_integer()]) :: {:ok, map()} | {:error, term()}
  def read_positions(motor_ids) when is_list(motor_ids) do
    GenServer.call(__MODULE__, {:read_positions, motor_ids})
  end

  @doc "Write goal position to motor"
  @spec write_position(non_neg_integer(), integer()) :: :ok | {:error, term()}
  def write_position(motor_id, position) do
    GenServer.call(__MODULE__, {:write_position, motor_id, position})
  end

  @doc """
  Write goal positions to multiple motors using sync_write.

  This is MUCH faster than individual write_position calls because it sends
  one packet for all motors instead of 9 separate packets with responses.

  At 50Hz with 9 motors, individual writes take ~36ms (exceeds 20ms tick).
  Sync write takes ~2ms for all motors.
  """
  @spec write_positions(map()) :: :ok | {:error, term()}
  def write_positions(positions) when is_map(positions) do
    GenServer.call(__MODULE__, {:write_positions, positions})
  end

  @doc "Read actual XL330 torque and fault registers through the bus owner."
  def check_drive(expected \\ :either) when expected in [:either, :enabled] do
    GenServer.call(__MODULE__, {:check_drive, expected})
  end

  @doc false
  def drive_status(id, bytes, expected, voltage_dv \\ nil)

  def drive_status(id, <<torque, _::binary-size(5), flags>>, expected, voltage_dv) do
    effective_flags =
      if Bitwise.band(flags, 1) != 0 and
           is_integer(voltage_dv) and
           voltage_dv in @allowed_min_voltage_dv..@allowed_max_voltage_dv do
        Bitwise.band(flags, Bitwise.bnot(1))
      else
        flags
      end

    cond do
      Bitwise.band(effective_flags, 1) != 0 -> {:error, {:input_voltage, id}}
      effective_flags != 0 -> {:error, {:motor_fault, id, effective_flags}}
      expected == :enabled and torque != 1 -> {:error, {:torque_off, id}}
      true -> :ok
    end
  end

  def drive_status(id, _, _, _), do: {:error, {:invalid_drive_status, id}}

  @doc "Enable torque for motor"
  @spec enable_torque(non_neg_integer()) :: :ok | {:error, term()}
  def enable_torque(motor_id) do
    GenServer.call(__MODULE__, {:enable_torque, motor_id})
  end

  @doc "Disable torque for motor"
  @spec disable_torque(non_neg_integer()) :: :ok | {:error, term()}
  def disable_torque(motor_id) do
    GenServer.call(__MODULE__, {:disable_torque, motor_id})
  end

  @doc "Read temperature from motor"
  @spec read_temperature(non_neg_integer()) :: {:ok, float()} | {:error, term()}
  def read_temperature(motor_id) do
    GenServer.call(__MODULE__, {:read_temperature, motor_id})
  end

  @doc "Read velocity from motor"
  @spec read_velocity(non_neg_integer()) :: {:ok, integer()} | {:error, term()}
  def read_velocity(motor_id) do
    GenServer.call(__MODULE__, {:read_velocity, motor_id})
  end

  @doc "Read homing offset from motor EEPROM"
  @spec read_homing_offset(non_neg_integer()) :: {:ok, integer()} | {:error, term()}
  def read_homing_offset(motor_id) do
    GenServer.call(__MODULE__, {:read_homing_offset, motor_id})
  end

  @doc """
  Verify all motor calibrations match expected EEPROM offsets.

  Returns :ok if all match, or {:error, mismatches} with list of problems.
  """
  @spec verify_calibration() :: :ok | {:error, [map()]}
  def verify_calibration do
    GenServer.call(__MODULE__, :verify_calibration, 10_000)
  end

  @doc "Get the raw bus PID (for advanced operations)"
  @spec get_bus() :: {:ok, pid()} | {:error, :not_started}
  def get_bus do
    GenServer.call(__MODULE__, :get_bus)
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, "/dev/ttyAMA3")
    baudrate = Keyword.get(opts, :baudrate, 1_000_000)
    verify_on_start = Keyword.get(opts, :verify_calibration, true)

    case DynamixelBus.start_link(port: port, baudrate: baudrate) do
      {:ok, bus} ->
        Logger.info("[Motor.Controller] Started, owns bus on #{port}")
        state = %{reservation: nil, bus: bus, port: port, calibration_verified: false}

        if verify_on_start and port not in [:simulation, :mock] do
          {:ok, state, {:continue, :verify_calibration}}
        else
          {:ok, state}
        end

      {:error, reason} ->
        Logger.error("[Motor.Controller] Failed to start bus: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:verify_calibration, state) do
    case do_verify_calibration(state.bus) do
      :ok ->
        Logger.info("[Motor.Controller] EEPROM calibration verified - all motors OK")
        {:noreply, %{state | calibration_verified: true}}

      {:error, mismatches} ->
        for m <- mismatches do
          Logger.warning(
            "[Motor.Controller] Motor #{m.id} (#{m.name}) EEPROM mismatch: " <>
              "expected #{m.expected}, got #{m.actual}"
          )
        end

        Logger.warning("[Motor.Controller] #{length(mismatches)} motors have incorrect EEPROM calibration!")
        {:noreply, %{state | calibration_verified: false}}
    end
  end

  @impl true
  def handle_call({:read_position, motor_id}, _from, state) do
    result = do_read_position(state.bus, motor_id)

    # Update ETS on successful read
    case result do
      {:ok, pos} -> StateTable.update_position(motor_id, pos)
      _ -> :ok
    end

    {:reply, result, state}
  end

  def handle_call({:read_positions, motor_ids}, _from, state) do
    results =
      for id <- motor_ids, into: %{} do
        case do_read_position(state.bus, id) do
          {:ok, pos} ->
            StateTable.update_position(id, pos)
            {id, pos}

          {:error, _} ->
            {id, nil}
        end
      end

    {:reply, {:ok, results}, state}
  end

  # Serialize reservation changes with writes, including queued behavior frames.
  # Torque-off remains available in every phase. Runtime holds this reservation
  # across sleep and wake, including pinning goals before torque-on.
  def handle_call({:reserve, mode}, {pid, _}, state) do
    if pid == Process.whereis(Oira.Runtime) do
      if state.reservation, do: Process.demonitor(elem(state.reservation, 1), [:flush])
      lock = if mode, do: {pid, Process.monitor(pid), mode}
      {:reply, :ok, %{state | reservation: lock}}
    else
      {:reply, {:error, :not_runtime}, state}
    end
  end

  def handle_call(cmd, {pid, _}, %{reservation: {owner, _, _}} = state)
      when pid != owner and elem(cmd, 0) in [:write_position, :write_positions, :enable_torque] do
    {:reply, {:error, :sleep_in_progress}, state}
  end

  def handle_call({:write_position, motor_id, position}, _from, state) do
    result = do_write_position(state.bus, motor_id, position)

    # Update ETS on successful write
    case result do
      :ok -> StateTable.update_position(motor_id, position)
      _ -> :ok
    end

    {:reply, result, state}
  end

  def handle_call({:write_positions, positions}, _from, state) do
    result = do_write_positions(state.bus, positions)

    # Update ETS for all positions on success
    case result do
      :ok ->
        for {motor_id, position} <- positions do
          StateTable.update_position(motor_id, position)
        end

      _ ->
        :ok
    end

    {:reply, result, state}
  end

  def handle_call({:check_drive, expected}, _, state) do
    result = Enum.reduce_while(Oira.Motor.Config.all_ids(), :ok, fn id, _ ->
      case check_motor(state, id, expected) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)

    {:reply, result, state}
  end

  def handle_call({:enable_torque, motor_id}, _from, state) do
    result =
      with :ok <- check_motor(state, motor_id, :either),
           :ok <- DynamixelBus.write(state.bus, motor_id, @torque_enable_addr, <<1>>),
           :ok <- check_motor(state, motor_id, :enabled) do
        StateTable.update_enabled(motor_id, true)
        :ok
      else
        {:error, _} = error ->
          release_motor(state, motor_id)
          error
      end

    {:reply, result, state}
  end

  def handle_call({:disable_torque, motor_id}, _from, state) do
    {:reply, release_motor(state, motor_id), state}
  end

  def handle_call({:read_temperature, motor_id}, _from, state) do
    result =
      case DynamixelBus.read(state.bus, motor_id, @present_temperature_addr, 1) do
        {:ok, <<temp>>} -> {:ok, temp * 1.0}
        {:error, reason} -> {:error, {:read_failed, motor_id, reason}}
      end

    {:reply, result, state}
  end

  def handle_call({:read_velocity, motor_id}, _from, state) do
    result =
      case DynamixelBus.read(state.bus, motor_id, @present_velocity_addr, 4) do
        {:ok, <<vel::little-signed-32>>} -> {:ok, vel}
        {:error, reason} -> {:error, {:read_failed, motor_id, reason}}
      end

    {:reply, result, state}
  end

  def handle_call({:read_homing_offset, motor_id}, _from, state) do
    result = do_read_homing_offset(state.bus, motor_id)
    {:reply, result, state}
  end

  def handle_call(:verify_calibration, _from, state) do
    result = do_verify_calibration(state.bus)
    {:reply, result, state}
  end

  def handle_call(:get_bus, _from, state) do
    {:reply, {:ok, state.bus}, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{reservation: {_, ref, _}} = state) do
    for id <- Oira.Motor.Config.all_ids() do
      case DynamixelBus.write(state.bus, id, @torque_enable_addr, <<0>>) do
        :ok -> StateTable.update_enabled(id, false)
        {:error, reason} -> Logger.error("Motor #{id} torque-off failed: #{inspect(reason)}")
      end
    end
    {:noreply, %{state | reservation: nil}}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("[Motor.Controller] Terminating: #{inspect(reason)}")

    # Disable all motors on shutdown
    for id <- Oira.Motor.Config.all_ids() do
      DynamixelBus.write(state.bus, id, @torque_enable_addr, <<0>>)
    end

    :ok
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp check_motor(%{port: port}, _, _) when port in [:mock, :simulation], do: :ok

  defp check_motor(state, id, expected) do
    # One contiguous read includes Torque Enable (64) and Hardware Error (70).
    with {:ok, bytes} <- DynamixelBus.read(state.bus, id, @torque_enable_addr, 7),
         {:ok, voltage_dv} <- maybe_read_voltage(state.bus, id, bytes) do
      drive_status(id, bytes, expected, voltage_dv)
    end
  end

  defp maybe_read_voltage(bus, id, <<_torque, _::binary-size(5), flags>>)
       when Bitwise.band(flags, 1) != 0 do
    case DynamixelBus.read(bus, id, @present_input_voltage_addr, 2) do
      {:ok, <<dv::little-unsigned-16>>} -> {:ok, dv}
      {:error, reason} -> {:error, reason}
      _ -> {:ok, nil}
    end
  end

  defp maybe_read_voltage(_bus, _id, _bytes), do: {:ok, nil}

  defp release_motor(state, id) do
    with :ok <- DynamixelBus.write(state.bus, id, @torque_enable_addr, <<0>>),
         :ok <- verify_released(state, id) do
      StateTable.update_enabled(id, false)
      :ok
    end
  end

  defp verify_released(%{port: port}, _) when port in [:mock, :simulation], do: :ok
  defp verify_released(state, id), do: DynamixelBus.verify_torque_state(state.bus, id, false)

  defp do_read_position(bus, motor_id) do
    case DynamixelBus.read(bus, motor_id, @present_position_addr, 4) do
      {:ok, <<pos::little-signed-32>>} ->
        {:ok, pos}

      {:error, reason} ->
        Logger.warning("[Motor.Controller] Motor #{motor_id} read error: #{inspect(reason)}")
        {:error, {:read_failed, motor_id, reason}}
    end
  end

  defp do_write_position(bus, motor_id, position) do
    case DynamixelBus.write(bus, motor_id, @goal_position_addr, Math.encode_position(position)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Motor.Controller] Motor #{motor_id} write error: #{inspect(reason)}")
        {:error, {:write_failed, motor_id, reason}}
    end
  end

  defp do_write_positions(_bus, positions) when map_size(positions) == 0 do
    :ok
  end

  defp do_write_positions(bus, positions) do
    # Sort by motor_id for consistent ordering
    sorted = Enum.sort_by(positions, fn {id, _} -> id end)
    ids = Enum.map(sorted, fn {id, _} -> id end)

    # Build values binary: each position as 4-byte little-endian signed integer
    values =
      sorted
      |> Enum.map(fn {_id, pos} -> Math.encode_position(pos) end)
      |> IO.iodata_to_binary()

    case DynamixelBus.sync_write(bus, ids, @goal_position_addr, 4, values) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[Motor.Controller] sync_write error: #{inspect(reason)}")
        {:error, {:sync_write_failed, reason}}
    end
  end

  defp do_read_homing_offset(bus, motor_id) do
    case DynamixelBus.read(bus, motor_id, @homing_offset_addr, 4) do
      {:ok, <<offset::little-signed-32>>} ->
        {:ok, offset}

      {:error, reason} ->
        Logger.warning("[Motor.Controller] Motor #{motor_id} homing offset read error: #{inspect(reason)}")
        {:error, {:read_failed, motor_id, reason}}
    end
  end

  defp do_verify_calibration(bus) do
    alias Oira.Motor.Config

    mismatches =
      Config.all()
      |> Enum.reduce([], fn config, acc ->
        expected = config.offset

        case do_read_homing_offset(bus, config.id) do
          {:ok, actual} when actual == expected ->
            # Match - all good
            acc

          {:ok, actual} ->
            # Mismatch
            [%{id: config.id, name: config.name, expected: expected, actual: actual} | acc]

          {:error, _reason} ->
            # Read failed - treat as mismatch with unknown value
            [%{id: config.id, name: config.name, expected: expected, actual: :read_error} | acc]
        end
      end)
      |> Enum.reverse()

    if mismatches == [] do
      :ok
    else
      {:error, mismatches}
    end
  end
end
