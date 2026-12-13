defmodule Oira.Motor.Math do
  @moduledoc """
  Pure functions for motor position calculations.

  ## Jose Valim Pattern: Pure Functions in Modules

  No GenServers needed for calculations.
  These functions are easily testable and composable.

  ## Position Encoding

  Dynamixel Protocol 2.0 uses little-endian signed 32-bit integers
  for position values (even though XL-330 only uses 0-4095 range).
  """

  @doc """
  Clamp position to motor limits.

  ## Examples

      iex> Oira.Motor.Math.clamp(2900, 1000, 2800)
      2800

      iex> Oira.Motor.Math.clamp(500, 1000, 3000)
      1000

      iex> Oira.Motor.Math.clamp(2000, 1000, 3000)
      2000
  """
  @spec clamp(integer(), integer(), integer()) :: integer()
  def clamp(pos, min, max) when is_integer(pos) and is_integer(min) and is_integer(max) do
    pos |> max(min) |> min(max)
  end

  @doc """
  Calculate position with delta from home.

  ## Examples

      iex> Oira.Motor.Math.relative(2000, 400)
      2400

      iex> Oira.Motor.Math.relative(2000, -400)
      1600
  """
  @spec relative(integer(), integer()) :: integer()
  def relative(home, delta) when is_integer(home) and is_integer(delta) do
    home + delta
  end

  @doc """
  Check if position is within limits.

  ## Examples

      iex> Oira.Motor.Math.within_limits?(2000, 1000, 3000)
      true

      iex> Oira.Motor.Math.within_limits?(3100, 1000, 3000)
      false
  """
  @spec within_limits?(integer(), integer(), integer()) :: boolean()
  def within_limits?(pos, min, max)
      when is_integer(pos) and is_integer(min) and is_integer(max) do
    pos >= min and pos <= max
  end

  @doc """
  Encode position for Dynamixel Protocol 2.0.

  Returns little-endian signed 32-bit binary.

  ## Examples

      iex> Oira.Motor.Math.encode_position(2000)
      <<208, 7, 0, 0>>
  """
  @spec encode_position(integer()) :: binary()
  def encode_position(pos) when is_integer(pos) do
    <<pos::little-signed-32>>
  end

  @doc """
  Decode position from Dynamixel Protocol 2.0 binary.

  ## Examples

      iex> Oira.Motor.Math.decode_position(<<208, 7, 0, 0>>)
      {:ok, 2000}

      iex> Oira.Motor.Math.decode_position(<<1, 2, 3>>)
      :error
  """
  @spec decode_position(binary()) :: {:ok, integer()} | :error
  def decode_position(<<pos::little-signed-32>>) do
    {:ok, pos}
  end

  def decode_position(_), do: :error

  @doc """
  Convert ticks to degrees.

  Dynamixel XL-330: 4096 ticks = 360°
  Center (2048) = 0°

  ## Examples

      iex> Oira.Motor.Math.ticks_to_degrees(2048)
      0.0

      iex> Oira.Motor.Math.ticks_to_degrees(3072)
      90.0
  """
  @spec ticks_to_degrees(integer()) :: float()
  def ticks_to_degrees(ticks) when is_integer(ticks) do
    (ticks - 2048) * (360.0 / 4096.0)
  end

  @doc """
  Convert degrees to ticks.

  ## Examples

      iex> Oira.Motor.Math.degrees_to_ticks(0.0)
      2048

      iex> Oira.Motor.Math.degrees_to_ticks(90.0)
      3072
  """
  @spec degrees_to_ticks(number()) :: integer()
  def degrees_to_ticks(degrees) when is_number(degrees) do
    round(degrees / (360.0 / 4096.0) + 2048)
  end

  @radians_per_tick 2.0 * :math.pi() / 4096.0

  @doc """
  Convert Dynamixel ticks to radians relative to `home_ticks` (default: 2048).

  ## Examples

      iex> Oira.Motor.Math.ticks_to_radians(2048)
      0.0

      iex> Oira.Motor.Math.ticks_to_radians(2083, 2083)
      0.0
  """
  @spec ticks_to_radians(integer(), integer()) :: float()
  def ticks_to_radians(ticks, home_ticks \\ 2048)
      when is_integer(ticks) and is_integer(home_ticks) do
    (ticks - home_ticks) * @radians_per_tick
  end

  @doc """
  Convert radians to Dynamixel ticks relative to `home_ticks` (default: 2048).

  ## Examples

      iex> Oira.Motor.Math.radians_to_ticks(0.0)
      2048

      iex> Oira.Motor.Math.radians_to_ticks(0.0, 2083)
      2083
  """
  @spec radians_to_ticks(number(), integer()) :: integer()
  def radians_to_ticks(radians, home_ticks \\ 2048)
      when is_number(radians) and is_integer(home_ticks) do
    round(radians / @radians_per_tick + home_ticks)
  end

  @doc """
  Calculate movement delta required to reach target from current.

  ## Examples

      iex> Oira.Motor.Math.delta(2000, 2400)
      400

      iex> Oira.Motor.Math.delta(2400, 2000)
      -400
  """
  @spec delta(integer(), integer()) :: integer()
  def delta(current, target) when is_integer(current) and is_integer(target) do
    target - current
  end

  @doc """
  Clamp position using config struct.

  Convenience function that extracts limits from config.
  """
  @spec clamp_to_config(integer(), Oira.Motor.Config.t()) :: integer()
  def clamp_to_config(pos, %Oira.Motor.Config{} = config) do
    clamp(pos, config.min_position, config.max_position)
  end
end
