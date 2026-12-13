defmodule Oira.Media.Recording do
  @moduledoc """
  A video recording session - metadata about captured video.

  The actual frames are stored in files (MP4, raw H264, JSONL).
  This struct tracks the recording session.

  ## José Valim Pattern

  Data structure. Immutable state transitions via pure functions.
  Recording is DATA - the RecordingManager GenServer uses this.

  ## Usage

      # Create new recording
      recording = Recording.new("behavior_test", "/path/to/dir")

      # Start recording (update state)
      recording = Recording.start(recording)

      # Stop recording
      recording = Recording.stop(recording, frame_count: 450, duration_ms: 15000)

      # Check status
      Recording.recording?(recording)  # => false
  """

  @derive Jason.Encoder
  defstruct [
    :id,
    :name,
    :started_at,
    :stopped_at,
    :duration_ms,
    :frame_count,
    :width,
    :height,
    :fps,
    :codec,
    :output_path,
    :raw_path,
    :metadata_path,
    :perceptions_path,
    :status
  ]

  @type status :: :pending | :recording | :stopped | :error

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          started_at: DateTime.t() | nil,
          stopped_at: DateTime.t() | nil,
          duration_ms: non_neg_integer() | nil,
          frame_count: non_neg_integer() | nil,
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          fps: pos_integer() | nil,
          codec: atom() | nil,
          output_path: Path.t(),
          raw_path: Path.t() | nil,
          metadata_path: Path.t() | nil,
          perceptions_path: Path.t() | nil,
          status: status()
        }

  @doc """
  Create a new recording struct.

  Creates directory structure:
  ```
  recordings_dir/
  └── {timestamp}_{name}/
      ├── output.mp4       # Final MP4
      ├── raw.h264         # Raw H264 bitstream
      ├── meta.jsonl       # Frame metadata
      └── perceptions.jsonl # CV results
  ```
  """
  @spec new(String.t(), Path.t(), keyword()) :: t()
  def new(name, recordings_dir, opts \\ []) do
    timestamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%d_%H%M%S")
    id = "#{timestamp}_#{name}"
    recording_dir = Path.join(recordings_dir, id)

    %__MODULE__{
      id: id,
      name: name,
      output_path: Path.join(recording_dir, "output.mp4"),
      raw_path: Path.join(recording_dir, "raw.h264"),
      metadata_path: Path.join(recording_dir, "meta.jsonl"),
      perceptions_path: Path.join(recording_dir, "perceptions.jsonl"),
      width: Keyword.get(opts, :width),
      height: Keyword.get(opts, :height),
      fps: Keyword.get(opts, :fps),
      codec: Keyword.get(opts, :codec, :h264),
      status: :pending
    }
  end

  @doc """
  Transition recording to :recording state.
  """
  @spec start(t()) :: t()
  def start(%__MODULE__{status: :pending} = recording) do
    %{recording | started_at: DateTime.utc_now(), status: :recording}
  end

  def start(%__MODULE__{status: status}) do
    raise ArgumentError, "Cannot start recording in status: #{status}"
  end

  @doc """
  Transition recording to :stopped state.

  ## Options

  - `:frame_count` - Number of frames recorded
  - `:duration_ms` - Duration in milliseconds
  """
  @spec stop(t(), keyword()) :: t()
  def stop(recording, opts \\ [])

  def stop(%__MODULE__{status: :recording} = recording, opts) do
    stopped_at = DateTime.utc_now()

    # Calculate duration if not provided
    duration_ms =
      Keyword.get_lazy(opts, :duration_ms, fn ->
        DateTime.diff(stopped_at, recording.started_at, :millisecond)
      end)

    %{
      recording
      | stopped_at: stopped_at,
        duration_ms: duration_ms,
        frame_count: Keyword.get(opts, :frame_count),
        status: :stopped
    }
  end

  def stop(%__MODULE__{status: status}, _opts) do
    raise ArgumentError, "Cannot stop recording in status: #{status}"
  end

  @doc """
  Mark recording as error.
  """
  @spec error(t(), String.t()) :: t()
  def error(%__MODULE__{} = recording, reason) do
    %{
      recording
      | status: :error,
        stopped_at: DateTime.utc_now()
    }
    |> Map.put(:error_reason, reason)
  end

  @doc """
  Check if recording is active.
  """
  @spec recording?(t()) :: boolean()
  def recording?(%__MODULE__{status: :recording}), do: true
  def recording?(_), do: false

  @doc """
  Check if recording completed successfully.
  """
  @spec completed?(t()) :: boolean()
  def completed?(%__MODULE__{status: :stopped}), do: true
  def completed?(_), do: false

  @doc """
  Get the recording directory.
  """
  @spec directory(t()) :: Path.t()
  def directory(%__MODULE__{output_path: path}) do
    Path.dirname(path)
  end

  @doc """
  Ensure recording directory exists.
  """
  @spec ensure_directory!(t()) :: :ok
  def ensure_directory!(%__MODULE__{} = recording) do
    File.mkdir_p!(directory(recording))
    :ok
  end

  @doc """
  Convert to summary map (for API responses).
  """
  @spec to_summary(t()) :: map()
  def to_summary(%__MODULE__{} = recording) do
    %{
      id: recording.id,
      name: recording.name,
      status: recording.status,
      duration_ms: recording.duration_ms,
      frame_count: recording.frame_count,
      started_at: recording.started_at && DateTime.to_iso8601(recording.started_at),
      stopped_at: recording.stopped_at && DateTime.to_iso8601(recording.stopped_at),
      output_path: recording.output_path
    }
  end
end
