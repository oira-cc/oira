defmodule Oira.Behaviors.ConversationProsody do
  @moduledoc """
  Speech- and conversation-driven expressive body prosody.

  Subscribes to `"voice:turn"` PubSub events emitted by `Oira.Voice.TurnCoordinator`
  and translates conversational states into warm, subtle Reachy Mini gestures
  (antenna perks, listening tilt, thinking gaze, speaking micro-nods, attentive
  barge-in perk, and smooth return to calibrated `HomePositions`).

  Always gated by `Oira.Authority.check(:behavior, :express)` and uses batched
  `Oira.Body.set_positions/1` (`sync_write`), working identically in MuJoCo
  simulation, WASM, mock, and real CM4 hardware.
  """

  use GenServer

  alias Oira.Authority
  alias Oira.Kinematics.ReachyNif
  alias Oira.Motor.Config, as: MotorConfig
  alias Oira.Voice.TurnCoordinator
  alias Phoenix.PubSub

  @speaking_cadence_ms 450
  @ticks_per_radian 4096.0 / (2.0 * :math.pi())
  @stewart_ids [11, 12, 13, 14, 15, 16]
  @neutral_pose %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.0, yaw: 0.0}

  defstruct enabled: true,
            phase: :idle,
            nod_step: 0,
            speaking_timer: nil

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def enable(server \\ __MODULE__), do: GenServer.cast(server, :enable)
  def disable(server \\ __MODULE__), do: GenServer.cast(server, :disable)
  def enabled?(server \\ __MODULE__), do: GenServer.call(server, :enabled?)

  @doc """
  Convert a physical 3D head + body + antenna pose (SI units: meters & radians)
  into a geometrically valid 9-motor Dynamixel tick map around `HomePositions`.

  Uses differential 6-DOF Stewart inverse kinematics (`ReachyNif.inverse_kinematics/1`
  relative to the neutral pose) so all 6 parallel actuators move in exact
  rigid-body harmony without linkage binding, while respecting this robot's
  calibrated `HomePositions` and `MotorConfig` mechanical limits.
  """
  @spec pose_to_positions(map()) :: %{non_neg_integer() => integer()}
  def pose_to_positions(pose) when is_map(pose) do
    # Preserve the calibrated rest pose until the first complete wake. Thereafter
    # use the same zero as the wake trajectory for breathing, gaze and speech.
    home = Oira.Sleep.awake_home()

    head_pose = %{
      x: Map.get(pose, :x, 0.0) * 1.0,
      y: Map.get(pose, :y, 0.0) * 1.0,
      z: Map.get(pose, :z, 0.0) * 1.0,
      roll: Map.get(pose, :roll, 0.0) * 1.0,
      pitch: Map.get(pose, :pitch, 0.0) * 1.0,
      yaw: Map.get(pose, :yaw, 0.0) * 1.0
    }

    stewart_map = solve_stewart_deltas(head_pose, home)

    body_yaw_ticks =
      round(home[10] + Map.get(pose, :body_yaw, 0.0) * @ticks_per_radian)
      |> clamp_motor(10)

    ant_r_ticks =
      round(home[17] + Map.get(pose, :antenna_right, 0.0) * @ticks_per_radian)
      |> clamp_motor(17)

    ant_l_ticks =
      round(home[18] + Map.get(pose, :antenna_left, 0.0) * @ticks_per_radian)
      |> clamp_motor(18)

    home
    |> Map.merge(stewart_map)
    |> Map.put(10, body_yaw_ticks)
    |> Map.put(17, ant_r_ticks)
    |> Map.put(18, ant_l_ticks)
  end

  @doc """
  Pure prosody target map (`motor_id => ticks`) for a given conversational prosody cue.
  Solved in physical 3D pose space via 6-DOF Stewart IK around `HomePositions`.
  """
  @spec target_positions(atom(), non_neg_integer()) :: %{non_neg_integer() => integer()}
  def target_positions(prosody, step \\ 0) do
    prosody
    |> prosody_pose(step)
    |> pose_to_positions()
  end

  @doc "Physical 3D body-frame pose (meters & radians) for a conversational prosody cue."
  @spec prosody_pose(atom(), non_neg_integer()) :: map()
  def prosody_pose(:prosody_listening, _step) do
    %{roll: 0.10, pitch: -0.04, yaw: 0.06, body_yaw: 0.04, antenna_right: 0.16, antenna_left: -0.16}
  end

  def prosody_pose(:prosody_thinking, _step) do
    %{roll: -0.07, pitch: -0.09, yaw: -0.06, body_yaw: -0.04, antenna_right: 0.22, antenna_left: 0.06}
  end

  def prosody_pose(:prosody_speaking, step) do
    phase = step * 1.1
    %{
      roll: 0.055 * :math.sin(phase * 0.8),
      pitch: -0.03 + 0.065 * :math.sin(phase * 1.2),
      yaw: 0.08 * :math.cos(phase * 0.6),
      body_yaw: 0.04 * :math.cos(phase * 0.5),
      antenna_right: 0.14 + 0.12 * :math.sin(phase),
      antenna_left: -0.14 - 0.12 * :math.sin(phase)
    }
  end

  def prosody_pose(:prosody_interrupted, _step) do
    %{roll: 0.0, pitch: -0.05, yaw: 0.0, body_yaw: 0.0, antenna_right: 0.26, antenna_left: -0.26}
  end

  def prosody_pose(_idle, _step) do
    %{roll: 0.0, pitch: 0.0, yaw: 0.0, body_yaw: 0.0, antenna_right: 0.0, antenna_left: 0.0}
  end

  defp solve_stewart_deltas(head_pose, home) do
    if ReachyNif.initialized?() do
      with {:ok, neutral_rad} when length(neutral_rad) == 6 <-
             ReachyNif.inverse_kinematics(@neutral_pose, 0.0),
           {:ok, target_rad} when length(target_rad) == 6 <-
             ReachyNif.inverse_kinematics(head_pose, 0.0) do
        @stewart_ids
        |> Enum.zip(Enum.zip(neutral_rad, target_rad))
        |> Map.new(fn {id, {n_rad, t_rad}} ->
          ticks = round(home[id] + (t_rad - n_rad) * @ticks_per_radian) |> clamp_motor(id)
          {id, ticks}
        end)
      else
        _ -> Map.take(home, @stewart_ids)
      end
    else
      Map.take(home, @stewart_ids)
    end
  end

  defp clamp_motor(ticks, id) do
    case MotorConfig.get(id) do
      %MotorConfig{min_position: min_p, max_position: max_p} ->
        ticks |> max(min_p) |> min(max_p)

      _ ->
        ticks |> max(0) |> min(4095)
    end
  end

  @impl true
  def init(opts) do
    enabled = Keyword.get(opts, :enabled, true)

    if Process.whereis(Oira.PubSub) do
      PubSub.subscribe(Oira.PubSub, TurnCoordinator.turn_topic())
    end

    {:ok, %__MODULE__{enabled: enabled}}
  end

  @impl true
  def handle_call(:enabled?, _from, state), do: {:reply, state.enabled, state}

  @impl true
  def handle_cast(:enable, state), do: {:noreply, %{state | enabled: true}}
  def handle_cast(:disable, state), do: {:noreply, cancel_timer(%{state | enabled: false})}

  @impl true
  def handle_info({:turn_phase, %{phase: phase, prosody: prosody}}, %{enabled: true} = state) do
    state = cancel_timer(state)
    apply_prosody(prosody, 0)

    state =
      if prosody == :prosody_speaking do
        ref = Process.send_after(self(), :speaking_nod, @speaking_cadence_ms)
        %{state | phase: phase, nod_step: 1, speaking_timer: ref}
      else
        %{state | phase: phase, nod_step: 0}
      end

    {:noreply, state}
  end

  def handle_info(:speaking_nod, %{enabled: true, phase: :speaking} = state) do
    apply_prosody(:prosody_speaking, state.nod_step)
    ref = Process.send_after(self(), :speaking_nod, @speaking_cadence_ms)
    {:noreply, %{state | nod_step: state.nod_step + 1, speaking_timer: ref}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp apply_prosody(prosody, step) do
    with :allow <- Authority.check(:behavior, :express),
         true <- body_available?() do
      target = target_positions(prosody, step)
      current = Oira.Body.get_positions()

      max_delta =
        Enum.reduce(target, 0, fn {id, goal}, acc ->
          case Map.get(current, id) do
            cur when is_integer(cur) -> max(acc, abs(goal - cur))
            _ -> acc
          end
        end)

      if max_delta > 160 do
        Oira.Body.glide_to(target, min_ms: 400, max_ms: 1_400)
      else
        Oira.Body.set_positions(target)
      end
    else
      _ -> :ok
    end
  end

  defp body_available? do
    Oira.Body.armed_ready?()
  end

  defp cancel_timer(%{speaking_timer: nil} = state), do: state

  defp cancel_timer(%{speaking_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | speaking_timer: nil}
  end
end
