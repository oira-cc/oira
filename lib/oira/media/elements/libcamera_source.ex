defmodule Oira.Media.Elements.LibcameraSource do
  @moduledoc """
  Membrane Source element for libcamera-vid on Debian/Pi4.

  Spawns `libcamera-vid` process and reads H264 NALUs from stdout.
  Uses the Pi4's hardware VideoCore VI encoder for low CPU usage (~5%).

  ## Requirements

  - Debian with libcamera installed (`apt install libcamera-apps`)
  - Pi4 camera connected and enabled
  - `/dev/video0` available

  ## Usage

      child(:camera, %LibcameraSource{
        width: 1280,
        height: 720,
        framerate: 30,
        bitrate: 2_000_000
      })

  ## Architecture

  ```
  libcamera-vid (Port)
       │
       │ H264 NALUs via stdout
       ▼
  LibcameraSource
       │
       │ Membrane.Buffer
       ▼
  Pipeline
  ```
  """

  use Membrane.Source

  require Logger

  alias Membrane.{Buffer, H264, RemoteStream}

  # Match membrane_rpicam_plugin pattern: output raw H264 bytestream
  def_output_pad :output,
    accepted_format: %RemoteStream{type: :bytestream, content_format: H264},
    flow_control: :push

  def_options width: [
                spec: pos_integer(),
                default: 1280,
                description: "Video width in pixels"
              ],
              height: [
                spec: pos_integer(),
                default: 720,
                description: "Video height in pixels"
              ],
              framerate: [
                spec: pos_integer(),
                default: 30,
                description: "Frames per second"
              ],
              bitrate: [
                spec: pos_integer(),
                default: 2_000_000,
                description: "Video bitrate in bits per second"
              ],
              profile: [
                spec: :baseline | :main | :high,
                default: :baseline,
                description: "H.264 profile"
              ]

  defmodule State do
    @moduledoc false
    defstruct [
      :port,
      :width,
      :height,
      :framerate,
      :bitrate,
      :profile,
      :started_at,
      :executable,
      frame_count: 0,
      stream_format_sent: false
    ]
  end

  @impl true
  def handle_init(_ctx, opts) do
    Logger.info("[LibcameraSource] Initializing #{opts.width}x#{opts.height}@#{opts.framerate}")

    state = %State{
      width: opts.width,
      height: opts.height,
      framerate: opts.framerate,
      bitrate: opts.bitrate,
      profile: opts.profile
    }

    {[], state}
  end

  @impl true
  def handle_setup(_ctx, state) do
    # Check if libcamera-vid or rpicam-vid is available
    # (rpicam-vid is the new name in Raspberry Pi OS Bookworm+)
    case find_camera_executable() do
      nil ->
        Logger.error("[LibcameraSource] No camera executable found! Install with: apt install rpicam-apps")
        {[notify_parent: {:error, :libcamera_not_found}], state}

      executable ->
        Logger.info("[LibcameraSource] Found camera executable: #{executable}")
        {[], %{state | executable: executable}}
    end
  end

  defp find_camera_executable do
    # Try rpicam-vid first (newer), then libcamera-vid (older)
    System.find_executable("rpicam-vid") || System.find_executable("libcamera-vid")
  end

  @impl true
  def handle_playing(_ctx, state) do
    Logger.info("[LibcameraSource] Entering PLAYING state - spawning camera process")

    # Start the libcamera-vid process
    case start_libcamera(state) do
      {:ok, port} ->
        Logger.info("[LibcameraSource] rpicam-vid started successfully!")
        Logger.info("[LibcameraSource]   Port: #{inspect(port)}")
        Logger.info("[LibcameraSource]   Waiting for H264 data...")

        # Send stream format - match membrane_rpicam_plugin pattern
        stream_format = %RemoteStream{type: :bytestream, content_format: H264}

        {
          [stream_format: {:output, stream_format}],
          %{state | port: port, started_at: System.monotonic_time(:millisecond), stream_format_sent: true}
        }

      {:error, reason} ->
        Logger.error("[LibcameraSource] Failed to start camera: #{inspect(reason)}")
        {[notify_parent: {:error, reason}], state}
    end
  end

  @impl true
  def handle_info({port, {:data, data}}, _ctx, %{port: port} = state) do
    # Received H264 data from libcamera-vid
    # Match membrane_rpicam pattern: pass raw bytes with timestamp
    time = Membrane.Time.monotonic_time()
    init_time = state.started_at || time

    buffer = %Buffer{payload: data, pts: time - init_time}

    new_count = state.frame_count + 1

    # Log first few frames and then every 100 frames
    if new_count <= 3 or rem(new_count, 100) == 0 do
      Logger.info("[LibcameraSource] Frame #{new_count}: #{byte_size(data)} bytes")
    end

    new_state = %{state | frame_count: new_count}

    {[buffer: {:output, buffer}], new_state}
  end

  @impl true
  def handle_info({port, {:exit_status, status}}, _ctx, %{port: port} = state) do
    Logger.warning("[LibcameraSource] libcamera-vid exited with status #{status}")
    {[end_of_stream: :output, notify_parent: {:source_ended, status}], %{state | port: nil}}
  end

  @impl true
  def handle_info({:EXIT, port, reason}, _ctx, %{port: port} = state) do
    Logger.warning("[LibcameraSource] Port terminated: #{inspect(reason)}")
    {[end_of_stream: :output], %{state | port: nil}}
  end

  @impl true
  def handle_info(msg, _ctx, state) do
    Logger.debug("[LibcameraSource] Unhandled: #{inspect(msg)}")
    {[], state}
  end

  @impl true
  def handle_terminate_request(_ctx, state) do
    uptime = System.monotonic_time(:millisecond) - (state.started_at || 0)

    Logger.info("[LibcameraSource] TERMINATE REQUEST received")
    Logger.info("[LibcameraSource]   Uptime: #{uptime}ms")
    Logger.info("[LibcameraSource]   Frames received: #{state.frame_count}")
    Logger.info("[LibcameraSource]   Port active: #{state.port != nil}")

    if state.port do
      Logger.info("[LibcameraSource]   Stopping camera process and closing port...")
      os_pid =
        case Port.info(state.port, :os_pid) do
          {:os_pid, pid} -> pid
          _ -> nil
        end

      try do
        Port.close(state.port)
      catch
        _, _ -> :ok
      end

      if is_integer(os_pid) do
        _ = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end
    end

    if state.frame_count == 0 do
      Logger.warning("[LibcameraSource] ZERO FRAMES - rpicam-vid may have failed to produce data!")
      Logger.warning("[LibcameraSource] Check if camera is connected and working: rpicam-vid --list-cameras")
    end

    {[terminate: :normal], state}
  end

  # ============================================================================
  # Private
  # ============================================================================

  defp start_libcamera(state) do
    executable = state.executable || find_camera_executable() || "rpicam-vid"
    args = build_args(state)
    Logger.info("[LibcameraSource] Spawning: #{executable} #{Enum.join(args, " ")}")

    try do
      port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, args: args])
      {:ok, port}
    rescue
      e ->
        {:error, {:port_open_failed, e}}
    end
  end

  defp build_args(state) do
    profile =
      case state.profile do
        :baseline -> "baseline"
        :main -> "main"
        :high -> "high"
      end

    [
      "--nopreview",
      "--width", Integer.to_string(state.width),
      "--height", Integer.to_string(state.height),
      "--framerate", Integer.to_string(state.framerate),
      "--bitrate", Integer.to_string(state.bitrate),
      "--profile", profile,
      "--level", "4.1",
      "--codec", "h264",
      "--intra", "15",
      "--inline",
      "--flush",
      "--autofocus-mode", "continuous",
      "--autofocus-range", "full",
      "--sharpness", "1.2",
      "--timeout", "0",
      "-o", "-"
    ]
  end
end
