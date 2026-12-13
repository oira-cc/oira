defmodule Oira.Media do
  @moduledoc """
  Media streaming for Oira robots.

  This module provides high-performance, fault-tolerant media streaming
  using a hybrid architecture:

  - **Video**: Hardware-accelerated via `libcamera-vid` (Pi) or test sources (host)
  - **Audio**: Membrane Framework pipeline with Opus codec
  - **WebRTC**: Browser-based streaming with low latency

  ## Architecture

  ```
  Video: libcamera-vid (HW H264) → UDP → WebRTC
         └── MJPEG tap → GenStage → Face Tracking

  Audio: Mic → Membrane → Opus → WebRTC
         Speaker ← Membrane ← Opus ← WebRTC
  ```

  ## Usage

      # Start media streaming
      {:ok, _pid} = Oira.Media.start_streaming(client_ip: {192, 168, 1, 100})

      # Stop streaming
      Oira.Media.stop_streaming()

      # Subscribe to frames for processing
      Oira.Media.subscribe_frames(self(), sample_rate: 10)

  ## Configuration

  Configure in `config/config.exs`:

      config :oira, :media,
        video_enabled: true,
        audio_enabled: true,
        video_width: 1280,
        video_height: 720,
        video_fps: 30,
        video_bitrate: 2_000_000,
        audio_sample_rate: 16_000

  """

  alias Oira.Media.{Supervisor, VideoStreamer, FrameTap}

  @doc """
  Starts media streaming to the specified client.

  ## Options

    * `:client_ip` - The client's IP address (required for UDP)
    * `:video_port` - UDP port for video (default: 5004)
    * `:audio_port` - UDP port for audio (default: 5006)
    * `:video_enabled` - Enable video streaming (default: true)
    * `:audio_enabled` - Enable audio streaming (default: true)

  """
  @spec start_streaming(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_streaming(opts \\ []) do
    Supervisor.start_streaming(opts)
  end

  @doc """
  Stops all media streaming.
  """
  @spec stop_streaming() :: :ok
  def stop_streaming do
    Supervisor.stop_streaming()
  end

  @doc """
  Checks if media streaming is active.
  """
  @spec streaming?() :: boolean()
  def streaming? do
    Supervisor.streaming?()
  end

  @doc """
  Subscribe to video frames for processing (face tracking, etc.).

  Frames are delivered as `{:frame, jpeg_data, timestamp}` messages.

  ## Options

    * `:sample_rate` - Receive every Nth frame (default: 3, meaning ~10fps from 30fps)
    * `:format` - Frame format, `:jpeg` or `:raw` (default: :jpeg)

  """
  @spec subscribe_frames(pid(), keyword()) :: :ok | {:error, term()}
  def subscribe_frames(pid, opts \\ []) do
    FrameTap.subscribe(pid, opts)
  end

  @doc """
  Unsubscribe from video frames.
  """
  @spec unsubscribe_frames(pid()) :: :ok
  def unsubscribe_frames(pid) do
    FrameTap.unsubscribe(pid)
  end

  @doc """
  Get the current video resolution.
  """
  @spec video_resolution() :: {width :: pos_integer(), height :: pos_integer()}
  def video_resolution do
    VideoStreamer.resolution()
  end

  @doc """
  Take a still photo.

  Returns JPEG data.
  """
  @spec capture_photo() :: {:ok, binary()} | {:error, term()}
  def capture_photo do
    VideoStreamer.capture_photo()
  end
end
