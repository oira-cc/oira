defmodule Oira.Media.FrameTap do
  @moduledoc """
  Taps video frames for local processing (face tracking, etc.).

  This module runs independently from the main video stream,
  receiving frames at a reduced rate to avoid overloading
  face tracking inference.

  ## Architecture

  ```
  VideoStreamer
      │
      └── MJPEG stream (parallel)
              │
              ▼
          FrameTap (GenServer)
              │
              ├── Downsample (every Nth frame)
              │
              └── PubSub broadcast
                      │
                      ▼
                  FaceTracker (subscriber)
  ```

  ## Performance

  - Receives frames at configurable rate (default: 10fps from 30fps source)
  - Non-blocking: slow subscribers don't affect video streaming
  - Backpressure: drops frames if processing is slow

  """

  use GenServer

  require Logger

  @pubsub Oira.PubSub
  @topic "media:frames"

  # Client API

  def start_link(config) do
    GenServer.start_link(__MODULE__, config, name: __MODULE__)
  end

  @doc """
  Subscribe to video frames.

  Frames are delivered as `{:frame, jpeg_data, timestamp}` messages.

  ## Options

    * `:sample_rate` - Receive every Nth frame (default: 3)
    * `:format` - Frame format (default: :jpeg)

  """
  @spec subscribe(pid(), keyword()) :: :ok | {:error, term()}
  def subscribe(pid, opts \\ []) do
    sample_rate = Keyword.get(opts, :sample_rate, 3)

    # Subscribe via PubSub
    Phoenix.PubSub.subscribe(@pubsub, @topic)

    # Register subscriber with their preferences
    GenServer.call(__MODULE__, {:register_subscriber, pid, sample_rate})
  end

  @doc """
  Unsubscribe from video frames.
  """
  @spec unsubscribe(pid()) :: :ok
  def unsubscribe(pid) do
    Phoenix.PubSub.unsubscribe(@pubsub, @topic)
    GenServer.call(__MODULE__, {:unregister_subscriber, pid})
  end

  @doc """
  Gets the current frame (most recent).

  Useful for one-shot captures without subscribing.
  """
  @spec current_frame() :: {:ok, binary()} | {:error, :no_frame}
  def current_frame do
    GenServer.call(__MODULE__, :current_frame)
  end

  @doc """
  Gets frame tap statistics.
  """
  @spec stats() :: map()
  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  # Server Callbacks

  @impl true
  def init(config) do
    Logger.info("[FrameTap] Starting frame tap")

    state = %{
      config: config,
      port: nil,
      subscribers: %{},
      frame_count: 0,
      current_frame: nil,
      last_frame_at: nil,
      started_at: System.monotonic_time(:millisecond)
    }

    # Start MJPEG capture asynchronously
    {:ok, state, {:continue, :start_capture}}
  end

  @impl true
  def handle_continue(:start_capture, state) do
    case start_mjpeg_capture(state.config) do
      {:ok, port} ->
        Logger.info("[FrameTap] MJPEG capture started")
        {:noreply, %{state | port: port}}

      {:error, reason} ->
        Logger.warning("[FrameTap] MJPEG capture not available: #{inspect(reason)}")
        # Continue without capture - frames can be pushed manually
        {:noreply, state}
    end
  end

  @impl true
  def handle_call({:register_subscriber, pid, sample_rate}, _from, state) do
    # Monitor the subscriber
    Process.monitor(pid)

    subscribers = Map.put(state.subscribers, pid, %{sample_rate: sample_rate, count: 0})
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_call({:unregister_subscriber, pid}, _from, state) do
    subscribers = Map.delete(state.subscribers, pid)
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_call(:current_frame, _from, state) do
    case state.current_frame do
      nil -> {:reply, {:error, :no_frame}, state}
      frame -> {:reply, {:ok, frame}, state}
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    uptime = System.monotonic_time(:millisecond) - state.started_at

    stats = %{
      frame_count: state.frame_count,
      subscriber_count: map_size(state.subscribers),
      uptime_ms: uptime,
      has_current_frame: state.current_frame != nil
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_info({port, {:data, jpeg_data}}, %{port: port} = state) when is_binary(jpeg_data) do
    # Received a JPEG frame
    timestamp = System.monotonic_time(:microsecond)
    frame_count = state.frame_count + 1

    # Broadcast to subscribers based on their sample rate
    broadcast_frame(jpeg_data, timestamp, frame_count, state.subscribers)

    {:noreply,
     %{
       state
       | frame_count: frame_count,
         current_frame: jpeg_data,
         last_frame_at: timestamp
     }}
  end

  @impl true
  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("[FrameTap] Capture process exited with status #{status}")
    # Try to restart capture
    {:noreply, %{state | port: nil}, {:continue, :start_capture}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Subscriber died, remove from list
    subscribers = Map.delete(state.subscribers, pid)
    {:noreply, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.port do
      Port.close(state.port)
    end

    :ok
  end

  # Private Functions

  defp start_mjpeg_capture(config) do
    case config.backend do
      :libcamera -> start_libcamera_mjpeg(config)
      :v4l2 -> start_v4l2_mjpeg(config)
      :test -> {:error, :no_test_mjpeg}
    end
  end

  # Use libcamera-vid in MJPEG mode for frame tapping
  defp start_libcamera_mjpeg(config) do
    # Reduce resolution for face tracking (less CPU)
    width = div(config.video_width, 2)
    height = div(config.video_height, 2)

    cmd = """
    libcamera-vid \
      --width #{width} \
      --height #{height} \
      --framerate 10 \
      --codec mjpeg \
      --timeout 0 \
      --output -
    """

    start_capture_port(cmd)
  end

  defp start_v4l2_mjpeg(config) do
    width = div(config.video_width, 2)
    height = div(config.video_height, 2)

    cmd = """
    ffmpeg \
      -f v4l2 \
      -video_size #{width}x#{height} \
      -framerate 10 \
      -i /dev/video0 \
      -c:v mjpeg \
      -q:v 5 \
      -f image2pipe \
      -
    """

    start_capture_port(cmd)
  end

  defp start_capture_port(cmd) do
    cmd =
      cmd
      |> String.replace("\n", " ")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    Logger.debug("[FrameTap] Starting: #{cmd}")

    try do
      port =
        Port.open(
          {:spawn, cmd},
          [:binary, :exit_status, {:packet, 4}]
        )

      {:ok, port}
    rescue
      e -> {:error, e}
    end
  end

  defp broadcast_frame(jpeg_data, timestamp, frame_count, subscribers) do
    Enum.each(subscribers, fn {pid, %{sample_rate: rate, count: _count}} ->
      # Send frame if this is the Nth frame for this subscriber
      if rem(frame_count, rate) == 0 do
        send(pid, {:frame, jpeg_data, timestamp})
      end
    end)

    # Also broadcast via PubSub for any listeners
    if rem(frame_count, 3) == 0 do
      Phoenix.PubSub.broadcast(@pubsub, @topic, {:frame, jpeg_data, timestamp})
    end
  end
end
