defmodule Oira.Application do
  @moduledoc """
  OTP Application for Oira Open Core on Reachy Mini Wireless.

  Supervises five concurrent real-time loops with zero Python on the robot:
  1. 50 Hz 6-DOF Stewart IK & 9-motor Dynamixel SyncWrite (`Oira.Body` + Rust NIF)
  2. 30 fps H.264 WebRTC Live Eyes (`Oira.Media.Supervisor`)
  3. Native Rust ONNX Gesture Policy (`Oira.Voice.GesturePolicy`)
  4. 4-Mic XMOS DOA + Hands-Free Voice Loop (`Oira.Voice.RobotConversationLoop`)
  5. Hugging Face Cloud Voice/Vision/MCP & LiveView Showcase (`Oira.Bridge.Endpoint`)
  """

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    backend = Application.get_env(:oira, :backend, :hardware)
    Logger.info("[Oira] Starting Oira Open Core (backend=#{backend})...")

    :ok = Oira.Kinematics.ReachyNif.init()
    Logger.info("[Oira] Rust kinematics NIF initialized")

    children = [
      {Phoenix.PubSub, name: Oira.PubSub},
      Oira.Access,
      {Registry, keys: :unique, name: Oira.Registry},
      {Task.Supervisor, name: Oira.IOTasks},
      Oira.Telemetry,
      Oira.SystemMetrics,
      Oira.RobotState,
      {Oira.Media.Supervisor, []},
      motor_supervisor_spec(backend),
      Oira.Runtime,
      Oira.Safety,
      {Oira.Body, [backend: backend]},
      Oira.Body.PositionBroadcaster,
      Oira.Unconscious.Supervisor,
      Oira.Motion,
      Oira.Motion.Manager,
      Oira.Voice.TurnTelemetry,
      Oira.Voice.XmosDoa,
      Oira.Voice.GesturePolicy,
      Oira.Voice.AudioPlayer,
      Oira.Voice.TurnCoordinator,
      Oira.Voice.RobotConversationLoop,
      Oira.Voice.RealtimeSession,
      Oira.Bridge.Endpoint,
      Oira.Companion.HFAuth,
      Oira.MCP.ToolSpaces
    ]

    opts = [strategy: :rest_for_one, name: Oira.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        Logger.info("[Oira] Application started successfully")
        on_startup()
        {:ok, pid}

      {:error, reason} = error ->
        Logger.error("[Oira] Failed to start: #{inspect(reason)}")
        error
    end
  end

  @impl true
  def prep_stop(state) do
    Logger.info("[Oira] Shutting down — disarming motors safely")
    if Oira.Body.ready?(), do: Oira.Body.disable()
    state
  end

  defp motor_supervisor_spec(backend) do
    dynamixel = Application.get_env(:oira, :dynamixel, [])
    port = Keyword.get(dynamixel, :port, "/dev/ttyAMA3")
    baudrate = Keyword.get(dynamixel, :baudrate, 1_000_000)

    motor_opts =
      case backend do
        :hardware -> [backend: :hardware, port: port, baudrate: baudrate]
        _ -> [backend: :mock]
      end

    {Oira.Motor.Supervisor, motor_opts}
  end

  defp on_startup do
    if Application.get_env(:oira, :auto_arm_on_start, false) do
      Task.start(fn ->
        Process.sleep(500)
        _ = Oira.Body.enable()
      end)
    end
  end
end
