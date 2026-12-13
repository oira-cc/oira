defmodule Oira.Protocol.DynamixelBus do
  @moduledoc """
  GenServer managing the Dynamixel serial bus.

  This module handles all low-level communication with the Dynamixel motors:
  - Serial port management
  - Packet transmission with proper timing
  - Response collection and parsing
  - Concurrent access serialization

  ## Design

  Only one process should communicate with the bus at a time. This GenServer
  serializes all access and handles the timing requirements of the protocol.

  ## Usage

      # Start the bus
      {:ok, bus} = DynamixelBus.start_link(port: "/dev/ttyUSB0", baudrate: 1_000_000)

      # Write to a motor
      :ok = DynamixelBus.write(bus, 10, :goal_position, <<1024::little-32>>)

      # Read from a motor
      {:ok, <<position::little-32>>} = DynamixelBus.read(bus, 10, :present_position, 4)

      # Sync write to multiple motors
      :ok = DynamixelBus.sync_write(bus, [11, 12, 13], :goal_position, 4, values)

  """

  use GenServer
  require Logger

  alias Oira.Config.HomePositions
  alias Oira.Protocol.Dynamixel

  @default_timeout 100
  # Hardware sync_write transmits ~60 bytes at 1 Mbps (~0.6ms); 1ms preserves
  # bus settling while sustaining full 50Hz (20ms) control frames. Simulation
  # and mock buses need no inter-packet sleep.
  @hardware_sync_write_delay_ms 1

  # =============================================================================
  # Types
  # =============================================================================

  @type bus :: GenServer.server()
  @type motor_id :: 0..252
  @type address :: non_neg_integer() | atom()

  defmodule State do
    @moduledoc false
    defstruct [
      :port,
      :uart_pid,
      :baudrate,
      :pending_response,
      :response_buffer,
      sim_positions: %{}
    ]

    @type t :: %__MODULE__{
            port: String.t() | :simulation | :mock,
            uart_pid: pid() | nil,
            baudrate: non_neg_integer(),
            pending_response: {pid(), reference()} | nil,
            response_buffer: binary(),
            sim_positions: %{optional(non_neg_integer()) => integer()}
          }
  end

  # =============================================================================
  # Client API
  # =============================================================================

  @doc """
  Start the Dynamixel bus manager.

  ## Options
  - `:port` - Serial port path (e.g., "/dev/ttyUSB0") or `:simulation`
  - `:baudrate` - Baud rate (default: 1_000_000)
  - `:name` - Optional GenServer name

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Write data to a motor register.

  Returns `:ok` on success or `{:error, reason}` on failure.
  """
  @spec write(bus(), motor_id(), address(), binary(), keyword()) ::
          :ok | {:error, term()}
  def write(bus, id, address, data, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(bus, {:write, id, address, data}, timeout + 100)
  end

  @doc """
  Read data from a motor register.

  Returns `{:ok, data}` on success or `{:error, reason}` on failure.
  """
  @spec read(bus(), motor_id(), address(), non_neg_integer(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  def read(bus, id, address, length, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(bus, {:read, id, address, length}, timeout + 100)
  end

  @doc """
  Ping a motor to check if it's responding.

  Returns `{:ok, model_number}` or `{:error, :timeout}`.
  """
  @spec ping(bus(), motor_id(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def ping(bus, id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    GenServer.call(bus, {:ping, id}, timeout + 100)
  end

  @doc """
  Sync write to multiple motors.

  This is the most efficient way to command multiple motors simultaneously.
  No response is expected from sync write operations.
  """
  @spec sync_write(bus(), [motor_id()], address(), non_neg_integer(), binary()) ::
          :ok | {:error, term()}
  def sync_write(bus, ids, address, data_length, values) do
    GenServer.call(bus, {:sync_write, ids, address, data_length, values})
  end

  @doc """
  Enable or disable torque on a motor.
  """
  @spec set_torque(bus(), motor_id(), boolean()) :: :ok | {:error, term()}
  def set_torque(bus, id, enable) do
    data = if enable, do: <<1>>, else: <<0>>
    write(bus, id, :torque_enable, data)
  end

  @doc """
  Set goal position in radians.
  """
  @spec set_position(bus(), motor_id(), float(), keyword()) :: :ok | {:error, term()}
  def set_position(bus, id, radians, _opts \\ []) do
    raw = Dynamixel.radians_to_position(radians)
    write(bus, id, :goal_position, <<raw::little-signed-32>>)
  end

  @doc """
  Get current position in radians.
  """
  @spec get_position(bus(), motor_id(), keyword()) :: {:ok, float()} | {:error, term()}
  def get_position(bus, id, _opts \\ []) do
    case read(bus, id, :present_position, 4) do
      {:ok, <<raw::little-signed-32>>} ->
        {:ok, Dynamixel.position_to_radians(raw)}

      error ->
        error
    end
  end

  @doc """
  Scan for all connected motors.
  """
  @spec scan(bus(), Range.t()) :: [motor_id()]
  def scan(bus, range \\ 0..252) do
    range
    |> Enum.filter(fn id ->
      case ping(bus, id, timeout: 20) do
        {:ok, _} -> true
        _ -> false
      end
    end)
  end

  @doc """
  Read arbitrary register (generic version).
  """
  @spec read_register(bus(), motor_id(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def read_register(bus, id, address, length) do
    case read(bus, id, address, length) do
      {:ok, data} ->
        # Convert to integer based on length
        value = case length do
          1 -> :binary.decode_unsigned(data, :little)
          2 -> :binary.decode_unsigned(data, :little)
          4 -> :binary.decode_unsigned(data, :little)
          _ -> data
        end
        {:ok, value}

      error ->
        error
    end
  end

  @doc """
  Get motor temperature in Celsius.
  """
  @spec get_temperature(bus(), motor_id()) :: {:ok, integer()} | {:error, term()}
  def get_temperature(bus, id) do
    # Present Temperature register is at address 146, 1 byte
    read_register(bus, id, 146, 1)
  end

  @doc """
  Get motor voltage in decivolts (divide by 10 for volts).
  """
  @spec get_voltage(bus(), motor_id()) :: {:ok, integer()} | {:error, term()}
  def get_voltage(bus, id) do
    # Present Input Voltage register is at address 144, 2 bytes
    read_register(bus, id, 144, 2)
  end

  @doc """
  Set goal position in radians (alias for set_position for clarity).
  """
  @spec set_goal_position(bus(), motor_id(), float()) :: :ok | {:error, term()}
  def set_goal_position(bus, id, radians) do
    set_position(bus, id, radians)
  end

  @doc """
  Verify that torque is in expected state.

  Returns `:ok` if torque matches expected, `{:error, :mismatch}` if not.
  """
  @spec verify_torque_state(bus(), motor_id(), boolean()) ::
          :ok | {:error, :mismatch | term()}
  def verify_torque_state(bus, id, expected_enabled) do
    # Torque Enable register is at address 64, 1 byte
    case read_register(bus, id, 64, 1) do
      {:ok, 1} when expected_enabled -> :ok
      {:ok, 0} when not expected_enabled -> :ok
      {:ok, _} -> {:error, :mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Get hardware error status byte.

  Returns error code where bits indicate:
  - Bit 0: Input Voltage Error
  - Bit 2: Overheating Error
  - Bit 3: Motor Encoder Error
  - Bit 4: Electrical Shock Error
  - Bit 5: Overload Error
  """
  @spec get_hardware_error(bus(), motor_id()) :: {:ok, integer()} | {:error, term()}
  def get_hardware_error(bus, id) do
    # Hardware Error Status register is at address 70, 1 byte
    read_register(bus, id, 70, 1)
  end

  @doc """
  Get operating mode.

  Returns mode number:
  - 0: Current Control Mode
  - 1: Velocity Control Mode
  - 3: Position Control Mode (default)
  - 4: Extended Position Control Mode
  - 5: Current-based Position Control Mode
  - 16: PWM Control Mode
  """
  @spec get_operating_mode(bus(), motor_id()) :: {:ok, integer()} | {:error, term()}
  def get_operating_mode(bus, id) do
    # Operating Mode register is at address 11, 1 byte
    read_register(bus, id, 11, 1)
  end

  # =============================================================================
  # Bus Watchdog (Hardware Safety Feature)
  # =============================================================================

  # Bus watchdog register address
  @bus_watchdog_address 98

  @doc """
  Enable bus watchdog on specified motors.

  The bus watchdog is a CRITICAL hardware safety feature. When enabled, if no
  motor command is received within the timeout, the motor automatically disables
  torque - the robot goes limp (safe state).

  This is NOT used by Pollen's Python SDK but is essential for safety.

  ## Arguments
  - `bus` - The DynamixelBus process
  - `ids` - List of motor IDs to enable watchdog on
  - `timeout_ms` - Timeout in milliseconds (rounded to 20ms units, max 2540ms)

  ## Example

      # Enable 500ms watchdog on all motors when arming
      :ok = DynamixelBus.enable_bus_watchdog(bus, [10, 11, 12, 13, 14, 15, 16, 17, 18], 500)

  ## Safety

  The control loop must send commands to all motors faster than the timeout.
  At 50Hz (20ms period), a 500ms timeout gives 25 missed cycles before stopping.
  """
  @spec enable_bus_watchdog(bus(), [motor_id()], non_neg_integer()) :: :ok | {:error, term()}
  def enable_bus_watchdog(bus, ids, timeout_ms \\ 500) do
    # Convert ms to 20ms units (register value)
    # Value 25 = 500ms, Value 50 = 1000ms, etc.
    timeout_units = timeout_ms |> div(20) |> max(1) |> min(127)
    values = for _ <- ids, into: <<>>, do: <<timeout_units::8>>

    sync_write(bus, ids, @bus_watchdog_address, 1, values)
  end

  @doc """
  Disable bus watchdog on specified motors.

  Call this during graceful disarm to prevent false watchdog triggers
  during idle periods.
  """
  @spec disable_bus_watchdog(bus(), [motor_id()]) :: :ok | {:error, term()}
  def disable_bus_watchdog(bus, ids) do
    values = for _ <- ids, into: <<>>, do: <<0::8>>
    sync_write(bus, ids, @bus_watchdog_address, 1, values)
  end

  @doc """
  Read bus watchdog status from a single motor.

  Returns:
  - 0 = disabled
  - 1-127 = timeout value in 20ms units
  - 255 = watchdog was triggered (motor went to safe state)
  """
  @spec read_bus_watchdog(bus(), motor_id()) :: {:ok, integer()} | {:error, term()}
  def read_bus_watchdog(bus, id) do
    read_register(bus, id, @bus_watchdog_address, 1)
  end

  @doc """
  Check which motors have had their watchdog triggered.

  When a watchdog fires (status = 255), the motor has disabled itself
  due to communication timeout. Returns list of motor IDs that triggered.

  ## Example

      case DynamixelBus.check_watchdog_triggered(bus, [10, 11, 12]) do
        {:ok, []} -> :all_healthy
        {:ok, [11, 12]} -> {:watchdog_fired, [11, 12]}
      end
  """
  @spec check_watchdog_triggered(bus(), [motor_id()]) :: {:ok, [motor_id()]} | {:error, term()}
  def check_watchdog_triggered(bus, ids) do
    triggered =
      ids
      |> Enum.filter(fn id ->
        case read_bus_watchdog(bus, id) do
          {:ok, 255} -> true
          _ -> false
        end
      end)

    {:ok, triggered}
  end

  @doc """
  Reset watchdog on motors where it was triggered.

  After a watchdog fires, the motor stays disabled until reset.
  This clears the triggered state and optionally sets a new timeout.

  ## Arguments
  - `motor_ids` - IDs of motors to reset
  - `new_timeout_ms` - New timeout (0 = leave disabled, >0 = re-enable)
  """
  @spec reset_watchdog(bus(), [motor_id()], non_neg_integer()) :: :ok | {:error, term()}
  def reset_watchdog(bus, ids, new_timeout_ms \\ 500) do
    # First disable (clears triggered state)
    :ok = disable_bus_watchdog(bus, ids)

    # Then re-enable if requested
    if new_timeout_ms > 0 do
      enable_bus_watchdog(bus, ids, new_timeout_ms)
    else
      :ok
    end
  end

  # =============================================================================
  # Server Implementation
  # =============================================================================

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, "/dev/ttyUSB0")
    baudrate = Keyword.get(opts, :baudrate, 1_000_000)

    state = %State{
      port: port,
      baudrate: baudrate,
      response_buffer: <<>>,
      sim_positions: HomePositions.all()
    }

    case open_port(state) do
      {:ok, state} ->
        Logger.info("[DynamixelBus] Started on #{port} at #{baudrate} baud")
        {:ok, state}

      {:error, reason} ->
        Logger.error("[DynamixelBus] Failed to open #{port}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:write, id, address, data}, _from, %State{port: mode} = state)
      when mode in [:simulation, :mock] do
    address = resolve_address(address)
    state = maybe_update_sim_position(state, id, address, data)
    {:reply, :ok, state}
  end

  def handle_call({:write, id, address, data}, _from, state) do
    address = resolve_address(address)
    packet = Dynamixel.build_write_packet(id, address, data)

    case send_and_receive(state, packet) do
      {:ok, {^id, error_byte, _params}, state} ->
        # Bit 7 (0x80) is Alert bit - not an error, just status indicator
        actual_error = Bitwise.band(error_byte, 0x7F)

        if actual_error == 0 do
          {:reply, :ok, state}
        else
          {:reply, {:error, {:motor_error, actual_error}}, state}
        end

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:read, id, address, length}, _from, %State{port: mode} = state)
      when mode in [:simulation, :mock] do
    address = resolve_address(address)
    {:reply, {:ok, simulated_read_bytes(state, id, address, length)}, state}
  end

  def handle_call({:read, id, address, length}, _from, state) do
    address = resolve_address(address)
    packet = Dynamixel.build_read_packet(id, address, length)

    case send_and_receive(state, packet) do
      {:ok, {^id, error_byte, params}, state} ->
        # Bit 7 (0x80) is Alert bit - not an error, just status indicator
        actual_error = Bitwise.band(error_byte, 0x7F)

        if actual_error == 0 do
          {:reply, {:ok, params}, state}
        else
          {:reply, {:error, {:motor_error, actual_error}}, state}
        end

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:ping, id}, _from, state) do
    packet = Dynamixel.build_ping_packet(id)

    case send_and_receive(state, packet) do
      {:ok, {^id, error_byte, <<model::little-16, _rest::binary>>}, state} ->
        # Bit 7 (0x80) is Alert bit - not an error, just status indicator
        # Bits 0-6 are actual error code - only fail if non-zero
        actual_error = Bitwise.band(error_byte, 0x7F)

        if actual_error == 0 do
          {:reply, {:ok, model}, state}
        else
          {:reply, {:error, {:motor_error, actual_error}}, state}
        end

      {:ok, {^id, error_code, _params}, state} ->
        {:reply, {:error, {:motor_error, error_code}}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:sync_write, ids, address, data_length, values}, _from, state) do
    address = resolve_address(address)
    packet = Dynamixel.build_sync_write_packet(ids, address, data_length, values)

    # Sync write doesn't expect a response
    case send_packet(state, packet) do
      :ok ->
        state =
          if state.port in [:simulation, :mock] do
            maybe_update_sim_positions(state, ids, address, data_length, values)
          else
            Process.sleep(@hardware_sync_write_delay_ms)
            state
          end

        {:reply, :ok, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info({:circuits_uart, _port, data}, state) do
    # Accumulate data in buffer
    new_buffer = state.response_buffer <> data
    {:noreply, %{state | response_buffer: new_buffer}}
  end

  @impl true
  def handle_info(msg, state) do
    Logger.warning("[DynamixelBus] Unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  defp open_port(%State{port: :simulation} = state) do
    Logger.info("[DynamixelBus] Using simulation mode")
    {:ok, %{state | uart_pid: nil}}
  end

  defp open_port(%State{port: :mock} = state) do
    Logger.info("[DynamixelBus] Using mock mode")
    {:ok, %{state | uart_pid: nil}}
  end

  defp open_port(%State{port: port, baudrate: baudrate} = state) do
    uart_opts = [
      speed: baudrate,
      data_bits: 8,
      stop_bits: 1,
      parity: :none,
      flow_control: :none,
      active: true
      # No framing - raw binary for Dynamixel protocol
    ]

    uart_module = :"Elixir.Circuits.UART"

    if Code.ensure_loaded?(uart_module) do
      case apply(uart_module, :start_link, []) do
        {:ok, uart_pid} ->
          case apply(uart_module, :open, [uart_pid, port, uart_opts]) do
            :ok ->
              {:ok, %{state | uart_pid: uart_pid}}

            {:error, reason} ->
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      Logger.warning("[DynamixelBus] Circuits.UART not available - hardware mode disabled")
      {:error, :uart_not_available}
    end
  end

  defp send_packet(%State{uart_pid: nil, port: mode}, _packet)
       when mode in [:simulation, :mock] do
    :ok
  end

  defp send_packet(%State{uart_pid: uart_pid}, packet) do
    uart_module = :"Elixir.Circuits.UART"

    if Code.ensure_loaded?(uart_module) do
      apply(uart_module, :write, [uart_pid, packet])
    else
      :ok
    end
  end

  defp send_and_receive(%State{port: :simulation} = state, packet) do
    # Extract motor ID from packet (Protocol 2.0: ID is at byte index 4)
    # Header: 0xFF 0xFF 0xFD 0x00 <ID> ...
    motor_id = case packet do
      <<0xFF, 0xFF, 0xFD, 0x00, id, _rest::binary>> -> id
      _ -> 0
    end
    # Simulation returns success with the correct motor ID
    {:ok, {motor_id, 0, <<0::32>>}, state}
  end

  defp send_and_receive(%State{port: :mock} = state, packet) do
    # Extract motor ID from packet
    motor_id = case packet do
      <<0xFF, 0xFF, 0xFD, 0x00, id, _rest::binary>> -> id
      _ -> 0
    end
    # Mock returns success with the correct motor ID
    {:ok, {motor_id, 0, <<0::32>>}, state}
  end

  defp send_and_receive(state, packet) do
    # Clear buffer
    state = %{state | response_buffer: <<>>}

    case send_packet(state, packet) do
      :ok ->
        wait_for_response(state, @default_timeout)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp wait_for_response(state, timeout) when timeout <= 0 do
    {:error, :timeout, state}
  end

  defp wait_for_response(state, timeout) do
    receive do
      {:circuits_uart, _port, data} ->
        new_buffer = state.response_buffer <> data
        state = %{state | response_buffer: new_buffer}

        case Dynamixel.parse_status_packet(new_buffer) do
          {:ok, {id, error_code, params}} ->
            {:ok, {id, error_code, params}, %{state | response_buffer: <<>>}}

          {:error, :invalid_packet} ->
            # Need more data, keep waiting
            wait_for_response(state, timeout - 5)
        end
    after
      5 ->
        # Check buffer for complete packet
        case Dynamixel.parse_status_packet(state.response_buffer) do
          {:ok, {id, error_code, params}} ->
            {:ok, {id, error_code, params}, %{state | response_buffer: <<>>}}

          {:error, _} ->
            wait_for_response(state, timeout - 5)
        end
    end
  end

  defp maybe_update_sim_position(state, id, address, <<pos::little-signed-32>>) do
    if address == resolve_address(:goal_position) do
      %{state | sim_positions: Map.put(state.sim_positions, id, pos)}
    else
      state
    end
  end

  defp maybe_update_sim_position(state, _id, _address, _data), do: state

  defp maybe_update_sim_positions(state, ids, address, 4, values) do
    if address == resolve_address(:goal_position) do
      chunks =
        case values do
          bin when is_binary(bin) -> for <<chunk::binary-size(4) <- bin>>, do: chunk
          list when is_list(list) -> list
          _ -> []
        end

      updated =
        Enum.zip(ids, chunks)
        |> Enum.reduce(state.sim_positions, fn
          {id, <<pos::little-signed-32>>}, acc -> Map.put(acc, id, pos)
          _, acc -> acc
        end)

      %{state | sim_positions: updated}
    else
      state
    end
  end

  defp maybe_update_sim_positions(state, _ids, _address, _data_length, _values), do: state

  defp simulated_read_bytes(state, id, address, length) do
    cond do
      address == resolve_address(:present_position) and length == 4 ->
        pos = Map.get(state.sim_positions, id, HomePositions.get(id) || 2048)
        <<pos::little-signed-32>>

      address == resolve_address(:present_temperature) and length == 1 ->
        <<35>>

      true ->
        <<0::size(length * 8)>>
    end
  end

  defp resolve_address(address) when is_atom(address) do
    Dynamixel.address(address) || raise "Unknown address: #{address}"
  end

  defp resolve_address(address) when is_integer(address), do: address
end
