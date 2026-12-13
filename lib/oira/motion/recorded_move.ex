defmodule Oira.Motion.RecordedMove do
  @moduledoc """
  Plays pre-recorded trajectories from JSON datasets.

  Compatible with HuggingFace pollen-robotics datasets:
  - `pollen-robotics/reachy-mini-dances-library`
  - `pollen-robotics/reachy-mini-emotions-library`

  ## JSON Format

  The expected JSON format matches the Python reachy_mini recording format:

      {
        "description": "Happy Dance",
        "time": [0.0, 0.02, 0.04, ...],
        "set_target_data": [
          {
            "head": [[4x4 matrix as nested list]],
            "antennas": [left_rad, right_rad],
            "body_yaw": yaw_rad
          },
          ...
        ]
      }

  ## Usage

      # Load from file
      {:ok, move} = RecordedMove.load("/path/to/dance.json")

      # Or from parsed map
      move = RecordedMove.from_map(json_data)

      # Evaluate at time t
      pose = Move.evaluate(move, 0.5)

  ## Sound Files

  If a `.wav` file exists with the same name as the JSON file,
  it will be associated with the move for playback.

  """

  use Oira.Motion.Move

  alias Oira.Motion.FullBodyPose

  @type t :: %__MODULE__{
          timestamps: [float()],
          trajectory: [map()],
          description: String.t(),
          sound_file: Path.t() | nil,
          dt: float()
        }

  defstruct [
    :timestamps,
    :trajectory,
    :description,
    :sound_file,
    :dt
  ]

  @doc """
  Loads a recorded move from a JSON file.

  Automatically looks for an associated `.wav` sound file.

  ## Examples

      {:ok, move} = RecordedMove.load("/path/to/happy_dance.json")

  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) when is_binary(path) do
    with {:ok, content} <- File.read(path),
         {:ok, data} <- Jason.decode(content) do
      sound_path = Path.rootname(path) <> ".wav"
      sound_file = if File.exists?(sound_path), do: sound_path, else: nil

      {:ok, from_map(data, sound_file: sound_file)}
    end
  end

  @doc """
  Creates a RecordedMove from a parsed JSON map.

  ## Options

  - `:sound_file` - Path to associated sound file

  ## Examples

      data = %{"time" => [0.0, 0.1], "set_target_data" => [...]}
      move = RecordedMove.from_map(data, sound_file: "/path/to/sound.wav")

  """
  @spec from_map(map(), keyword()) :: t()
  def from_map(%{"time" => times, "set_target_data" => trajectory} = data, opts \\ []) do
    n = length(times)
    dt = if n > 1, do: (List.last(times) - List.first(times)) / (n - 1), else: 0.02

    %__MODULE__{
      timestamps: times,
      trajectory: trajectory,
      description: Map.get(data, "description", "unnamed"),
      sound_file: Keyword.get(opts, :sound_file),
      dt: dt
    }
  end

  @impl true
  def duration(%__MODULE__{timestamps: ts}) do
    case ts do
      [] -> 0.0
      _ -> List.last(ts) - List.first(ts)
    end
  end

  @impl true
  def sound_path(%__MODULE__{sound_file: path}), do: path

  @impl true
  def evaluate(%__MODULE__{} = move, t) do
    # Handle empty trajectory
    if move.trajectory == [] do
      FullBodyPose.neutral()
    else
      # Clamp t to valid range
      min_t = List.first(move.timestamps)
      max_t = List.last(move.timestamps)
      t = t |> max(min_t) |> min(max_t)

      # Binary search for frame index
      idx = find_frame_index(move.timestamps, t)

      # Get surrounding frames
      idx_prev = max(0, idx - 1)
      idx_next = min(idx, length(move.trajectory) - 1)

      # Calculate interpolation factor
      t_prev = Enum.at(move.timestamps, idx_prev)
      t_next = Enum.at(move.timestamps, idx_next)

      alpha =
        if t_next == t_prev do
          0.0
        else
          (t - t_prev) / (t_next - t_prev)
        end

      # Interpolate frames
      frame_prev = Enum.at(move.trajectory, idx_prev)
      frame_next = Enum.at(move.trajectory, idx_next)

      interpolate_frames(frame_prev, frame_next, alpha)
    end
  end

  # Find insertion point for t in timestamps
  defp find_frame_index(timestamps, t) do
    case Enum.find_index(timestamps, &(&1 > t)) do
      nil -> length(timestamps) - 1
      idx -> idx
    end
  end

  # Interpolate between two trajectory frames
  defp interpolate_frames(prev, next, alpha) do
    # Head pose interpolation
    {pos, rot} = interpolate_head_pose(prev["head"], next["head"], alpha)

    # Antenna interpolation (Pollen SDK format: [right_rad, left_rad])
    {ant_r, ant_l} = interpolate_antennas(prev["antennas"], next["antennas"], alpha)

    # Body yaw interpolation (float, single-element list, or nil)
    body_prev = extract_body_yaw(Map.get(prev, "body_yaw"))
    body_next = extract_body_yaw(Map.get(next, "body_yaw"))
    body_yaw = lerp(body_prev, body_next, alpha)

    %FullBodyPose{
      head_x: elem(pos, 0),
      head_y: elem(pos, 1),
      head_z: elem(pos, 2),
      head_roll: elem(rot, 0),
      head_pitch: elem(rot, 1),
      head_yaw: elem(rot, 2),
      antenna_left: ant_l,
      antenna_right: ant_r,
      body_yaw: body_yaw
    }
  end

  defp interpolate_antennas(prev, next, alpha) do
    case {prev, next} do
      {[l_prev, r_prev], [l_next, r_next]} ->
        {lerp(l_prev, l_next, alpha), lerp(r_prev, r_next, alpha)}

      _ ->
        {0.0, 0.0}
    end
  end

  defp interpolate_head_pose(mat_prev, mat_next, alpha) when is_list(mat_prev) and is_list(mat_next) do
    # Extract position from 4x4 matrix (translation column)
    pos_prev = extract_position(mat_prev)
    pos_next = extract_position(mat_next)

    pos =
      {lerp(elem(pos_prev, 0), elem(pos_next, 0), alpha),
       lerp(elem(pos_prev, 1), elem(pos_next, 1), alpha),
       lerp(elem(pos_prev, 2), elem(pos_next, 2), alpha)}

    # Extract rotation and interpolate
    rot_prev = matrix_to_euler(mat_prev)
    rot_next = matrix_to_euler(mat_next)

    rot =
      {lerp(elem(rot_prev, 0), elem(rot_next, 0), alpha),
       lerp(elem(rot_prev, 1), elem(rot_next, 1), alpha),
       lerp(elem(rot_prev, 2), elem(rot_next, 2), alpha)}

    {pos, rot}
  end

  defp interpolate_head_pose(_, _, _) do
    # Fallback for missing/invalid head data
    {{0.0, 0.0, 0.0}, {0.0, 0.0, 0.0}}
  end

  defp extract_body_yaw(v) when is_number(v), do: v * 1.0
  defp extract_body_yaw([v | _]) when is_number(v), do: v * 1.0
  defp extract_body_yaw(_), do: 0.0

  # Extract position from 4x4 homogeneous matrix (column 3 = translation [x, y, z])
  defp extract_position(matrix) do
    x = matrix |> Enum.at(0, []) |> Enum.at(3, 0.0)
    y = matrix |> Enum.at(1, []) |> Enum.at(3, 0.0)
    z = matrix |> Enum.at(2, []) |> Enum.at(3, 0.0)
    {x, y, z}
  end

  # Convert rotation matrix to Euler angles (ZYX convention)
  # This is a simplified extraction - for production use quaternion SLERP
  defp matrix_to_euler(matrix) do
    # Get rotation submatrix elements
    r00 = matrix |> Enum.at(0, []) |> Enum.at(0, 1.0)
    r01 = matrix |> Enum.at(0, []) |> Enum.at(1, 0.0)
    _r02 = matrix |> Enum.at(0, []) |> Enum.at(2, 0.0)
    r10 = matrix |> Enum.at(1, []) |> Enum.at(0, 0.0)
    r11 = matrix |> Enum.at(1, []) |> Enum.at(1, 1.0)
    _r12 = matrix |> Enum.at(1, []) |> Enum.at(2, 0.0)
    r20 = matrix |> Enum.at(2, []) |> Enum.at(0, 0.0)
    r21 = matrix |> Enum.at(2, []) |> Enum.at(1, 0.0)
    r22 = matrix |> Enum.at(2, []) |> Enum.at(2, 1.0)

    # ZYX Euler angles extraction
    # pitch (Y rotation)
    pitch = :math.asin(-clamp(r20, -1.0, 1.0))

    # Check for gimbal lock
    if abs(r20) < 0.9999 do
      # roll (X rotation)
      roll = :math.atan2(r21, r22)
      # yaw (Z rotation)
      yaw = :math.atan2(r10, r00)
      {roll, pitch, yaw}
    else
      # Gimbal lock case
      roll = 0.0
      yaw = :math.atan2(-r01, r11)
      {roll, pitch, yaw}
    end
  end

  defp lerp(a, b, t), do: a + (b - a) * t
  defp clamp(v, min, max), do: v |> max(min) |> min(max)
end

defimpl Inspect, for: Oira.Motion.RecordedMove do
  def inspect(move, _opts) do
    duration = Float.round(Oira.Motion.Move.duration(move), 2)
    frames = length(move.trajectory)
    sound = if move.sound_file, do: " +sound", else: ""

    "#RecordedMove<#{inspect(move.description)} #{duration}s #{frames}frames#{sound}>"
  end
end
