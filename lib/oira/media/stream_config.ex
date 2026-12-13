defmodule Oira.Media.StreamConfig do
  @moduledoc """
  Video stream configuration - immutable per session.

  Change config = restart pipeline (Pi4 hardware limitation).

  ## José Valim Pattern

  Data structure with presets. Pure functions. No state.

  ## Usage

      # Use preset
      config = StreamConfig.preset(:medium)

      # Custom config
      config = %StreamConfig{width: 1920, height: 1080, fps: 60}

      # Get libcamera options
      opts = StreamConfig.to_libcamera_opts(config)
  """

  @derive Jason.Encoder
  defstruct width: 1280,
            height: 720,
            fps: 30,
            bitrate: 2_000_000,
            codec: :h264,
            profile: :baseline,
            level: "4.1",
            hardware_encode: true

  @type codec :: :h264 | :mjpeg | :raw
  @type profile :: :baseline | :main | :high

  @type t :: %__MODULE__{
          width: pos_integer(),
          height: pos_integer(),
          fps: pos_integer(),
          bitrate: pos_integer(),
          codec: codec(),
          profile: profile(),
          level: String.t(),
          hardware_encode: boolean()
        }

  @doc """
  Get a preset configuration.

  ## Available Presets

  - `:low` - 640x360@15fps, 500kbps (for CV/bandwidth-constrained)
  - `:medium` - 1280x720@30fps, 2Mbps (default streaming)
  - `:high` - 1920x1080@30fps, 5Mbps (high quality)
  - `:cv` - 640x360@10fps, 500kbps (optimized for CV)
  - `:record` - 1920x1080@30fps, 8Mbps (recording quality)

  Returns `:medium` if preset not found.
  """
  @spec preset(atom()) :: t()
  def preset(:low) do
    %__MODULE__{
      width: 640,
      height: 360,
      fps: 15,
      bitrate: 500_000
    }
  end

  def preset(:medium) do
    %__MODULE__{
      width: 1280,
      height: 720,
      fps: 30,
      bitrate: 2_000_000
    }
  end

  def preset(:high) do
    %__MODULE__{
      width: 1920,
      height: 1080,
      fps: 30,
      bitrate: 5_000_000
    }
  end

  def preset(:cv) do
    %__MODULE__{
      width: 640,
      height: 360,
      fps: 10,
      bitrate: 500_000
    }
  end

  def preset(:record) do
    %__MODULE__{
      width: 1920,
      height: 1080,
      fps: 30,
      bitrate: 8_000_000,
      profile: :main
    }
  end

  def preset(_), do: preset(:medium)

  @doc """
  List available preset names.
  """
  @spec presets() :: [atom()]
  def presets, do: [:low, :medium, :high, :cv, :record]

  @doc """
  Convert config to libcamera-vid command options.
  """
  @spec to_libcamera_opts(t()) :: [String.t()]
  def to_libcamera_opts(%__MODULE__{} = config) do
    [
      "--width",
      to_string(config.width),
      "--height",
      to_string(config.height),
      "--framerate",
      to_string(config.fps),
      "--bitrate",
      to_string(config.bitrate),
      "--profile",
      profile_string(config.profile),
      "--level",
      config.level,
      "--codec",
      codec_string(config.codec),
      "--inline",
      "--timeout",
      "0"
    ]
  end

  @doc """
  Convert config to Membrane.Rpicam.Source options.
  """
  @spec to_rpicam_opts(t()) :: keyword()
  def to_rpicam_opts(%__MODULE__{} = config) do
    [
      width: config.width,
      height: config.height,
      framerate: config.fps,
      bitrate: config.bitrate
    ]
  end

  @doc """
  Calculate expected frame interval in microseconds.
  """
  @spec frame_interval_us(t()) :: non_neg_integer()
  def frame_interval_us(%__MODULE__{fps: fps}) do
    div(1_000_000, fps)
  end

  @doc """
  Calculate expected bytes per second.
  """
  @spec bytes_per_second(t()) :: non_neg_integer()
  def bytes_per_second(%__MODULE__{bitrate: bitrate}) do
    div(bitrate, 8)
  end

  # Private

  defp profile_string(:baseline), do: "baseline"
  defp profile_string(:main), do: "main"
  defp profile_string(:high), do: "high"

  defp codec_string(:h264), do: "h264"
  defp codec_string(:mjpeg), do: "mjpeg"
  defp codec_string(:raw), do: "yuv420"
end
