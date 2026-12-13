defmodule Oira.Kinematics.Calibration do
  @moduledoc """
  Calibration utilities for converting between radians and motor ticks.

  ## The Conversion Problem

  - Pollen IK returns joint angles in **radians** (-π to +π)
  - Dynamixel motors work in **ticks** (0 to 4095 for XL330)
  - Home position = neutral pose = 0 radians from IK

  ## Conversion Formula

      final_ticks = home_ticks + (radians * ticks_per_radian)

  Where:
  - home_ticks = motor position when robot is in neutral pose
  - ticks_per_radian = 4096 / (2π) ≈ 651.9

  ## XL330 Motor Specifications

  - Resolution: 4096 positions per revolution (12-bit)
  - Position range: 0 to 4095
  - Angle range: 0° to 360° (or -180° to +180° in extended mode)
  """

  alias Oira.Motor.StateTable

  # XL330-M288 specifications
  @ticks_per_revolution 4096
  @radians_per_revolution 2 * :math.pi()
  @ticks_per_radian @ticks_per_revolution / @radians_per_revolution

  # Stewart platform motor IDs
  @stewart_ids [11, 12, 13, 14, 15, 16]

  @doc """
  Convert radians to motor ticks, offset from home position.

  ## Parameters

  - `radians` - Joint angle in radians (from IK)
  - `home_ticks` - Home position in motor ticks

  ## Example

      iex> Calibration.radians_to_ticks(0.0, 2048)
      2048  # No offset from home

      iex> Calibration.radians_to_ticks(0.1, 2048)
      2113  # ~65 ticks offset

      iex> Calibration.radians_to_ticks(:math.pi(), 2048)
      4096  # Half revolution from home
  """
  @spec radians_to_ticks(float(), integer()) :: integer()
  def radians_to_ticks(radians, home_ticks) when is_float(radians) and is_integer(home_ticks) do
    offset = round(radians * @ticks_per_radian)
    home_ticks + offset
  end

  @doc """
  Convert motor ticks to radians, relative to home position.

  ## Parameters

  - `ticks` - Current motor position in ticks
  - `home_ticks` - Home position in motor ticks

  ## Example

      iex> Calibration.ticks_to_radians(2048, 2048)
      0.0  # At home position

      iex> Calibration.ticks_to_radians(2113, 2048)
      ~0.1  # 65 ticks from home
  """
  @spec ticks_to_radians(integer(), integer()) :: float()
  def ticks_to_radians(ticks, home_ticks) when is_integer(ticks) and is_integer(home_ticks) do
    offset = ticks - home_ticks
    offset / @ticks_per_radian
  end

  @doc """
  Convert list of 6 Stewart joint angles (radians) to motor positions (ticks).

  Uses home positions from StateTable.

  ## Parameters

  - `radians_list` - List of 6 joint angles [s1, s2, s3, s4, s5, s6]

  ## Returns

  - `{:ok, %{11 => ticks, 12 => ticks, ...}}` - Motor position map
  - `{:error, reason}` - If home positions not available
  """
  @spec stewart_radians_to_positions([float()]) ::
          {:ok, %{non_neg_integer() => integer()}} | {:error, term()}
  def stewart_radians_to_positions(radians_list) when length(radians_list) == 6 do
    positions =
      @stewart_ids
      |> Enum.zip(radians_list)
      |> Enum.map(fn {motor_id, radians} ->
        case StateTable.get_home(motor_id) do
          {:ok, home} ->
            {motor_id, radians_to_ticks(radians, home)}

          :error ->
            {motor_id, :error}
        end
      end)

    # Check for errors
    errors = Enum.filter(positions, fn {_, v} -> v == :error end)

    if errors == [] do
      {:ok, Map.new(positions)}
    else
      missing = Enum.map(errors, fn {id, _} -> id end)
      {:error, {:missing_home_positions, missing}}
    end
  end

  @doc """
  Convert current Stewart motor positions (ticks) to joint angles (radians).

  Uses home positions from StateTable.

  ## Returns

  - `{:ok, [s1, s2, s3, s4, s5, s6]}` - Joint angles in radians
  - `{:error, reason}` - If positions/home not available
  """
  @spec stewart_positions_to_radians() :: {:ok, [float()]} | {:error, term()}
  def stewart_positions_to_radians do
    radians =
      Enum.map(@stewart_ids, fn motor_id ->
        with {:ok, position} <- StateTable.get_position(motor_id),
             {:ok, home} <- StateTable.get_home(motor_id) do
          {:ok, ticks_to_radians(position, home)}
        else
          :error -> {:error, motor_id}
        end
      end)

    errors = Enum.filter(radians, &match?({:error, _}, &1))

    if errors == [] do
      angles = Enum.map(radians, fn {:ok, angle} -> angle end)
      {:ok, angles}
    else
      missing = Enum.map(errors, fn {:error, id} -> id end)
      {:error, {:missing_motor_data, missing}}
    end
  end

  @doc """
  Get all home positions for Stewart motors.

  ## Returns

  - `{:ok, %{11 => home, 12 => home, ...}}`
  - `{:error, {:missing, [ids]}}`
  """
  @spec get_stewart_homes() :: {:ok, %{non_neg_integer() => integer()}} | {:error, term()}
  def get_stewart_homes do
    homes =
      Enum.map(@stewart_ids, fn id ->
        case StateTable.get_home(id) do
          {:ok, home} -> {id, home}
          :error -> {id, :error}
        end
      end)

    errors = Enum.filter(homes, fn {_, v} -> v == :error end)

    if errors == [] do
      {:ok, Map.new(homes)}
    else
      missing = Enum.map(errors, fn {id, _} -> id end)
      {:error, {:missing, missing}}
    end
  end

  @doc "Get ticks per radian constant"
  @spec ticks_per_radian() :: float()
  def ticks_per_radian, do: @ticks_per_radian

  @doc "Get Stewart motor IDs"
  @spec stewart_ids() :: [non_neg_integer()]
  def stewart_ids, do: @stewart_ids
end
