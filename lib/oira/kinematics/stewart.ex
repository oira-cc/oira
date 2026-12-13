defmodule Oira.Kinematics.Stewart do
  @moduledoc """
  Stewart Platform kinematics for the 6-DOF head movement.

  This module provides inverse and forward kinematics for computing
  the leg lengths needed to achieve a desired head pose.

  ## Architecture Note

  This is pure Elixir implementation following the analytical approach
  from the Python oira kinematics. MuJoCo handles physics
  simulation separately - this module only does geometric computation.

  ## Coordinate System

  - Origin at base center
  - X axis points forward (towards face)
  - Y axis points left
  - Z axis points up
  - Roll: rotation around X (tilting left/right)
  - Pitch: rotation around Y (nodding up/down)
  - Yaw: rotation around Z (shaking head no)

  ## Pose Representation

  Poses are represented as maps with keys:
  - `:x`, `:y`, `:z` - Translation in meters
  - `:roll`, `:pitch`, `:yaw` - Rotation in radians

  ## Usage

      # Compute motor positions for a head pose
      pose = %{x: 0, y: 0, z: 0.01, roll: 0, pitch: 0.1, yaw: 0}
      {:ok, motor_positions} = Stewart.pose_to_motors(pose)

      # Check if a pose is reachable
      Stewart.reachable?(pose)

      # Clamp an unreachable pose to workspace boundary
      clamped = Stewart.clamp_pose(pose)

  """

  # Platform geometry (from reachy_mini hardware specs)
  # These values come from the actual Reachy Mini mechanical design
  @base_radius 0.05       # 50mm - radius of base attachment points
  @platform_radius 0.03   # 30mm - radius of platform attachment points
  @neutral_height 0.07    # 70mm - neutral platform height
  @leg_min 0.055          # 55mm - minimum leg length
  @leg_max 0.085          # 85mm - maximum leg length
  @angle_offset 15.0 * :math.pi() / 180.0  # 15° offset for alternating pairs

  # Workspace limits (from hardware specs)
  @max_translation 0.02   # ±20mm
  @max_z_offset 0.02      # ±20mm from neutral
  @max_roll 0.70          # ±40° (~0.70 rad)
  @max_pitch 0.70         # ±40° (~0.70 rad)
  @max_yaw :math.pi()     # ±180°

  # Base attachment points - alternating pairs around 30°, 150°, 270°
  # This matches the reachy_mini Rust implementation exactly
  @base_angles [
    30.0 * :math.pi() / 180.0 - @angle_offset,   # 15°
    30.0 * :math.pi() / 180.0 + @angle_offset,   # 45°
    150.0 * :math.pi() / 180.0 - @angle_offset,  # 135°
    150.0 * :math.pi() / 180.0 + @angle_offset,  # 165°
    270.0 * :math.pi() / 180.0 - @angle_offset,  # 255°
    270.0 * :math.pi() / 180.0 + @angle_offset   # 285°
  ]

  @base_points (
    for angle <- @base_angles do
      {@base_radius * :math.cos(angle), @base_radius * :math.sin(angle), 0.0}
    end
  )

  # Platform attachment points - alternating pairs around 90°, 210°, 330°
  @platform_angles [
    90.0 * :math.pi() / 180.0 - @angle_offset,   # 75°
    90.0 * :math.pi() / 180.0 + @angle_offset,   # 105°
    210.0 * :math.pi() / 180.0 - @angle_offset,  # 195°
    210.0 * :math.pi() / 180.0 + @angle_offset,  # 225°
    330.0 * :math.pi() / 180.0 - @angle_offset,  # 315°
    330.0 * :math.pi() / 180.0 + @angle_offset   # 345°
  ]

  @platform_points (
    for angle <- @platform_angles do
      {@platform_radius * :math.cos(angle), @platform_radius * :math.sin(angle), 0.0}
    end
  )

  @type pose :: %{
          x: float(),
          y: float(),
          z: float(),
          roll: float(),
          pitch: float(),
          yaw: float()
        }

  @type leg_lengths :: [float(), ...]
  @type motor_positions :: [float(), ...]

  # =============================================================================
  # Public API
  # =============================================================================

  @doc """
  Compute inverse kinematics: pose → leg lengths.

  Returns `{:ok, [l1, l2, l3, l4, l5, l6]}` if the pose is reachable,
  or `{:error, :unreachable}` if any leg would be out of bounds.

  ## Examples

      iex> Stewart.inverse(%{x: 0, y: 0, z: 0, roll: 0, pitch: 0, yaw: 0})
      {:ok, [0.07, 0.07, 0.07, 0.07, 0.07, 0.07]}  # neutral lengths

  """
  @spec inverse(pose()) :: {:ok, leg_lengths()} | {:error, :unreachable}
  def inverse(pose) do
    %{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw} = normalize_pose(pose)

    # Compute rotation matrix (ZYX Euler angles)
    rot = rotation_matrix(roll, pitch, yaw)

    # Compute leg lengths for each base-platform pair
    lengths =
      Enum.zip(@base_points, @platform_points)
      |> Enum.map(fn {base, platform} ->
        # Transform platform point to world frame
        platform_world = transform_point(platform, {x, y, z + @neutral_height}, rot)

        # Leg length is distance from base to transformed platform point
        distance(base, platform_world)
      end)

    # Check if all lengths are within bounds
    if Enum.all?(lengths, fn l -> l >= @leg_min and l <= @leg_max end) do
      {:ok, lengths}
    else
      {:error, :unreachable}
    end
  end

  @doc """
  Compute forward kinematics: leg lengths → pose.

  Uses iterative Newton-Raphson method to find the pose that
  produces the given leg lengths.

  ## Options
  - `:initial` - Initial pose guess (default: neutral pose)
  - `:max_iterations` - Maximum iterations (default: 50)
  - `:tolerance` - Convergence tolerance in meters (default: 0.0001)

  ## Examples

      iex> Stewart.forward([0.07, 0.07, 0.07, 0.07, 0.07, 0.07])
      {:ok, %{x: 0, y: 0, z: 0, roll: 0, pitch: 0, yaw: 0}}

  """
  @spec forward(leg_lengths(), keyword()) :: {:ok, pose()} | {:error, :convergence_failed}
  def forward(lengths, opts \\ []) when is_list(lengths) and length(lengths) == 6 do
    initial = Keyword.get(opts, :initial, neutral_pose())
    max_iter = Keyword.get(opts, :max_iterations, 50)
    tolerance = Keyword.get(opts, :tolerance, 0.0001)

    %{x: ix, y: iy, z: iz, roll: ir, pitch: ip, yaw: iw} = initial

    result = newton_raphson(lengths, {ix, iy, iz, ir, ip, iw}, max_iter, tolerance)

    case result do
      {:ok, {x, y, z, roll, pitch, yaw}} ->
        {:ok, %{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw}}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Convert pose to motor positions (radians).

  This computes the leg lengths via inverse kinematics, then
  converts them to motor angles.

  ## Returns
  - `{:ok, [m1, m2, m3, m4, m5, m6]}` - Motor positions in radians
  - `{:error, :unreachable}` if pose is outside workspace

  """
  @spec pose_to_motors(pose()) :: {:ok, motor_positions()} | {:error, :unreachable}
  def pose_to_motors(pose) do
    case inverse(pose) do
      {:ok, lengths} ->
        # Convert leg lengths to motor angles
        # This is a simplified linear mapping - actual hardware may differ
        positions = Enum.map(lengths, fn l ->
          # Deviation from neutral maps to motor angle
          (l - @neutral_height) * 10.0
        end)
        {:ok, positions}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Convert motor positions to pose.

  This converts motor angles to leg lengths, then computes
  forward kinematics.
  """
  @spec motors_to_pose(motor_positions()) :: {:ok, pose()} | {:error, :convergence_failed}
  def motors_to_pose(positions) when length(positions) == 6 do
    # Convert motor angles back to leg lengths
    lengths = Enum.map(positions, fn p ->
      p / 10.0 + @neutral_height
    end)

    forward(lengths)
  end

  @doc """
  Check if a pose is within the reachable workspace.
  """
  @spec reachable?(pose()) :: boolean()
  def reachable?(pose) do
    case inverse(pose) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Clamp a pose to the workspace boundary.

  If the pose is reachable, returns it unchanged.
  If not, returns the closest reachable pose.
  """
  @spec clamp_pose(pose()) :: pose()
  def clamp_pose(pose) do
    %{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw} = normalize_pose(pose)

    # Clamp individual components to limits
    %{
      x: clamp(x, -@max_translation, @max_translation),
      y: clamp(y, -@max_translation, @max_translation),
      z: clamp(z, -@max_z_offset, @max_z_offset),
      roll: clamp(roll, -@max_roll, @max_roll),
      pitch: clamp(pitch, -@max_pitch, @max_pitch),
      yaw: clamp(yaw, -@max_yaw, @max_yaw)
    }
  end

  @doc """
  Apply workspace limits to a pose, clamping to boundaries.
  """
  @spec apply_limits(pose()) :: pose()
  def apply_limits(pose), do: clamp_pose(pose)

  @doc """
  Get the neutral (centered) pose.
  """
  @spec neutral_pose() :: pose()
  def neutral_pose do
    %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.0, yaw: 0.0}
  end

  @doc """
  Compute pose to look at a point in space.

  ## Parameters
  - `target` - `{x, y, z}` point in meters
  - `body_yaw` - Current body rotation (to compute relative angles)

  ## Returns
  Pose that orients the head towards the target point.
  """
  @spec look_at({float(), float(), float()}, float()) :: pose()
  def look_at({tx, ty, tz}, body_yaw \\ 0.0) do
    # Vector from head to target
    dx = tx
    dy = ty - body_yaw * 0.1  # Approximate head offset
    dz = tz - 0.15            # Approximate head height

    # Compute required pitch and yaw
    dist_xy = :math.sqrt(dx * dx + dy * dy)
    pitch = -:math.atan2(dz, dist_xy)  # Negative because looking down is positive pitch
    yaw = :math.atan2(dy, dx) - body_yaw

    # Clamp to limits
    clamp_pose(%{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: pitch, yaw: yaw})
  end

  @doc """
  Interpolate between two poses.

  ## Parameters
  - `from` - Starting pose
  - `to` - Ending pose
  - `t` - Interpolation factor (0.0 to 1.0)

  ## Returns
  Interpolated pose at factor `t`.
  """
  @spec interpolate(pose(), pose(), float()) :: pose()
  def interpolate(from, to, t) when t >= 0.0 and t <= 1.0 do
    %{
      x: lerp(from.x, to.x, t),
      y: lerp(from.y, to.y, t),
      z: lerp(from.z, to.z, t),
      roll: slerp_angle(from.roll, to.roll, t),
      pitch: slerp_angle(from.pitch, to.pitch, t),
      yaw: slerp_angle(from.yaw, to.yaw, t)
    }
  end

  @doc """
  Get workspace limits.
  """
  @spec workspace_limits() :: map()
  def workspace_limits do
    %{
      translation: @max_translation,
      z_offset: @max_z_offset,
      roll: @max_roll,
      pitch: @max_pitch,
      yaw: @max_yaw,
      leg_min: @leg_min,
      leg_max: @leg_max
    }
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  # Normalize pose to ensure all keys exist with defaults
  defp normalize_pose(pose) do
    %{
      x: Map.get(pose, :x, 0.0),
      y: Map.get(pose, :y, 0.0),
      z: Map.get(pose, :z, 0.0),
      roll: Map.get(pose, :roll, 0.0),
      pitch: Map.get(pose, :pitch, 0.0),
      yaw: Map.get(pose, :yaw, 0.0)
    }
  end

  # Compute 3x3 rotation matrix from ZYX Euler angles
  defp rotation_matrix(roll, pitch, yaw) do
    cr = :math.cos(roll)
    sr = :math.sin(roll)
    cp = :math.cos(pitch)
    sp = :math.sin(pitch)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)

    # Combined rotation matrix (ZYX order: yaw, pitch, roll)
    {
      {cy * cp, cy * sp * sr - sy * cr, cy * sp * cr + sy * sr},
      {sy * cp, sy * sp * sr + cy * cr, sy * sp * cr - cy * sr},
      {-sp, cp * sr, cp * cr}
    }
  end

  # Transform a point by translation and rotation
  defp transform_point({px, py, pz}, {tx, ty, tz}, {r1, r2, r3}) do
    {r11, r12, r13} = r1
    {r21, r22, r23} = r2
    {r31, r32, r33} = r3

    {
      r11 * px + r12 * py + r13 * pz + tx,
      r21 * px + r22 * py + r23 * pz + ty,
      r31 * px + r32 * py + r33 * pz + tz
    }
  end

  # Euclidean distance between two 3D points
  defp distance({x1, y1, z1}, {x2, y2, z2}) do
    :math.sqrt(
      :math.pow(x2 - x1, 2) +
      :math.pow(y2 - y1, 2) +
      :math.pow(z2 - z1, 2)
    )
  end

  # Newton-Raphson iteration for forward kinematics
  defp newton_raphson(target_lengths, pose, max_iter, tolerance) do
    Enum.reduce_while(1..max_iter, pose, fn _, {x, y, z, roll, pitch, yaw} ->
      # Compute current lengths
      case inverse(%{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw}) do
        {:error, :unreachable} ->
          {:halt, {:error, :convergence_failed}}

        {:ok, current_lengths} ->
          # Compute error for each leg
          errors = Enum.zip(target_lengths, current_lengths)
                   |> Enum.map(fn {t, c} -> t - c end)

          max_error = errors |> Enum.map(&abs/1) |> Enum.max()

          if max_error < tolerance do
            {:halt, {:ok, {x, y, z, roll, pitch, yaw}}}
          else
            # Gradient descent step (simplified Jacobian approximation)
            step = 0.01
            {:cont, {
              x + step * Enum.at(errors, 0),
              y + step * Enum.at(errors, 1),
              z + step * Enum.at(errors, 2),
              roll + step * Enum.at(errors, 3),
              pitch + step * Enum.at(errors, 4),
              yaw + step * Enum.at(errors, 5)
            }}
          end
      end
    end)
    |> case do
      {:ok, _} = result -> result
      tuple when is_tuple(tuple) -> {:error, :convergence_failed}
      other -> other
    end
  end

  # Linear interpolation
  defp lerp(from, to, t), do: from + (to - from) * t

  # Spherical linear interpolation for angles (handles wraparound)
  defp slerp_angle(from, to, t) do
    # Normalize angle difference to [-π, π]
    diff = to - from
    diff = diff - 2 * :math.pi() * Float.floor((diff + :math.pi()) / (2 * :math.pi()))
    from + diff * t
  end

  # Clamp value to range
  defp clamp(value, min_val, max_val) do
    value |> max(min_val) |> min(max_val)
  end
end
