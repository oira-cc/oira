defmodule Oira.Kinematics.ReachyMini do
  @moduledoc """
  Kinematics implementation for Reachy Mini robot.

  Wraps the existing ReachyNif (Rust IK/FK) and provides
  the `Oira.Kinematics` behaviour interface for HuggingFace
  format conversion.

  ## Motor Layout

  - Motor 10: Base yaw rotation
  - Motors 11-16: Stewart platform (6 linear actuators)
  - Motor 17: Left antenna
  - Motor 18: Right antenna

  ## Conversion Flow

  ### task_to_positions (Import)

      HuggingFace frame
           ↓
      SE(3) matrix -> pose map
           ↓
      ReachyNif.inverse_kinematics -> 6 radians
           ↓
      radians -> ticks (2048-centered, EEPROM applies offset)
           ↓
      Motor positions map

  ### positions_to_task (Export)

      Motor positions map
           ↓
      ticks -> radians (2048-centered)
           ↓
      ReachyNif.forward_kinematics -> pose map
           ↓
      pose map -> SE(3) matrix
           ↓
      HuggingFace frame

  ## Motor Calibration

  Motors have homing offsets programmed in EEPROM (±1024 ticks for Stewart).
  We send 2048-centered tick values, the motor internally applies the offset.
  See: .ai/docs/specs/19_MOTOR_CALIBRATION_MISMATCH.md
  """

  @behaviour Oira.Kinematics

  alias Oira.Kinematics.ReachyNif

  # Motor IDs
  @base_motor 10
  @stewart_motors [11, 12, 13, 14, 15, 16]
  @antenna_left 17
  @antenna_right 18

  # Conversion constants
  @ticks_per_revolution 4096
  @radians_per_tick 2 * :math.pi() / @ticks_per_revolution

  # ==========================================================================
  # Behaviour Callbacks
  # ==========================================================================

  @impl true
  def task_to_positions(frame) when is_map(frame) do
    with {:ok, stewart_ticks} <- stewart_ik(frame["head"], frame["body_yaw"]),
         {:ok, {left_ant, right_ant}} <- antenna_ik(frame["antennas"]),
         {:ok, base_ticks} <- base_ik(frame["body_yaw"]) do
      positions =
        %{@base_motor => base_ticks}
        |> Map.merge(stewart_ticks)
        |> Map.put(@antenna_left, left_ant)
        |> Map.put(@antenna_right, right_ant)

      {:ok, positions}
    end
  end

  @impl true
  def positions_to_task(positions) when is_map(positions) do
    body_yaw = get_body_yaw(positions)

    with {:ok, head_matrix} <- stewart_fk(positions, body_yaw),
         {:ok, antennas} <- antenna_fk(positions),
         {:ok, body_yaw_out} <- base_fk(positions) do
      task_frame = %{
        "head" => head_matrix,
        "antennas" => antennas,
        "body_yaw" => body_yaw_out
      }

      {:ok, task_frame}
    end
  end

  # ==========================================================================
  # Stewart Platform (uses ReachyNif)
  # ==========================================================================

  defp stewart_ik(nil, _body_yaw), do: {:ok, stewart_center_map()}

  # HuggingFace wraps head in extra list: [[matrix]] -> unwrap first
  defp stewart_ik([head_matrix], body_yaw) when is_list(head_matrix) do
    stewart_ik(head_matrix, body_yaw)
  end

  defp stewart_ik(head_matrix, body_yaw) when is_list(head_matrix) do
    # 1. Convert SE(3) matrix to pose map
    pose = matrix_to_pose(head_matrix)

    # 2. Use ReachyNif for IK (pose -> 6 radians)
    case ReachyNif.inverse_kinematics(pose, body_yaw) do
      {:ok, radians} when is_list(radians) and length(radians) == 6 ->
        # 3. Convert radians to ticks (2048-centered, EEPROM applies offset)
        ticks_map =
          Enum.zip(@stewart_motors, radians)
          |> Enum.map(fn {motor_id, rad} ->
            {motor_id, radians_to_ticks(rad)}
          end)
          |> Map.new()

        {:ok, ticks_map}

      {:error, reason} ->
        {:error, {:stewart_ik_failed, reason}}

      other ->
        {:error, {:unexpected_ik_result, other}}
    end
  end

  defp stewart_fk(positions, body_yaw) do
    # 1. Extract Stewart ticks and convert to radians (2048-centered)
    radians =
      Enum.map(@stewart_motors, fn motor_id ->
        ticks = Map.get(positions, motor_id, 2048)
        ticks_to_radians(ticks)
      end)

    # 2. Use ReachyNif for FK (radians -> pose)
    case ReachyNif.forward_kinematics(radians, body_yaw) do
      {:ok, pose} when is_map(pose) ->
        # 3. Convert pose map to SE(3) matrix
        matrix = pose_to_matrix(pose)
        {:ok, matrix}

      {:error, reason} ->
        {:error, {:stewart_fk_failed, reason}}
    end
  end

  # ==========================================================================
  # Antenna (simple radians <-> ticks)
  # ==========================================================================

  defp antenna_ik(nil), do: {:ok, {2048, 2048}}

  defp antenna_ik([left_rad, right_rad]) when is_number(left_rad) and is_number(right_rad) do
    left_ticks = radians_to_ticks(left_rad)
    right_ticks = radians_to_ticks(right_rad)
    {:ok, {left_ticks, right_ticks}}
  end

  defp antenna_ik(_), do: {:ok, {2048, 2048}}

  defp antenna_fk(positions) do
    left_ticks = Map.get(positions, @antenna_left, 2048)
    right_ticks = Map.get(positions, @antenna_right, 2048)

    left_rad = ticks_to_radians(left_ticks)
    right_rad = ticks_to_radians(right_ticks)

    {:ok, [left_rad, right_rad]}
  end

  # ==========================================================================
  # Base (simple radians <-> ticks)
  # ==========================================================================

  defp base_ik(nil), do: {:ok, 2048}

  defp base_ik(yaw_rad) when is_number(yaw_rad) do
    ticks = radians_to_ticks(yaw_rad)
    {:ok, ticks}
  end

  defp base_ik(_), do: {:ok, 2048}

  defp base_fk(positions) do
    ticks = Map.get(positions, @base_motor, 2048)
    rad = ticks_to_radians(ticks)
    {:ok, rad}
  end

  defp get_body_yaw(positions) do
    base_ticks = Map.get(positions, @base_motor, 2048)
    ticks_to_radians(base_ticks)
  end

  # ==========================================================================
  # SE(3) Matrix <-> Pose Map Conversion
  # ==========================================================================

  @doc false
  def matrix_to_pose(matrix) when is_list(matrix) do
    # Extract from 4x4: [[r11,r12,r13,tx], [r21,r22,r23,ty], [r31,r32,r33,tz], [0,0,0,1]]
    [[r11, r12, _r13, tx], [r21, r22, _r23, ty], [r31, r32, r33, tz], _] = matrix

    # ZYX Euler extraction (matches ReachyNif algorithm)
    pitch = :math.asin(clamp(-r31, -1.0, 1.0))

    {roll, yaw} =
      if abs(:math.cos(pitch)) > 1.0e-6 do
        {:math.atan2(r32, r33), :math.atan2(r21, r11)}
      else
        # Gimbal lock
        {:math.atan2(-r12, r22), 0.0}
      end

    # HuggingFace stores tz=0 as "neutral height"
    # ReachyNif.pose_to_transform adds HEAD_Z_OFFSET internally
    # So we pass tz directly - DON'T subtract offset here
    %{
      x: tx,
      y: ty,
      z: tz,
      roll: roll,
      pitch: pitch,
      yaw: yaw
    }
  end

  @doc false
  def pose_to_matrix(%{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw}) do
    # Build rotation matrix from Euler angles (ZYX order)
    cr = :math.cos(roll)
    sr = :math.sin(roll)
    cp = :math.cos(pitch)
    sp = :math.sin(pitch)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)

    # z passes through directly - matches matrix_to_pose (no offset handling here)
    # ReachyNif handles offset internally
    [
      [cy * cp, cy * sp * sr - sy * cr, cy * sp * cr + sy * sr, x],
      [sy * cp, sy * sp * sr + cy * cr, sy * sp * cr - cy * sr, y],
      [-sp, cp * sr, cp * cr, z],
      [0.0, 0.0, 0.0, 1.0]
    ]
  end

  # ==========================================================================
  # Tick/Radian Conversion (2048-centered, EEPROM handles calibration)
  # ==========================================================================

  # Motor center tick (Dynamixel convention)
  @motor_center 2048

  defp radians_to_ticks(radians) when is_number(radians) do
    round(@motor_center + radians / @radians_per_tick)
  end

  defp ticks_to_radians(ticks) when is_number(ticks) do
    (ticks - @motor_center) * @radians_per_tick
  end

  # ==========================================================================
  # Center Position Helpers (2048 = Dynamixel center)
  # ==========================================================================

  defp stewart_center_map do
    @stewart_motors
    |> Enum.map(fn motor_id -> {motor_id, @motor_center} end)
    |> Map.new()
  end

  defp clamp(value, min_val, max_val) do
    value |> max(min_val) |> min(max_val)
  end
end
