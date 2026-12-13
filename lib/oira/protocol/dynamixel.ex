defmodule Oira.Protocol.Dynamixel do
  @moduledoc """
  Dynamixel Protocol 2.0 implementation.

  This module provides high-performance packet building and parsing
  for communicating with Dynamixel servos via Zig NIFs.

  ## Protocol Overview

  Dynamixel Protocol 2.0 uses a packet structure:
  - Header: `0xFF 0xFF 0xFD 0x00`
  - ID: Motor ID (0-252, 0xFE for broadcast)
  - Length: 2 bytes, little-endian
  - Instruction: Command type
  - Parameters: Variable length
  - CRC: 16-bit CRC

  ## NIF Integration

  This module uses Zigler to compile high-performance Zig code
  for packet building with compile-time CRC tables.

  ## Usage

      # Build a write packet
      packet = Dynamixel.build_write_packet(10, 116, <<1024::little-32>>)

      # Build a sync write for multiple motors
      packet = Dynamixel.build_sync_write_packet(
        [11, 12, 13],
        116,
        4,
        <<1000::little-32, 1100::little-32, 1200::little-32>>
      )

  """

  import Bitwise

  # Control table addresses (XL330/XC330 series)
  @addresses %{
    # EEPROM
    model_number: 0,
    model_information: 2,
    firmware_version: 6,
    id: 7,
    baud_rate: 8,
    return_delay_time: 9,
    drive_mode: 10,
    operating_mode: 11,
    secondary_id: 12,
    protocol_type: 13,
    homing_offset: 20,
    moving_threshold: 24,
    temperature_limit: 31,
    max_voltage_limit: 32,
    min_voltage_limit: 34,
    pwm_limit: 36,
    current_limit: 38,
    velocity_limit: 44,
    max_position_limit: 48,
    min_position_limit: 52,
    startup_configuration: 60,
    shutdown: 63,
    # RAM
    torque_enable: 64,
    led: 65,
    status_return_level: 68,
    registered_instruction: 69,
    hardware_error_status: 70,
    velocity_i_gain: 76,
    velocity_p_gain: 78,
    position_d_gain: 80,
    position_i_gain: 82,
    position_p_gain: 84,
    feedforward_2nd_gain: 88,
    feedforward_1st_gain: 90,
    bus_watchdog: 98,
    goal_pwm: 100,
    goal_current: 102,
    goal_velocity: 104,
    profile_acceleration: 108,
    profile_velocity: 112,
    goal_position: 116,
    realtime_tick: 120,
    moving: 122,
    moving_status: 123,
    present_pwm: 124,
    present_current: 126,
    present_velocity: 128,
    present_position: 132,
    velocity_trajectory: 136,
    position_trajectory: 140,
    present_input_voltage: 144,
    present_temperature: 146
  }

  @type motor_id :: 0..252
  @type address :: non_neg_integer()
  @type packet :: binary()

  @doc """
  Get the address for a named register.

  ## Examples

      iex> Dynamixel.address(:goal_position)
      116

      iex> Dynamixel.address(:present_position)
      132

  """
  @spec address(atom()) :: address() | nil
  def address(name) when is_atom(name), do: Map.get(@addresses, name)

  @doc """
  Calculate CRC16 for Dynamixel protocol.
  """
  @spec crc16(binary()) :: non_neg_integer()
  def crc16(data) when is_binary(data), do: nif_crc16(data)

  @doc """
  Build a write instruction packet.

  ## Parameters
  - `id` - Motor ID (0-252)
  - `address` - Register address or atom name
  - `data` - Binary data to write

  ## Examples

      # Write goal position (1024) to motor 10
      Dynamixel.build_write_packet(10, :goal_position, <<1024::little-32>>)

      # Same with raw address
      Dynamixel.build_write_packet(10, 116, <<1024::little-32>>)

  """
  @spec build_write_packet(motor_id(), address() | atom(), binary()) :: packet()
  def build_write_packet(id, address, data) when is_atom(address) do
    build_write_packet(id, address(address), data)
  end

  def build_write_packet(id, address, data) when is_integer(address) do
    nif_build_write_packet(id, address, data)
  end

  @doc """
  Build a read instruction packet.

  ## Parameters
  - `id` - Motor ID
  - `address` - Register address or atom name
  - `length` - Number of bytes to read

  ## Examples

      # Read present position from motor 10
      Dynamixel.build_read_packet(10, :present_position, 4)

  """
  @spec build_read_packet(motor_id(), address() | atom(), non_neg_integer()) :: packet()
  def build_read_packet(id, address, length) when is_atom(address) do
    build_read_packet(id, address(address), length)
  end

  def build_read_packet(id, address, length) when is_integer(address) do
    nif_build_read_packet(id, address, length)
  end

  @doc """
  Build a ping packet.
  """
  @spec build_ping_packet(motor_id()) :: packet()
  def build_ping_packet(id), do: nif_build_ping_packet(id)

  @doc """
  Build a sync write packet for multiple motors.

  This is the most efficient way to command multiple motors simultaneously.

  ## Parameters
  - `ids` - List of motor IDs
  - `address` - Register address or atom name
  - `data_length` - Bytes per motor
  - `values` - Concatenated values for all motors

  ## Examples

      # Set goal positions for 3 Stewart motors
      Dynamixel.build_sync_write_packet(
        [11, 12, 13],
        :goal_position,
        4,
        <<1000::little-32, 1100::little-32, 1200::little-32>>
      )

  """
  @spec build_sync_write_packet([motor_id()], address() | atom(), non_neg_integer(), binary()) ::
          packet()
  def build_sync_write_packet(ids, address, data_length, values) when is_atom(address) do
    build_sync_write_packet(ids, address(address), data_length, values)
  end

  def build_sync_write_packet(ids, address, data_length, values)
      when is_list(ids) and is_integer(address) do
    ids_binary = :erlang.list_to_binary(ids)
    nif_build_sync_write_packet(ids_binary, address, data_length, values)
  end

  @doc """
  Parse a status packet response.

  Returns `{:ok, {id, error_code, params}}` or `{:error, reason}`.

  ## Examples

      {:ok, {10, 0, <<1024::little-32>>}} = Dynamixel.parse_status_packet(response)

  """
  @spec parse_status_packet(binary()) ::
          {:ok, {motor_id(), non_neg_integer(), binary()}} | {:error, atom()}
  def parse_status_packet(data) when is_binary(data) do
    case nif_parse_status_packet(data) do
      {id, error, params} -> {:ok, {id, error, params}}
      nil -> {:error, :invalid_packet}
    end
  end

  @doc """
  Convert raw position value to radians.

  ## Examples

      iex> Dynamixel.position_to_radians(2048)
      3.141592653589793

  """
  @spec position_to_radians(integer()) :: float()
  def position_to_radians(raw), do: nif_position_to_radians(raw)

  @doc """
  Convert radians to raw position value.

  ## Examples

      iex> Dynamixel.radians_to_position(3.141592653589793)
      2048

  """
  @spec radians_to_position(float()) :: integer()
  def radians_to_position(radians), do: nif_radians_to_position(radians)

  # High-level helpers

  @doc """
  Build a torque enable/disable packet.
  """
  @spec build_torque_packet(motor_id(), boolean()) :: packet()
  def build_torque_packet(id, enable) do
    value = if enable, do: <<1>>, else: <<0>>
    build_write_packet(id, :torque_enable, value)
  end

  @doc """
  Build a goal position packet from radians.
  """
  @spec build_goal_position_packet(motor_id(), float()) :: packet()
  def build_goal_position_packet(id, radians) do
    raw = radians_to_position(radians)
    build_write_packet(id, :goal_position, <<raw::little-signed-32>>)
  end

  @doc """
  Build a sync write packet for goal positions (radians).
  """
  @spec build_sync_goal_positions([{motor_id(), float()}]) :: packet()
  def build_sync_goal_positions(id_position_pairs) do
    ids = Enum.map(id_position_pairs, fn {id, _} -> id end)

    values =
      id_position_pairs
      |> Enum.map(fn {_, radians} ->
        raw = radians_to_position(radians)
        <<raw::little-signed-32>>
      end)
      |> IO.iodata_to_binary()

    build_sync_write_packet(ids, :goal_position, 4, values)
  end

  # ===========================================================================
  # Pure Elixir implementation (used in host mode / when NIFs unavailable)
  # ===========================================================================

  # CRC16 lookup table for Dynamixel Protocol 2.0
  # Copied from Pollen Robotics rustypot:
  # https://github.com/pollen-robotics/rustypot/blob/develop/src/dynamixel_protocol/v2.rs
  @crc_table {
    0x0000, 0x8005, 0x800F, 0x000A, 0x801B, 0x001E, 0x0014, 0x8011,
    0x8033, 0x0036, 0x003C, 0x8039, 0x0028, 0x802D, 0x8027, 0x0022,
    0x8063, 0x0066, 0x006C, 0x8069, 0x0078, 0x807D, 0x8077, 0x0072,
    0x0050, 0x8055, 0x805F, 0x005A, 0x804B, 0x004E, 0x0044, 0x8041,
    0x80C3, 0x00C6, 0x00CC, 0x80C9, 0x00D8, 0x80DD, 0x80D7, 0x00D2,
    0x00F0, 0x80F5, 0x80FF, 0x00FA, 0x80EB, 0x00EE, 0x00E4, 0x80E1,
    0x00A0, 0x80A5, 0x80AF, 0x00AA, 0x80BB, 0x00BE, 0x00B4, 0x80B1,
    0x8093, 0x0096, 0x009C, 0x8099, 0x0088, 0x808D, 0x8087, 0x0082,
    0x8183, 0x0186, 0x018C, 0x8189, 0x0198, 0x819D, 0x8197, 0x0192,
    0x01B0, 0x81B5, 0x81BF, 0x01BA, 0x81AB, 0x01AE, 0x01A4, 0x81A1,
    0x01E0, 0x81E5, 0x81EF, 0x01EA, 0x81FB, 0x01FE, 0x01F4, 0x81F1,
    0x81D3, 0x01D6, 0x01DC, 0x81D9, 0x01C8, 0x81CD, 0x81C7, 0x01C2,
    0x0140, 0x8145, 0x814F, 0x014A, 0x815B, 0x015E, 0x0154, 0x8151,
    0x8173, 0x0176, 0x017C, 0x8179, 0x0168, 0x816D, 0x8167, 0x0162,
    0x8123, 0x0126, 0x012C, 0x8129, 0x0138, 0x813D, 0x8137, 0x0132,
    0x0110, 0x8115, 0x811F, 0x011A, 0x810B, 0x010E, 0x0104, 0x8101,
    0x8303, 0x0306, 0x030C, 0x8309, 0x0318, 0x831D, 0x8317, 0x0312,
    0x0330, 0x8335, 0x833F, 0x033A, 0x832B, 0x032E, 0x0324, 0x8321,
    0x0360, 0x8365, 0x836F, 0x036A, 0x837B, 0x037E, 0x0374, 0x8371,
    0x8353, 0x0356, 0x035C, 0x8359, 0x0348, 0x834D, 0x8347, 0x0342,
    0x03C0, 0x83C5, 0x83CF, 0x03CA, 0x83DB, 0x03DE, 0x03D4, 0x83D1,
    0x83F3, 0x03F6, 0x03FC, 0x83F9, 0x03E8, 0x83ED, 0x83E7, 0x03E2,
    0x83A3, 0x03A6, 0x03AC, 0x83A9, 0x03B8, 0x83BD, 0x83B7, 0x03B2,
    0x0390, 0x8395, 0x839F, 0x039A, 0x838B, 0x038E, 0x0384, 0x8381,
    0x0280, 0x8285, 0x828F, 0x028A, 0x829B, 0x029E, 0x0294, 0x8291,
    0x82B3, 0x02B6, 0x02BC, 0x82B9, 0x02A8, 0x82AD, 0x82A7, 0x02A2,
    0x82E3, 0x02E6, 0x02EC, 0x82E9, 0x02F8, 0x82FD, 0x82F7, 0x02F2,
    0x02D0, 0x82D5, 0x82DF, 0x02DA, 0x82CB, 0x02CE, 0x02C4, 0x82C1,
    0x8243, 0x0246, 0x024C, 0x8249, 0x0258, 0x825D, 0x8257, 0x0252,
    0x0270, 0x8275, 0x827F, 0x027A, 0x826B, 0x026E, 0x0264, 0x8261,
    0x0220, 0x8225, 0x822F, 0x022A, 0x823B, 0x023E, 0x0234, 0x8231,
    0x8213, 0x0216, 0x021C, 0x8219, 0x0208, 0x820D, 0x8207, 0x0202
  }

  defp nif_crc16(data) do
    # CRC16 matching Pollen Robotics rustypot implementation
    # See: https://github.com/pollen-robotics/rustypot/blob/develop/src/dynamixel_protocol/v2.rs
    data
    |> :binary.bin_to_list()
    |> Enum.reduce(0, fn byte, crc ->
      idx = bxor(crc >>> 8, byte) &&& 0xFF
      bxor(crc <<< 8, elem(@crc_table, idx)) &&& 0xFFFF
    end)
  end

  defp nif_build_write_packet(id, address, data) do
    instruction = 0x03  # Write
    params = <<address::little-16, data::binary>>
    build_packet(id, instruction, params)
  end

  defp nif_build_read_packet(id, address, length) do
    instruction = 0x02  # Read
    params = <<address::little-16, length::little-16>>
    build_packet(id, instruction, params)
  end

  defp nif_build_ping_packet(id) do
    instruction = 0x01  # Ping
    build_packet(id, instruction, <<>>)
  end

  defp nif_build_sync_write_packet(ids_binary, address, data_length, values) do
    instruction = 0x83  # Sync Write
    params = <<address::little-16, data_length::little-16>>

    # Interleave IDs with their values
    ids = :binary.bin_to_list(ids_binary)
    value_chunks = for <<chunk::binary-size(^data_length) <- values>>, do: chunk

    id_data_pairs =
      Enum.zip(ids, value_chunks)
      |> Enum.map(fn {id, chunk} -> <<id, chunk::binary>> end)
      |> IO.iodata_to_binary()

    build_packet(0xFE, instruction, <<params::binary, id_data_pairs::binary>>)
  end

  defp nif_parse_status_packet(<<0xFF, 0xFF, 0xFD, 0x00, id, length::little-16, 0x55, error, rest::binary>>) do
    param_length = length - 4
    case rest do
      <<params::binary-size(^param_length), _crc::16, _rest::binary>> ->
        {id, error, params}
      _ ->
        nil
    end
  end
  defp nif_parse_status_packet(_), do: nil

  defp nif_position_to_radians(raw) do
    # XL330: 0-4095 = 0° to 360°
    (raw - 2048) * :math.pi() / 2048.0
  end

  defp nif_radians_to_position(radians) do
    round(radians * 2048.0 / :math.pi() + 2048)
  end

  defp build_packet(id, instruction, params) do
    length = byte_size(params) + 3  # instruction + CRC16
    header = <<0xFF, 0xFF, 0xFD, 0x00, id, length::little-16, instruction>>
    packet_without_crc = <<header::binary, params::binary>>
    crc = nif_crc16(packet_without_crc)
    <<packet_without_crc::binary, crc::little-16>>
  end
end
