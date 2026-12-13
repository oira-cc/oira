defmodule Oira.Limits do
  @moduledoc """
  Hardware limits derived from MJCF calibration.

  These limits define the safe operating envelope for the robot.
  They are used by the Digital Twin and Safety Oracle to predict
  and prevent dangerous commands.

  ## Joint Indices

  The robot has 9 actuated joints:
  - 0: Body yaw (rotating base)
  - 1-6: Stewart platform legs
  - 7: Right antenna
  - 8: Left antenna

  ## Sources

  Values extracted from:
  - `descriptions/oira/mjcf/oira.xml`
  - `descriptions/oira/mjcf/joints_properties.xml`
  - Analytical kinematics constraints
  """

  # =============================================================================
  # Joint Limits (radians)
  # =============================================================================

  @doc """
  Joint position limits: {min, max} in radians.

  Returns a map of joint_index => {min_rad, max_rad}
  """
  def joint_limits do
    %{
      # Body yaw: ±160° (2.792 rad)
      0 => {-2.792, 2.792},

      # Stewart platform joints (asymmetric due to mechanical design)
      # Values from reachy_mini MJCF: each joint has specific limits
      1 => {-0.837, 1.396},   # ~-48° to +80°  (stewart_1)
      2 => {-1.396, 1.221},   # ~-80° to +70°  (stewart_2)
      3 => {-0.837, 1.396},   # ~-48° to +80°  (stewart_3)
      4 => {-1.396, 0.837},   # ~-80° to +48°  (stewart_4) - inverted from 1
      5 => {-1.221, 1.396},   # ~-70° to +80°  (stewart_5) - unique limits
      6 => {-1.396, 0.837},   # ~-80° to +48°  (stewart_6) - inverted from 3

      # Antennas (right, left): full rotation
      7 => {-:math.pi, :math.pi},
      8 => {-:math.pi, :math.pi}
    }
  end

  @doc """
  Get limits for a specific joint.
  """
  def joint_limit(joint_idx), do: Map.get(joint_limits(), joint_idx)

  @doc """
  Check if a joint position is within limits.
  """
  def within_joint_limits?(joint_idx, position) do
    case joint_limit(joint_idx) do
      {min, max} -> position >= min and position <= max
      nil -> false
    end
  end

  @doc """
  Clamp a joint position to its limits.
  """
  def clamp_joint(joint_idx, position) do
    case joint_limit(joint_idx) do
      {min, max} -> max(min, min(max, position))
      nil -> position
    end
  end

  # =============================================================================
  # Velocity Limits
  # =============================================================================

  @doc """
  Maximum joint velocity in rad/s.

  Conservative limit to prevent motor damage and maintain control.
  """
  def max_velocity, do: 4.0

  @doc """
  Motor-specific velocity limits.

  Different motors have different capabilities:
  - XC330: High speed, lower torque
  - STS3215: Medium speed, higher torque
  """
  def velocity_limits do
    %{
      # XC330 motors (Stewart platform) - faster
      xc330: 6.0,

      # STS3215 motors (body yaw) - moderate
      sts3215: 4.0,

      # Default conservative limit
      default: 4.0
    }
  end

  # =============================================================================
  # Acceleration Limits
  # =============================================================================

  @doc """
  Maximum joint acceleration in rad/s².

  Limits jerk for smooth motion and motor protection.
  """
  def max_acceleration, do: 10.0

  @doc """
  Maximum jerk in rad/s³.

  Limits rate of acceleration change for smooth motion.
  """
  def max_jerk, do: 50.0

  # =============================================================================
  # Head Orientation Constraints
  # =============================================================================

  @doc """
  Maximum head pitch/roll angle in radians (~35°).

  The head orientation is constrained by a cone from vertical.
  This prevents the Stewart platform from reaching mechanical limits.
  """
  def max_head_tilt, do: :math.pi * 35.0 / 180.0

  @doc """
  Maximum relative yaw between head and body (~65°).

  Even though body can rotate ±160° and head has its own yaw,
  the relative angle should stay within this limit to prevent
  Stewart platform singularities. Value matches reachy_mini's
  `max_relative_yaw` constraint.
  """
  def max_relative_head_yaw, do: :math.pi * 65.0 / 180.0

  @doc """
  Maximum absolute body yaw in radians (~160°).
  """
  def max_body_yaw, do: :math.pi * 160.0 / 180.0

  # =============================================================================
  # Thermal Limits
  # =============================================================================

  @doc """
  Warning temperature in Celsius.

  At this temperature, reduce motor duty cycle.
  """
  def warning_temperature, do: 55

  @doc """
  Critical temperature in Celsius.

  At this temperature, disable motor to prevent damage.
  """
  def critical_temperature, do: 70

  @doc """
  Maximum continuous current per motor in Amps.
  """
  def max_continuous_current, do: 0.8

  @doc """
  Peak current limit (short duration) in Amps.
  """
  def max_peak_current, do: 1.5

  # =============================================================================
  # Motor Force Limits (from MJCF)
  # =============================================================================

  @doc """
  Motor force ranges from MJCF calibration.

  These are the actuator force limits in Newtons.
  """
  def motor_force_limits do
    %{
      # XC330-M288-T (Stewart platform)
      xc330m288t: {-0.8, 0.8},

      # STS3215 with 1/345 gear ratio (body yaw)
      sts3215_345: {-3.23, 3.23},

      # STS3215 with 1/147 gear ratio
      sts3215_147: {-1.35, 1.35},

      # Perfect/generic actuator
      perfect: {-20.0, 20.0}
    }
  end

  # =============================================================================
  # Workspace Limits (Stewart Platform)
  # =============================================================================

  @doc """
  Stewart platform workspace limits.

  These define the reachable poses for the head.
  """
  def stewart_workspace do
    %{
      # Translation limits in meters
      max_x: 0.02,
      max_y: 0.02,
      max_z: 0.02,

      # Rotation limits in radians
      max_roll: :math.pi * 40.0 / 180.0,   # ±40°
      max_pitch: :math.pi * 40.0 / 180.0,  # ±40°
      max_yaw: :math.pi                     # ±180°
    }
  end

  # =============================================================================
  # Safety Margins
  # =============================================================================

  @doc """
  Safety margin factor for limits.

  Commands are validated against (limit * margin) to provide buffer.
  """
  def safety_margin, do: 0.95

  @doc """
  Apply safety margin to a limit.
  """
  def with_margin({min, max}) do
    margin = safety_margin()
    center = (min + max) / 2
    half_range = (max - min) / 2 * margin
    {center - half_range, center + half_range}
  end

  # =============================================================================
  # Validation Functions
  # =============================================================================

  @doc """
  Validate all joints are within limits.

  Returns `:ok` or `{:error, {:limit_violation, violations}}`.
  """
  def validate_joints(joint_positions) when is_list(joint_positions) do
    violations =
      joint_positions
      |> Enum.with_index()
      |> Enum.reject(fn {pos, idx} -> within_joint_limits?(idx, pos) end)
      |> Enum.map(fn {pos, idx} ->
        {min, max} = joint_limit(idx)
        %{joint: idx, position: pos, min: min, max: max}
      end)

    case violations do
      [] -> :ok
      _ -> {:error, {:limit_violation, violations}}
    end
  end

  @doc """
  Clamp all joints to their limits.
  """
  def clamp_joints(joint_positions) when is_list(joint_positions) do
    joint_positions
    |> Enum.with_index()
    |> Enum.map(fn {pos, idx} -> clamp_joint(idx, pos) end)
  end

  @doc """
  Validate velocity is within limits.
  """
  def validate_velocity(velocity) when is_number(velocity) do
    if abs(velocity) <= max_velocity() do
      :ok
    else
      {:error, {:velocity_violation, velocity, max_velocity()}}
    end
  end

  @doc """
  Validate acceleration is within limits.
  """
  def validate_acceleration(acceleration) when is_number(acceleration) do
    if abs(acceleration) <= max_acceleration() do
      :ok
    else
      {:error, {:acceleration_violation, acceleration, max_acceleration()}}
    end
  end

  @doc """
  Validate temperature is safe.
  """
  def validate_temperature(temp) when is_number(temp) do
    cond do
      temp >= critical_temperature() -> {:error, {:critical_temperature, temp}}
      temp >= warning_temperature() -> {:warning, {:high_temperature, temp}}
      true -> :ok
    end
  end
end
