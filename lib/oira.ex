defmodule Oira do
  @moduledoc """
  Public Elixir API for **Oira Open Core** on Pollen Robotics' Reachy Mini Wireless.

  Provides safe high-level control over the 9-actuator body, 50 Hz 6-DOF Stewart
  platform kinematics, sleep/antenna-wake lifecycle, real-time concurrency probe,
  and Hugging Face Cloud AI stack.
  """

  alias Oira.{Body, Motion, Safety}
  alias Oira.Kinematics.{SafeMotion, Stewart}
  alias Oira.Motion.{EmotionCatalog, Manager}
  alias Oira.Telemetry.ConcurrencyProbe

  @type pose :: %{
          optional(:x) => float(),
          optional(:y) => float(),
          optional(:z) => float(),
          optional(:roll) => float(),
          optional(:pitch) => float(),
          optional(:yaw) => float()
        }

  @spec status() :: map()
  def status do
    body = Body.get_state()

    %{
      edition: Oira.Edition.current(),
      backend: body[:backend],
      armed: body[:armed],
      runtime_state: body[:runtime_state],
      sleep_phase: Oira.Sleep.phase(),
      concurrency: ConcurrencyProbe.snapshot()
    }
  end

  @spec arm() :: :ok | {:error, term()}
  def arm, do: Body.enable()

  @spec disarm() :: :ok | {:error, term()}
  def disarm, do: Body.disable()

  @spec emergency_stop() :: :ok | {:error, term()}
  def emergency_stop, do: Body.emergency_stop()

  @spec armed?() :: boolean()
  def armed?, do: Body.armed_ready?()

  @spec set_head_pose(pose(), keyword()) :: :ok | {:error, term()}
  def set_head_pose(pose, opts \\ []) when is_map(pose) do
    duration = Keyword.get(opts, :duration, 0.5)
    interpolation = Keyword.get(opts, :interpolation, :smooth)

    target =
      pose
      |> Stewart.apply_limits()
      |> Stewart.clamp_pose()

    Motion.goto_head_pose(target, duration, interpolation)
  end

  @spec get_head_pose() :: pose()
  def get_head_pose do
    %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.0, yaw: 0.0}
  end

  @spec center_head(keyword()) :: :ok | {:error, term()}
  def center_head(opts \\ []) do
    set_head_pose(Stewart.neutral_pose(), opts)
  end

  @spec look_at({number(), number(), number()}, keyword()) :: :ok | {:error, term()}
  def look_at({x, y, z}, opts \\ []) do
    duration = Keyword.get(opts, :duration, 0.5)
    auto_body = Keyword.get(opts, :auto_body, true)
    body_yaw = get_body_yaw()

    {:ok, plan} = SafeMotion.plan_look_at({x, y, z}, body_yaw)

    case plan do
      %{type: :head_only, head_pose: pose} ->
        set_head_pose(pose, opts)

      %{type: :coordinated, head_pose: pose, body_yaw: new_body_yaw} when auto_body ->
        Motion.execute(%{head_pose: pose, body_yaw: new_body_yaw}, duration)

      %{type: :coordinated, head_pose: pose} ->
        set_head_pose(pose, opts)
    end
  end

  @spec look_at_angles(number(), number(), keyword()) :: :ok | {:error, term()}
  def look_at_angles(yaw, pitch, opts \\ []) do
    current_pose = get_head_pose()

    pose = %{
      x: current_pose.x,
      y: current_pose.y,
      z: current_pose.z,
      roll: 0.0,
      pitch: pitch * 1.0,
      yaw: yaw * 1.0
    }

    set_head_pose(pose, Keyword.merge([duration: 0.3], opts))
  end

  @spec set_body_yaw(number(), keyword()) :: :ok | {:error, term()}
  def set_body_yaw(yaw, _opts \\ []) when is_number(yaw) do
    clamped = yaw |> max(-2.79) |> min(2.79)
    home = Oira.Config.HomePositions.get(10)
    steps_per_radian = 4096 / (2 * :math.pi())
    ticks = round(home + clamped * steps_per_radian)
    Body.move_motor(10, ticks)
  end

  @spec get_body_yaw() :: float()
  def get_body_yaw do
    positions = Body.get_positions()
    home = Oira.Config.HomePositions.get(10)
    current = Map.get(positions, 10, home)
    steps_per_radian = 4096 / (2 * :math.pi())
    (current - home) / steps_per_radian
  end

  @spec set_antennas(number(), number(), keyword()) :: :ok | {:error, term()}
  def set_antennas(right, left, _opts \\ []) do
    r = right |> max(-0.79) |> min(0.79)
    l = left |> max(-0.79) |> min(0.79)
    steps_per_radian = 4096 / (2 * :math.pi())
    home_right = Oira.Config.HomePositions.get(18)
    home_left = Oira.Config.HomePositions.get(17)
    _ = Body.move_motor(18, round(home_right + r * steps_per_radian))
    Body.move_motor(17, round(home_left + l * steps_per_radian))
  end

  @spec wiggle_antennas(keyword()) :: :ok
  def wiggle_antennas(_opts \\ []) do
    Task.start(fn ->
      if Body.armed_ready?() do
        _ = set_antennas(0.35, -0.35)
        Process.sleep(160)
        _ = set_antennas(-0.35, 0.35)
        Process.sleep(160)
        _ = set_antennas(0.25, -0.25)
        Process.sleep(140)
        _ = set_antennas(0.0, 0.0)
      end
    end)

    :ok
  end

  @spec play_animation(atom() | String.t(), keyword()) :: :ok | {:error, term()}
  def play_animation(name, _opts \\ []) do
    if Process.whereis(Manager) do
      case EmotionCatalog.load_move(to_string(name), max_duration_s: 3.0) do
        {:ok, move} ->
          Manager.play_move(move)
          :ok

        {:error, _} ->
          wiggle_antennas()
      end
    else
      :ok
    end
  end

  @spec run_diagnostics() :: {:ok, map()}
  def run_diagnostics do
    {:ok,
     %{
       body_ready: Body.ready?(),
       armed: Body.armed_ready?(),
       safety: Safety.state(),
       concurrency: ConcurrencyProbe.snapshot(),
       gesture_policy: Oira.Voice.GesturePolicy.status()
     }}
  end
end
