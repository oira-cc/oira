defmodule Oira.Media.VideoPipeline do
  @moduledoc """
  Membrane Pipeline for video capture, streaming, and recording.

  This is the main entry point for all video operations.

  ## Architecture

      Camera → Tee → File Sink (recording)
                  → WebRTC Sink (browser) [Phase 2]
                  → Eye Element (CV) [Phase 3]

  ## Usage

      # Start pipeline with default config
      {:ok, pid} = VideoPipeline.start_link(%{})

      # Start recording
      :ok = VideoPipeline.start_recording(pid, "my_recording")

      # Stop recording
      {:ok, recording} = VideoPipeline.stop_recording(pid)

      # Get status
      VideoPipeline.status(pid)

  ## Configuration

      config = %{
        stream_config: StreamConfig.preset(:medium),
        pubsub_topic: "video:pipeline",
        recordings_dir: "priv/recordings"
      }

  ## Backends

  - `:rpicam` - Raspberry Pi camera via membrane_rpicam_plugin (hardware)
  - `:file` - File source for testing (development)
  - `:test` - Generated test pattern (development)

  ## José Valim Pattern

  - Data structures first (Frame, Recording, StreamConfig)
  - Minimal state in pipeline (just config + status)
  - PubSub for notifications (fire-and-forget)
  - Let it crash (camera disconnect → supervisor restart)
  """

  use Membrane.Pipeline

  require Logger

  alias Oira.Media.{StreamConfig, Recording}
  alias Oira.Media.Elements.{LibcameraSource, FrameTap}

  # ============================================================================
  # Types
  # ============================================================================

  @type backend :: :libcamera | :ffmpeg | :file | :test
  @type opts :: %{
          optional(:stream_config) => StreamConfig.t(),
          optional(:pubsub_topic) => String.t(),
          optional(:recordings_dir) => Path.t(),
          optional(:backend) => backend(),
          optional(:webrtc_signaling) => Membrane.WebRTC.Signaling.t()
        }

  # ============================================================================
  # Client API
  # ============================================================================

  @active_key {__MODULE__, :active_pipeline}

  @doc """
  Start the video pipeline.
  """
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts) do
    Membrane.Pipeline.start_link(__MODULE__, opts)
  end

  @doc """
  Start a single exclusive live video pipeline, cleanly terminating any prior
  pipeline (or orphaned `rpicam-vid`) so switching between `/iseeyou` and `/world`
  never leaves `/dev/video*` locked or produces a black screen.
  """
  @spec start_exclusive(opts()) :: {:ok, pid(), pid()} | {:error, term()}
  def start_exclusive(opts) do
    stop_active()

    case Membrane.Pipeline.start_link(__MODULE__, opts) do
      {:ok, sup, pid} ->
        :persistent_term.put(@active_key, pid)
        {:ok, sup, pid}

      error ->
        error
    end
  end

  @doc "Stop any currently active video pipeline and release the Pi Cam cleanly."
  @spec stop_active() :: :ok
  def stop_active do
    case :persistent_term.get(@active_key, nil) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          try do
            Membrane.Pipeline.terminate(pid)
          catch
            :exit, _ -> :ok
          end

          Process.sleep(180)
        end

        :persistent_term.put(@active_key, nil)

      _ ->
        :ok
    end

    # Ensure no lingering rpicam-vid holds libcamera on CM4
    if Application.get_env(:oira, :backend) == :hardware and System.find_executable("pkill") != nil do
      _ = System.cmd("pkill", ["-x", "rpicam-vid"], stderr_to_stdout: true)
      Process.sleep(100)
    end

    :ok
  end

  @doc "Return true if a live `VideoPipeline` is currently active."
  @spec active?() :: boolean()
  def active? do
    case :persistent_term.get(@active_key, nil) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  @doc """
  Start recording to file.
  """
  @spec start_recording(pid(), String.t()) :: :ok | {:error, term()}
  def start_recording(pid, name) do
    Membrane.Pipeline.call(pid, {:start_recording, name})
  end

  @doc """
  Stop recording and finalize file.
  """
  @spec stop_recording(pid()) :: {:ok, Recording.t()} | {:error, term()}
  def stop_recording(pid) do
    Membrane.Pipeline.call(pid, :stop_recording)
  end

  @doc """
  Get pipeline status.
  """
  @spec status(pid()) :: map()
  def status(pid) do
    Membrane.Pipeline.call(pid, :status)
  end

  @doc """
  Terminate the pipeline.
  """
  @spec terminate(pid()) :: :ok
  def terminate(pid) do
    Membrane.Pipeline.terminate(pid)
  end

  # ============================================================================
  # Pipeline Callbacks
  # ============================================================================

  @impl true
  def handle_init(_ctx, opts) do
    Logger.info("[VideoPipeline] Initializing")

    config = Map.get(opts, :stream_config, StreamConfig.preset(:medium))
    pubsub_topic = Map.get(opts, :pubsub_topic, "video:pipeline")
    recordings_dir = Map.get(opts, :recordings_dir, recordings_dir())
    backend = Map.get(opts, :backend) || detect_backend()
    webrtc_signaling = Map.get(opts, :webrtc_signaling)

    Logger.info("[VideoPipeline] Backend: #{backend}")
    Logger.info("[VideoPipeline] Config: #{config.width}x#{config.height}@#{config.fps}")
    Logger.info("[VideoPipeline] WebRTC signaling: #{webrtc_signaling != nil}")
    Logger.info("[VideoPipeline] rpicam-vid available: #{System.find_executable("rpicam-vid") != nil}")
    Logger.info("[VideoPipeline] libcamera-vid available: #{System.find_executable("libcamera-vid") != nil}")

    # Ensure recordings directory exists
    File.mkdir_p!(recordings_dir)

    # Build initial pipeline spec (camera + tee)
    source_spec = build_source_spec(backend, config)

    # Add WebRTC sink if signaling provided
    webrtc_spec = if webrtc_signaling do
      Logger.info("[VideoPipeline] WebRTC signaling provided, building WebRTC spec")
      build_webrtc_spec(webrtc_signaling, config)
    else
      Logger.warning("[VideoPipeline] No WebRTC signaling provided - video won't stream to browser!")
      []
    end

    state = %{
      config: config,
      pubsub_topic: pubsub_topic,
      recordings_dir: recordings_dir,
      backend: backend,
      webrtc_signaling: webrtc_signaling,
      recording: nil,
      frame_count: 0,
      started_at: System.monotonic_time(:millisecond)
    }

    broadcast(pubsub_topic, {:status, :starting})

    {[spec: source_spec ++ webrtc_spec], state}
  end

  @impl true
  def handle_setup(_ctx, state) do
    Logger.info("[VideoPipeline] Setup complete")
    broadcast(state.pubsub_topic, {:status, :running})
    {[], state}
  end

  # ============================================================================
  # Recording Management
  # ============================================================================

  @impl true
  def handle_call({:start_recording, name}, _ctx, state) do
    if state.recording do
      {[reply: {:error, :already_recording}], state}
    else
      recording = Recording.new(name, state.recordings_dir,
        width: state.config.width,
        height: state.config.height,
        fps: state.config.fps,
        codec: state.config.codec
      )

      # Ensure directory exists
      Recording.ensure_directory!(recording)

      # Start recording state
      recording = Recording.start(recording)

      Logger.info("[VideoPipeline] Starting recording: #{recording.id}")

      # Add file sink dynamically
      spec = [
        get_child(:tee)
        |> via_out(Pad.ref(:output, make_ref()))
        |> child(:raw_sink, %Membrane.File.Sink{
          location: recording.raw_path
        })
      ]

      broadcast(state.pubsub_topic, {:recording_started, recording.id})

      {[spec: spec, reply: :ok], %{state | recording: recording}}
    end
  end

  @impl true
  def handle_call(:stop_recording, _ctx, state) do
    if state.recording do
      Logger.info("[VideoPipeline] Stopping recording: #{state.recording.id}")

      # Finalize recording
      recording = Recording.stop(state.recording, frame_count: state.frame_count)

      # Remove file sink
      actions = [
        remove_children: [:raw_sink],
        reply: {:ok, recording}
      ]

      broadcast(state.pubsub_topic, {:recording_stopped, Recording.to_summary(recording)})

      {actions, %{state | recording: nil}}
    else
      {[reply: {:error, :not_recording}], state}
    end
  end

  @impl true
  def handle_call(:status, _ctx, state) do
    uptime = System.monotonic_time(:millisecond) - state.started_at

    status = %{
      backend: state.backend,
      config: %{
        width: state.config.width,
        height: state.config.height,
        fps: state.config.fps
      },
      recording: state.recording && Recording.to_summary(state.recording),
      frame_count: state.frame_count,
      uptime_ms: uptime,
      pubsub_topic: state.pubsub_topic
    }

    {[reply: status], state}
  end

  # ============================================================================
  # Stream Handling
  # ============================================================================

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :source, _ctx, state) do
    Logger.info("[VideoPipeline] New tracks from source: #{inspect(tracks)}")
    {[], state}
  end

  @impl true
  def handle_child_notification(notification, child, _ctx, state) do
    Logger.debug("[VideoPipeline] #{child}: #{inspect(notification)}")
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(:source, _pad, _ctx, state) do
    Logger.info("[VideoPipeline] Source ended")
    broadcast(state.pubsub_topic, {:status, :source_ended})
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(_element, _pad, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_info(msg, _ctx, state) do
    Logger.debug("[VideoPipeline] Unhandled: #{inspect(msg)}")
    {[], state}
  end

  # ============================================================================
  # Private: Pipeline Construction
  # ============================================================================

  defp build_source_spec(:libcamera, config) do
    # Debian/Pi4 camera via libcamera-vid
    # NOTE: Not using Tee for now - direct connection to test data flow
    Logger.info("[VideoPipeline] Using libcamera-vid source (#{config.width}x#{config.height}@#{config.fps})")

    [
      child(:source, %LibcameraSource{
        width: config.width,
        height: config.height,
        framerate: config.fps,
        bitrate: config.bitrate,
        profile: config.profile
      })
    ]
  end

  defp build_source_spec(:ffmpeg, config) do
    # FFmpeg with V4L2 for USB cameras or other devices
    Logger.info("[VideoPipeline] Using FFmpeg/V4L2 source")

    # FFmpeg command to read from V4L2 and output H264
    # This creates a Port-based source similar to LibcameraSource
    # For now, fall back to test mode - TODO: implement FFmpegSource
    Logger.warning("[VideoPipeline] FFmpeg source not yet implemented, using test mode")
    build_source_spec(:test, config)
  end

  defp build_source_spec(:file, config) do
    # File source for testing
    sample_file = sample_video_path()
    Logger.info("[VideoPipeline] Using File source: #{sample_file}")

    if File.exists?(sample_file) do
      [
        child(:source, %Membrane.File.Source{
          location: sample_file
        })
        |> child(:tee, Membrane.Tee.Parallel)
      ]
    else
      Logger.warning("[VideoPipeline] Sample file not found, using test pattern")
      build_source_spec(:test, config)
    end
  end

  defp build_source_spec(:test, _config) do
    # Test pattern - for now just log that we need a source
    # In production, we'd use FFmpeg or a native test pattern generator
    Logger.warning("[VideoPipeline] TEST MODE - No camera source! Video will be black!")

    # Create a minimal pipeline with just tee (no source)
    # This allows the structure to exist for testing supervision
    [
      child(:tee, Membrane.Tee.Parallel)
    ]
  end

  defp build_webrtc_spec(signaling, config) do
    # WebRTC sink for browser streaming
    # Raw H264 bytestream → Parser → FrameTap → WebRTC Sink
    Logger.info("[VideoPipeline] Adding WebRTC sink for browser streaming")
    Logger.info("[VideoPipeline] source → h264_parser → frame_tap → webrtc_sink")

    # Pipeline with FrameTap for CV processing:
    # - H264 Parser with :nalu alignment for WebRTC
    # - FrameTap decodes periodic frames for face detection
    # - WebRTC Sink streams to browser
    [
      get_child(:source)
      # Parse raw H264 bytestream into NAL units
      |> child(:h264_parser, %Membrane.H264.Parser{
        output_stream_structure: :annexb,
        output_alignment: :nalu,
        generate_best_effort_timestamps: %{framerate: {config.fps, 1}}
      })
      # Tap frames for CV (face detection)
      |> child(:frame_tap, %FrameTap{
        interval_ms: 200,
        pubsub_topic: "video:frames"
      })
      # WebRTC sink for browser
      |> via_in(:input, options: [kind: :video])
      |> child(:webrtc_sink, %Membrane.WebRTC.Sink{
        signaling: signaling,
        video_codec: :h264
      })
    ]
  end

  # ============================================================================
  # Private: Helpers
  # ============================================================================

  defp detect_backend do
    cond do
      # Check for rpicam-vid or libcamera-vid (Debian/Pi4 with Pi camera)
      # rpicam-vid is the new name in Raspberry Pi OS Bookworm+
      System.find_executable("rpicam-vid") || System.find_executable("libcamera-vid") ->
        :libcamera

      # Check for V4L2 device with FFmpeg
      File.exists?("/dev/video0") and System.find_executable("ffmpeg") ->
        :ffmpeg

      # Check for sample video file
      File.exists?(sample_video_path()) ->
        :file

      # Fallback to test pattern
      true ->
        :test
    end
  end

  defp recordings_dir do
    Path.join(:code.priv_dir(:oira), "recordings")
  end

  defp sample_video_path do
    Path.join(:code.priv_dir(:oira), "samples/test_video.h264")
  end

  defp broadcast(nil, _msg), do: :ok

  defp broadcast(topic, msg) when is_binary(topic) do
    Phoenix.PubSub.broadcast(Oira.PubSub, topic, msg)
  end
end
