defmodule Oira.Media.Frame do
  @moduledoc """
  A single video frame - the atomic unit of video data.

  Immutable. Created once, never modified.

  ## José Valim Pattern

  Data structures first. This struct exists before any GenServer.
  Pure functions operate on frames. GenServers coordinate frame flow.

  ## Usage

      frame = Frame.new(
        width: 1280,
        height: 720,
        format: :h264,
        data: <<...>>,
        source: :hardware
      )

      # Frames are immutable - create new ones
      frame_with_metadata = Frame.add_metadata(frame, %{exposure: 1000})
  """

  @derive Jason.Encoder
  defstruct [
    :id,
    :timestamp_us,
    :pts,
    :width,
    :height,
    :format,
    :data,
    :source,
    :metadata
  ]

  @type format :: :h264 | :jpeg | :raw_yuv | :raw_rgb
  @type source :: :hardware | :simulation | :test

  @type t :: %__MODULE__{
          id: String.t(),
          timestamp_us: non_neg_integer(),
          pts: non_neg_integer() | nil,
          width: pos_integer(),
          height: pos_integer(),
          format: format(),
          data: binary(),
          source: source(),
          metadata: map() | nil
        }

  @doc """
  Create frame with auto-generated ID.

  ## Options

  - `:width` - Frame width in pixels (required)
  - `:height` - Frame height in pixels (required)
  - `:format` - Pixel format: :h264, :jpeg, :raw_yuv, :raw_rgb (required)
  - `:data` - Binary payload (required)
  - `:source` - Origin: :hardware, :simulation, :test (required)
  - `:pts` - Presentation timestamp in nanoseconds (optional)
  - `:metadata` - Additional metadata map (optional)
  """
  @spec new(keyword()) :: t()
  def new(attrs) when is_list(attrs) do
    %__MODULE__{
      id: generate_id(),
      timestamp_us: System.monotonic_time(:microsecond),
      pts: Keyword.get(attrs, :pts),
      width: Keyword.fetch!(attrs, :width),
      height: Keyword.fetch!(attrs, :height),
      format: Keyword.fetch!(attrs, :format),
      data: Keyword.fetch!(attrs, :data),
      source: Keyword.fetch!(attrs, :source),
      metadata: Keyword.get(attrs, :metadata)
    }
  end

  @doc """
  Create frame from Membrane buffer.

  Extracts timestamp from buffer metadata if available.
  """
  @spec from_buffer(Membrane.Buffer.t(), keyword()) :: t()
  def from_buffer(%Membrane.Buffer{} = buffer, attrs) do
    pts = buffer.pts || buffer.dts || 0

    new(
      Keyword.merge(attrs,
        data: buffer.payload,
        pts: pts
      )
    )
  end

  @doc """
  Add metadata to frame (returns new frame - immutable).
  """
  @spec add_metadata(t(), map()) :: t()
  def add_metadata(%__MODULE__{} = frame, new_metadata) when is_map(new_metadata) do
    existing = frame.metadata || %{}
    %{frame | metadata: Map.merge(existing, new_metadata)}
  end

  @doc """
  Calculate frame size in bytes.
  """
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{data: data}), do: Kernel.byte_size(data)

  @doc """
  Check if frame is a keyframe (I-frame for H.264).

  For H.264, checks NAL unit type in data.
  For other formats, checks metadata flag.
  """
  @spec keyframe?(t()) :: boolean()
  def keyframe?(%__MODULE__{format: :h264, data: data}) do
    # H.264 NAL unit type 5 = IDR (keyframe)
    # Check for NAL unit header with type 5 (IDR slice)
    case data do
      <<_skip::3, 5::5, _rest::binary>> -> true
      <<0, 0, 0, 1, _skip::3, 5::5, _rest::binary>> -> true
      <<0, 0, 1, _skip::3, 5::5, _rest::binary>> -> true
      _ -> false
    end
  end

  def keyframe?(%__MODULE__{metadata: %{keyframe: keyframe}}), do: keyframe
  def keyframe?(_), do: false

  @doc """
  Convert frame to JSONL-compatible map (for raw logging).
  """
  @spec to_log_entry(t()) :: map()
  def to_log_entry(%__MODULE__{} = frame) do
    %{
      id: frame.id,
      t: frame.timestamp_us,
      pts: frame.pts,
      w: frame.width,
      h: frame.height,
      fmt: frame.format,
      size: size(frame),
      src: frame.source,
      keyframe: keyframe?(frame)
    }
  end

  # Private

  defp generate_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end
