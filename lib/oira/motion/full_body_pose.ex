defmodule Oira.Motion.FullBodyPose do
  @moduledoc """
  Immutable full-body pose representation for Reachy Mini.

  All values are in SI units:
  - Positions: meters
  - Rotations: radians
  - Antennas: radians (relative to base)

  The struct is designed for functional composition - poses can be
  added (compose), interpolated, and scaled without mutation.

  ## Design Notes

  This follows Jose Valim's immutable data pattern from the reachygotchi
  Python implementation. The frozen/immutable nature enables:
  - Safe concurrent access from multiple processes
  - Pure functional composition (no side effects)
  - Easy caching and memoization

  ## Examples

      iex> neutral = FullBodyPose.neutral()
      %FullBodyPose{head_x: 0.0, head_y: 0.0, ...}

      iex> offset = %FullBodyPose{head_pitch: 0.1, antenna_left: 0.3}
      iex> composed = FullBodyPose.compose(neutral, offset)
      %FullBodyPose{head_pitch: 0.1, antenna_left: 0.3, ...}

      iex> from = FullBodyPose.neutral()
      iex> to = %FullBodyPose{head_yaw: 1.0}
      iex> mid = FullBodyPose.interpolate(from, to, 0.5)
      %FullBodyPose{head_yaw: 0.5, ...}

  """

  @type t :: %__MODULE__{
          head_x: float(),
          head_y: float(),
          head_z: float(),
          head_roll: float(),
          head_pitch: float(),
          head_yaw: float(),
          antenna_left: float(),
          antenna_right: float(),
          body_yaw: float()
        }

  defstruct head_x: 0.0,
            head_y: 0.0,
            head_z: 0.0,
            head_roll: 0.0,
            head_pitch: 0.0,
            head_yaw: 0.0,
            antenna_left: 0.0,
            antenna_right: 0.0,
            body_yaw: 0.0

  @doc """
  Returns the neutral pose (all zeros).

  ## Examples

      iex> FullBodyPose.neutral()
      %FullBodyPose{head_x: 0.0, head_y: 0.0, head_z: 0.0, ...}

  """
  @spec neutral() :: t()
  def neutral, do: %__MODULE__{}

  @doc """
  Composes two poses by adding all fields.

  This is the primary mechanism for layering movements:
  - Primary move (dance, emotion)
  - Speech wobble offset
  - Face tracking offset
  - Manual control offset

  The composition is additive - each offset is simply added to the base.

  ## Examples

      iex> base = %FullBodyPose{head_x: 0.1, head_pitch: 0.2}
      iex> offset = %FullBodyPose{head_x: 0.05, antenna_left: 0.3}
      iex> FullBodyPose.compose(base, offset)
      %FullBodyPose{head_x: 0.15, head_pitch: 0.2, antenna_left: 0.3, ...}

  """
  @spec compose(t(), t()) :: t()
  def compose(%__MODULE__{} = base, %__MODULE__{} = offset) do
    %__MODULE__{
      head_x: base.head_x + offset.head_x,
      head_y: base.head_y + offset.head_y,
      head_z: base.head_z + offset.head_z,
      head_roll: base.head_roll + offset.head_roll,
      head_pitch: base.head_pitch + offset.head_pitch,
      head_yaw: base.head_yaw + offset.head_yaw,
      antenna_left: base.antenna_left + offset.antenna_left,
      antenna_right: base.antenna_right + offset.antenna_right,
      body_yaw: base.body_yaw + offset.body_yaw
    }
  end

  @doc """
  Linear interpolation between two poses.

  The interpolation factor `t` should be in [0, 1]:
  - t = 0.0 returns `from`
  - t = 1.0 returns `to`
  - t = 0.5 returns midpoint

  Values outside [0, 1] are clamped.

  ## Note on Rotation Interpolation

  This uses linear interpolation for all fields including rotations.
  For large rotation differences, SLERP (spherical linear interpolation)
  would be more accurate, but linear is sufficient for small angles
  typical in Reachy Mini movements.

  ## Examples

      iex> from = %FullBodyPose{head_pitch: 0.0}
      iex> to = %FullBodyPose{head_pitch: 1.0}
      iex> FullBodyPose.interpolate(from, to, 0.5)
      %FullBodyPose{head_pitch: 0.5, ...}

  """
  @spec interpolate(t(), t(), float()) :: t()
  def interpolate(%__MODULE__{} = from, %__MODULE__{} = to, t) do
    t = clamp(t, 0.0, 1.0)
    inv_t = 1.0 - t

    %__MODULE__{
      head_x: from.head_x * inv_t + to.head_x * t,
      head_y: from.head_y * inv_t + to.head_y * t,
      head_z: from.head_z * inv_t + to.head_z * t,
      head_roll: from.head_roll * inv_t + to.head_roll * t,
      head_pitch: from.head_pitch * inv_t + to.head_pitch * t,
      head_yaw: from.head_yaw * inv_t + to.head_yaw * t,
      antenna_left: from.antenna_left * inv_t + to.antenna_left * t,
      antenna_right: from.antenna_right * inv_t + to.antenna_right * t,
      body_yaw: from.body_yaw * inv_t + to.body_yaw * t
    }
  end

  @doc """
  Scales all pose values by a factor.

  Useful for amplitude modulation of movements.

  ## Examples

      iex> pose = %FullBodyPose{head_pitch: 0.2, antenna_left: 0.5}
      iex> FullBodyPose.scale(pose, 0.5)
      %FullBodyPose{head_pitch: 0.1, antenna_left: 0.25, ...}

  """
  @spec scale(t(), float()) :: t()
  def scale(%__MODULE__{} = pose, factor) do
    %__MODULE__{
      head_x: pose.head_x * factor,
      head_y: pose.head_y * factor,
      head_z: pose.head_z * factor,
      head_roll: pose.head_roll * factor,
      head_pitch: pose.head_pitch * factor,
      head_yaw: pose.head_yaw * factor,
      antenna_left: pose.antenna_left * factor,
      antenna_right: pose.antenna_right * factor,
      body_yaw: pose.body_yaw * factor
    }
  end

  @doc """
  Returns a new pose with different antenna positions.

  Useful for freezing antennas during listening.

  ## Examples

      iex> pose = %FullBodyPose{head_pitch: 0.2, antenna_left: 0.5, antenna_right: -0.3}
      iex> FullBodyPose.with_antennas(pose, 0.0, 0.0)
      %FullBodyPose{head_pitch: 0.2, antenna_left: 0.0, antenna_right: 0.0, ...}

  """
  @spec with_antennas(t(), float(), float()) :: t()
  def with_antennas(%__MODULE__{} = pose, left, right) do
    %{pose | antenna_left: left, antenna_right: right}
  end

  @doc """
  Returns the head position as a tuple.

  ## Examples

      iex> pose = %FullBodyPose{head_x: 0.1, head_y: 0.2, head_z: 0.3}
      iex> FullBodyPose.head_position(pose)
      {0.1, 0.2, 0.3}

  """
  @spec head_position(t()) :: {float(), float(), float()}
  def head_position(%__MODULE__{} = pose) do
    {pose.head_x, pose.head_y, pose.head_z}
  end

  @doc """
  Returns the head rotation as a tuple (roll, pitch, yaw).

  ## Examples

      iex> pose = %FullBodyPose{head_roll: 0.1, head_pitch: 0.2, head_yaw: 0.3}
      iex> FullBodyPose.head_rotation(pose)
      {0.1, 0.2, 0.3}

  """
  @spec head_rotation(t()) :: {float(), float(), float()}
  def head_rotation(%__MODULE__{} = pose) do
    {pose.head_roll, pose.head_pitch, pose.head_yaw}
  end

  @doc """
  Returns the antenna positions as a tuple (left, right).

  ## Examples

      iex> pose = %FullBodyPose{antenna_left: 0.5, antenna_right: -0.3}
      iex> FullBodyPose.antennas(pose)
      {0.5, -0.3}

  """
  @spec antennas(t()) :: {float(), float()}
  def antennas(%__MODULE__{} = pose) do
    {pose.antenna_left, pose.antenna_right}
  end

  @doc """
  Converts to a Stewart platform pose map.

  Compatible with `Oira.Kinematics.Stewart` functions.

  ## Examples

      iex> pose = %FullBodyPose{head_x: 0.01, head_pitch: 0.2}
      iex> FullBodyPose.to_stewart_pose(pose)
      %{x: 0.01, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.2, yaw: 0.0}

  """
  @spec to_stewart_pose(t()) :: map()
  def to_stewart_pose(%__MODULE__{} = pose) do
    %{
      x: pose.head_x,
      y: pose.head_y,
      z: pose.head_z,
      roll: pose.head_roll,
      pitch: pose.head_pitch,
      yaw: pose.head_yaw
    }
  end

  @doc """
  Creates a FullBodyPose from a Stewart platform pose map.

  ## Examples

      iex> stewart = %{x: 0.01, pitch: 0.2}
      iex> FullBodyPose.from_stewart_pose(stewart)
      %FullBodyPose{head_x: 0.01, head_pitch: 0.2, ...}

  """
  @spec from_stewart_pose(map()) :: t()
  def from_stewart_pose(stewart) when is_map(stewart) do
    %__MODULE__{
      head_x: Map.get(stewart, :x, 0.0),
      head_y: Map.get(stewart, :y, 0.0),
      head_z: Map.get(stewart, :z, 0.0),
      head_roll: Map.get(stewart, :roll, 0.0),
      head_pitch: Map.get(stewart, :pitch, 0.0),
      head_yaw: Map.get(stewart, :yaw, 0.0)
    }
  end

  @doc """
  Converts to a map for serialization/logging.

  ## Examples

      iex> pose = %FullBodyPose{head_pitch: 0.2}
      iex> FullBodyPose.to_map(pose)
      %{head_x: 0.0, head_y: 0.0, ..., head_pitch: 0.2, ...}

  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = pose) do
    Map.from_struct(pose)
  end

  @doc """
  Creates a FullBodyPose from a map.

  ## Examples

      iex> map = %{head_pitch: 0.2, antenna_left: 0.5}
      iex> FullBodyPose.from_map(map)
      %FullBodyPose{head_pitch: 0.2, antenna_left: 0.5, ...}

  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    struct(__MODULE__, map)
  end

  @doc """
  Checks if all pose values are within a tolerance of zero (neutral).

  ## Examples

      iex> FullBodyPose.neutral?(%FullBodyPose{})
      true

      iex> FullBodyPose.neutral?(%FullBodyPose{head_pitch: 0.1})
      false

  """
  @spec neutral?(t(), float()) :: boolean()
  def neutral?(%__MODULE__{} = pose, tolerance \\ 1.0e-6) do
    abs(pose.head_x) < tolerance and
      abs(pose.head_y) < tolerance and
      abs(pose.head_z) < tolerance and
      abs(pose.head_roll) < tolerance and
      abs(pose.head_pitch) < tolerance and
      abs(pose.head_yaw) < tolerance and
      abs(pose.antenna_left) < tolerance and
      abs(pose.antenna_right) < tolerance and
      abs(pose.body_yaw) < tolerance
  end

  # Private helpers

  defp clamp(value, min, max) do
    value |> max(min) |> min(max)
  end
end

defimpl Inspect, for: Oira.Motion.FullBodyPose do
  import Inspect.Algebra

  def inspect(pose, _opts) do
    # Convert radians to degrees for readability
    rad_to_deg = fn rad -> Float.round(rad * 180 / :math.pi, 1) end

    fields =
      [
        head:
          "(#{Float.round(pose.head_x * 1000, 1)}mm, #{Float.round(pose.head_y * 1000, 1)}mm, #{Float.round(pose.head_z * 1000, 1)}mm)",
        rot:
          "(#{rad_to_deg.(pose.head_roll)}°, #{rad_to_deg.(pose.head_pitch)}°, #{rad_to_deg.(pose.head_yaw)}°)",
        ant: "(#{rad_to_deg.(pose.antenna_left)}°, #{rad_to_deg.(pose.antenna_right)}°)",
        body: "#{rad_to_deg.(pose.body_yaw)}°"
      ]
      |> Enum.map(fn {k, v} -> concat([to_string(k), "=", v]) end)
      |> Enum.intersperse(", ")

    concat(["#FullBodyPose<", concat(fields), ">"])
  end
end
