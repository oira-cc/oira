defmodule Oira.Media.Supervisor do
  @moduledoc """
  Supervises all media streaming processes.

  The media system uses a hybrid architecture:
  - Video streaming via hardware encoder (libcamera-vid Port) - legacy
  - VideoPipeline via Membrane Framework - new architecture
  - Audio streaming via Membrane Framework
  - Frame tapping for explicit on-demand camera snapshots

  ## Supervision Strategy

  Uses `:one_for_all` because media processes are interdependent.

  ```
  Media.Supervisor (:one_for_all)
  ├── Registry (process registry)
  ├── DynamicSupervisor (streaming sessions)
  │   ├── VideoStreamer (legacy Port-based)
  │   ├── VideoPipeline (Membrane-based) [NEW]
  │   ├── FrameTap (face tracking)
  │   └── AudioPipeline (Membrane)
  ```

  ## Video Pipeline (NEW)

  Use `start_video_pipeline/1` to start the Membrane-based video pipeline.
  This is the new architecture following José Valim patterns.
  """

  use Supervisor

  require Logger

  @registry Oira.Media.Registry

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      # Registry for media processes
      {Registry, keys: :unique, name: @registry},

      # Dynamic supervisor for streaming sessions
      {DynamicSupervisor, name: Oira.Media.StreamingSupervisor, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc """
  Starts media streaming to a client.
  """
  @spec start_streaming(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_streaming(opts) do
    # Check if already streaming
    if streaming?() do
      {:error, :already_streaming}
    else
      start_streaming_children(opts)
    end
  end

  defp start_streaming_children(opts) do
    config = build_config(opts)

    children = [
      # Video streamer (hardware-accelerated)
      {Oira.Media.VideoStreamer, config},

      # Frame tap for face tracking (connects to video)
      {Oira.Media.FrameTap, config},

      # Audio pipeline (Membrane-based)
      # Temporarily disabled until we verify video works
      # {Oira.Media.AudioPipeline, config}
    ]

    # Start each child under the dynamic supervisor
    results =
      Enum.reduce_while(children, {:ok, []}, fn {mod, conf}, {:ok, pids} ->
        case DynamicSupervisor.start_child(Oira.Media.StreamingSupervisor, {mod, conf}) do
          {:ok, pid} ->
            {:cont, {:ok, [pid | pids]}}

          {:error, reason} ->
            # Cleanup already started children
            Enum.each(pids, &DynamicSupervisor.terminate_child(Oira.Media.StreamingSupervisor, &1))
            {:halt, {:error, reason}}
        end
      end)

    case results do
      {:ok, pids} ->
        Logger.info("[Media] Started streaming with #{length(pids)} processes")
        {:ok, List.first(pids)}

      {:error, reason} ->
        Logger.error("[Media] Failed to start streaming: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Stops all media streaming.
  """
  @spec stop_streaming() :: :ok
  def stop_streaming do
    # Get all children and terminate them
    children = DynamicSupervisor.which_children(Oira.Media.StreamingSupervisor)

    Enum.each(children, fn {_, pid, _, _} ->
      DynamicSupervisor.terminate_child(Oira.Media.StreamingSupervisor, pid)
    end)

    Logger.info("[Media] Stopped streaming")
    :ok
  end

  @doc """
  Checks if media streaming is active.
  """
  @spec streaming?() :: boolean()
  def streaming? do
    case DynamicSupervisor.which_children(Oira.Media.StreamingSupervisor) do
      [] -> false
      _ -> true
    end
  end

  # ============================================================================
  # Video Pipeline (Membrane-based) - NEW
  # ============================================================================

  @doc """
  Start the Membrane-based video pipeline.

  This is the new architecture following José Valim patterns.
  Replaces the legacy Port-based VideoStreamer.

  ## Options

  - `:stream_config` - StreamConfig struct (default: medium preset)
  - `:pubsub_topic` - PubSub topic for notifications
  - `:recordings_dir` - Directory for recordings

  ## Example

      {:ok, pid} = Media.Supervisor.start_video_pipeline(
        stream_config: StreamConfig.preset(:high),
        pubsub_topic: "video:my_session"
      )
  """
  @spec start_video_pipeline(keyword() | map()) :: {:ok, pid()} | {:error, term()}
  def start_video_pipeline(opts \\ %{})

  def start_video_pipeline(opts) when is_list(opts) do
    start_video_pipeline(Map.new(opts))
  end

  def start_video_pipeline(opts) when is_map(opts) do
    alias Oira.Media.{VideoPipeline, StreamConfig}

    config = %{
      stream_config: Map.get(opts, :stream_config, StreamConfig.preset(:medium)),
      pubsub_topic: Map.get(opts, :pubsub_topic, "video:pipeline"),
      recordings_dir: Map.get(opts, :recordings_dir, recordings_dir()),
      backend: Map.get(opts, :backend),
      webrtc_signaling: Map.get(opts, :webrtc_signaling)
    }

    DynamicSupervisor.start_child(
      Oira.Media.StreamingSupervisor,
      {VideoPipeline, config}
    )
  end

  @doc """
  Stop the video pipeline.
  """
  @spec stop_video_pipeline(pid()) :: :ok | {:error, term()}
  def stop_video_pipeline(pid) do
    DynamicSupervisor.terminate_child(Oira.Media.StreamingSupervisor, pid)
  end

  @doc """
  Get all active video pipeline PIDs.
  """
  @spec video_pipelines() :: [pid()]
  def video_pipelines do
    Oira.Media.StreamingSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.filter(fn {_, _pid, _, [mod]} ->
      mod == Oira.Media.VideoPipeline
    end)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
  end

  defp recordings_dir do
    Path.join(:code.priv_dir(:oira), "recordings")
  end

  # Build configuration from options and defaults
  defp build_config(opts) do
    defaults = Application.get_env(:oira, :media, [])

    %{
      # Video settings
      video_enabled: Keyword.get(opts, :video_enabled, Keyword.get(defaults, :video_enabled, true)),
      video_width: Keyword.get(opts, :video_width, Keyword.get(defaults, :video_width, 1280)),
      video_height: Keyword.get(opts, :video_height, Keyword.get(defaults, :video_height, 720)),
      video_fps: Keyword.get(opts, :video_fps, Keyword.get(defaults, :video_fps, 30)),
      video_bitrate: Keyword.get(opts, :video_bitrate, Keyword.get(defaults, :video_bitrate, 2_000_000)),

      # Audio settings
      audio_enabled: Keyword.get(opts, :audio_enabled, Keyword.get(defaults, :audio_enabled, true)),
      audio_sample_rate: Keyword.get(opts, :audio_sample_rate, Keyword.get(defaults, :audio_sample_rate, 16_000)),

      # Network settings
      client_ip: Keyword.get(opts, :client_ip, {127, 0, 0, 1}),
      video_port: Keyword.get(opts, :video_port, Keyword.get(defaults, :video_port, 5004)),
      audio_port: Keyword.get(opts, :audio_port, Keyword.get(defaults, :audio_port, 5006)),

      # Backend detection
      backend: detect_backend()
    }
  end

  # Detect which video backend to use
  defp detect_backend do
    cond do
      # Check for Raspberry Pi camera
      File.exists?("/dev/video0") and System.find_executable("libcamera-vid") ->
        :libcamera

      # Check for V4L2 device (USB webcam, etc.)
      File.exists?("/dev/video0") ->
        :v4l2

      # Fallback to test pattern
      true ->
        :test
    end
  end
end
