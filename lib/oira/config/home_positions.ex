defmodule Oira.Config.HomePositions do
  @moduledoc """
  Home/neutral positions for all motors.

  Captured 2025-12-30 during hardware testing session.
  Robot was in natural resting position.

  Use these as safe return points or animation baselines.
  """

  # Home positions in ticks (0-4095 range, 2048 = center)
  @home_positions %{
    10 => 2083,  # body_yaw     (3.1°)
    11 => 2595,  # stewart_1    (48.1°)
    12 => 1461,  # stewart_2    (-51.7°)
    13 => 2721,  # stewart_3    (59.2°)
    14 => 1499,  # stewart_4    (-48.3°)
    15 => 2532,  # stewart_5    (42.6°)
    16 => 1546,  # stewart_6    (-44.2°)
    17 => 466,   # antenna_L    (-139.2°)
    18 => 3460   # antenna_R    (124.3°)
  }

  @motor_names %{
    10 => :body_yaw,
    11 => :stewart_1,
    12 => :stewart_2,
    13 => :stewart_3,
    14 => :stewart_4,
    15 => :stewart_5,
    16 => :stewart_6,
    17 => :antenna_L,
    18 => :antenna_R
  }

  @doc "Get home position for a motor ID"
  def get(motor_id), do: Map.get(@home_positions, motor_id)

  @doc "Get all home positions"
  def all, do: @home_positions

  @doc "Get motor name by ID"
  def name(motor_id), do: Map.get(@motor_names, motor_id)

  @doc "Get Stewart platform motor IDs"
  def stewart_ids, do: [11, 12, 13, 14, 15, 16]

  @doc "Get antenna motor IDs"
  def antenna_ids, do: [17, 18]

  @doc "Get all motor IDs"
  def all_ids, do: [10, 11, 12, 13, 14, 15, 16, 17, 18]

  @doc "Convert ticks to degrees"
  def ticks_to_deg(ticks), do: (ticks - 2048) * 0.088

  @doc "Convert degrees to ticks"
  def deg_to_ticks(deg), do: round(deg / 0.088 + 2048)
end
