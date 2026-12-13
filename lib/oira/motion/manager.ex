defmodule Oira.Motion.Manager do
  @moduledoc """
  Motion manager with move queue and offset composition.

  Implements the Python MotionManager pattern with:
  - Primary move queue (plays sequentially)
  - Offset registers (speech, face, dpad - composed on top)
  - 50Hz control loop (configurable tick rate)

  ## Architecture

  The final pose is computed as:

      primary_pose
      |> FullBodyPose.compose(speech_offset)
      |> FullBodyPose.compose(face_offset)
      |> FullBodyPose.compose(dpad_offset)

  This allows concurrent systems to contribute offsets without
  conflicting with the primary animation.

  ## Usage

      # Queue a move
      Manager.queue_move(my_dance_move)

      # Set a speech offset (from SpeechWobbler)
      Manager.set_offset(:speech, speech_pose)

      # Clear offset when done
      Manager.clear_offset(:speech)

  ## Integration

  This module works alongside `Oira.Motion` (the existing coordinator).
  Use Manager for Python-style moves and offsets; use Motion for
  direct actuator control when needed.

  """

  use GenServer
  require Logger

  alias Oira.Behaviors.ConversationProsody
  alias Oira.Body
  alias Oira.Motion.{BreathingMove, FullBodyPose, Move}
  alias Oira.Telemetry.ConcurrencyProbe
  alias Phoenix.PubSub

  # Smooth 0.6s cross-fade between primary moves (matching Pollen's MOVE_BLEND_SECONDS)
  @blend_seconds 0.6

  # Hardware anti-jump slew guard: max ticks per 20ms frame (~285 deg/s).
  # Faster than any organic emotion/wobble, yet physically prevents instant
  # 100-degree full-stall steps that could brown out the Dynamixel power rail.
  @max_tick_step_per_frame 65

  defmodule State do
    @moduledoc false
    defstruct [
      # Move queue
      move_queue: :queue.new(),
      current_move: nil,
      move_start_time: nil,
      blend_from_pose: nil,

      # Offset registers (dpad glides smoothly toward dpad_target at 50 Hz)
      offsets: %{
        speech: nil,
        face: nil,
        dpad: nil
      },
      dpad_target: nil,

      # Listening quiet mode: freeze antennas & settle slowly so Dynamixels stay silent near mics
      listening: false,
      frozen_antennas: nil,
      settling: false,
      sleep_phase: :awake,

      # Timing
      tick_interval_ms: 20,
      tick_ref: nil,

      # Last commanded pose (for delta detection and smooth cross-fades)
      last_pose: nil,

      # Last hardware ticks sent (for anti-jump slew-rate limiting)
      last_sent_ticks: nil,
      slew_active: false,

      # Optional custom pose output callback (defaults to 6-DOF Stewart IK -> Body.set_positions)
      output_fn: nil,

      # Configuration
      enabled: true,
      idle_breathing: true
    ]
  end

  # =============================================================================
  # Client API
  # =============================================================================

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Toggle Pollen-style listening quiet mode: freezes antennas at their current
  calm angle so Dynamixel motor whine stays silent near the XMOS microphones.
  """
  @spec set_listening(boolean(), GenServer.server()) :: :ok
  def set_listening(listening, server \\ __MODULE__) when is_boolean(listening) do
    if server_alive?(server), do: GenServer.cast(server, {:set_listening, listening})
    :ok
  end

  @doc """
  Queues a move to be played after the current queue.

  The move must implement the `Oira.Motion.Move` behaviour.

  ## Examples

      iex> Manager.queue_move(%RecordedMove{...})
      :ok

      iex> Manager.queue_move(%BreathingMove{})
      :ok

  """
  @spec queue_move(struct(), GenServer.server()) :: :ok
  def queue_move(move, server \\ __MODULE__) do
    GenServer.cast(server, {:queue_move, move})
  end

  @doc """
  Plays a move immediately, clearing the queue.

  ## Examples

      iex> Manager.play_move(%EmotionMove{pose: happy_pose})
      :ok

  """
  @spec play_move(struct(), GenServer.server()) :: :ok
  def play_move(move, server \\ __MODULE__) do
    GenServer.cast(server, {:play_move, move})
  end

  @doc """
  Sets an offset for a named register.

  Valid registers: `:speech`, `:face`, `:dpad`

  ## Examples

      iex> Manager.set_offset(:speech, %FullBodyPose{head_pitch: 0.05})
      :ok

  """
  @spec set_offset(atom(), FullBodyPose.t(), GenServer.server()) :: :ok
  def set_offset(register, pose, server \\ __MODULE__) when register in [:speech, :face, :dpad] do
    GenServer.cast(server, {:set_offset, register, pose})
  end

  @doc """
  Clears an offset register.

  ## Examples

      iex> Manager.clear_offset(:speech)
      :ok

  """
  @spec clear_offset(atom(), GenServer.server()) :: :ok
  def clear_offset(register, server \\ __MODULE__) when register in [:speech, :face, :dpad] do
    GenServer.cast(server, {:clear_offset, register})
  end

  @doc """
  Clears all queued moves and stops the current move.
  """
  @spec clear(GenServer.server()) :: :ok
  def clear(server \\ __MODULE__) do
    GenServer.cast(server, :clear)
  end

  @doc """
  Returns the current queue depth.
  """
  @spec queue_depth(GenServer.server()) :: non_neg_integer()
  def queue_depth(server \\ __MODULE__) do
    GenServer.call(server, :queue_depth)
  end

  @doc """
  Returns whether a move is currently playing.
  """
  @spec playing?(GenServer.server()) :: boolean()
  def playing?(server \\ __MODULE__) do
    GenServer.call(server, :playing?)
  end

  @doc """
  Enables or disables motion output.

  When disabled, moves still play but no commands are sent to actuators.
  Useful for testing or pausing robot motion.
  """
  @spec set_enabled(boolean(), GenServer.server()) :: :ok
  def set_enabled(enabled, server \\ __MODULE__) do
    GenServer.cast(server, {:set_enabled, enabled})
  end

  @doc """
  Returns the current computed pose (primary + offsets).
  """
  @spec current_pose(GenServer.server()) :: FullBodyPose.t()
  def current_pose(server \\ __MODULE__) do
    GenServer.call(server, :current_pose)
  end

  defp server_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp server_alive?(name), do: Process.whereis(name) != nil

  # =============================================================================
  # Server Implementation
  # =============================================================================

  @impl true
  def init(opts) do
    tick_interval = Keyword.get(opts, :tick_interval_ms, 20)
    enabled = Keyword.get(opts, :enabled, true)
    output_fn = Keyword.get(opts, :output_fn)
    idle_breathing = Keyword.get(opts, :idle_breathing, is_nil(output_fn))

    if idle_breathing and Process.whereis(Oira.PubSub) do
      PubSub.subscribe(Oira.PubSub, "body:state")
    end

    state = %State{
      tick_interval_ms: tick_interval,
      enabled: enabled,
      idle_breathing: idle_breathing,
      output_fn: output_fn,
      last_pose: FullBodyPose.neutral(),
      sleep_phase: initial_sleep_phase()
    }

    # Start the tick loop
    tick_ref = Process.send_after(self(), :tick, tick_interval)
    if idle_breathing, do: Process.send_after(self(), :maybe_start_breathing, 1_000)

    Logger.info("[Motion.Manager] Started with #{tick_interval}ms tick interval (50Hz layered 6-DOF IK)")

    {:ok, %{state | tick_ref: tick_ref}}
  end

  @impl true
  def handle_cast({:set_listening, true}, state) do
    antennas =
      case state.last_pose do
        %FullBodyPose{antenna_left: l, antenna_right: r} -> {l, r}
        _ -> {0.0, 0.0}
      end

    {:noreply, %{state | listening: true, frozen_antennas: antennas}}
  end

  def handle_cast({:set_listening, false}, state) do
    {:noreply, %{state | listening: false, frozen_antennas: nil}}
  end

  def handle_cast({:queue_move, move}, state) do
    new_queue = :queue.in(move, state.move_queue)
    new_state = maybe_start_next_move(%{state | move_queue: new_queue})
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:play_move, move}, state) do
    # Clear queue and smoothly cross-fade from last_pose into the new move
    new_state = %{
      state
      | move_queue: :queue.new(),
        current_move: move,
        move_start_time: System.monotonic_time(:millisecond),
        blend_from_pose: state.last_pose || FullBodyPose.neutral(),
        settling: false
    }

    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:set_offset, :dpad, pose}, state) do
    # Smoothly glide dpad from current offset toward target at 50 Hz (iseeyou feel)
    current = state.offsets.dpad || FullBodyPose.neutral()
    new_offsets = Map.put(state.offsets, :dpad, current)
    {:noreply, %{state | offsets: new_offsets, dpad_target: pose, settling: false}}
  end

  def handle_cast({:set_offset, register, pose}, state) do
    new_offsets = Map.put(state.offsets, register, pose)
    {:noreply, %{state | offsets: new_offsets, settling: false}}
  end

  @impl true
  def handle_cast({:clear_offset, :dpad}, state) do
    # Glide smoothly back to neutral instead of snapping
    {:noreply, %{state | dpad_target: nil}}
  end

  def handle_cast({:clear_offset, register}, state) do
    new_offsets = Map.put(state.offsets, register, nil)
    no_offsets? = not has_offsets?(new_offsets) and is_nil(state.dpad_target)

    next_state =
      if state.current_move == nil and no_offsets? and state.idle_breathing and awake_and_armed?(state) do
        start_idle_breathing_move(%{state | offsets: new_offsets, settling: false})
      else
        %{state | offsets: new_offsets, settling: state.current_move == nil and no_offsets?}
      end

    {:noreply, next_state}
  end

  @impl true
  def handle_cast(:clear, state) do
    new_state = %{
      state
      | move_queue: :queue.new(),
        current_move: nil,
        move_start_time: nil,
        blend_from_pose: nil,
        settling: false,
        dpad_target: nil,
        offsets: %{speech: nil, face: nil, dpad: nil}
    }

    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:set_enabled, enabled}, state) do
    {:noreply, %{state | enabled: enabled}}
  end

  @impl true
  def handle_call(:queue_depth, _from, state) do
    {:reply, :queue.len(state.move_queue), state}
  end

  @impl true
  def handle_call(:playing?, _from, state) do
    {:reply, state.current_move != nil, state}
  end

  @impl true
  def handle_call(:current_pose, _from, state) do
    pose = compute_pose(state)
    {:reply, pose, state}
  end

  @impl true
  def handle_info(:tick, state) do
    ConcurrencyProbe.record_motion_tick()

    # Schedule next tick
    tick_ref = Process.send_after(self(), :tick, state.tick_interval_ms)
    state = %{state | tick_ref: tick_ref}

    # Check if current move is complete
    state = check_move_completion(state)

    # Advance smooth 50 Hz dpad glide (Look & Move Around)
    state = step_dpad_glide(state)

    if active?(state) do
      pose = compute_pose(state)
      state = apply_pose(pose, state)

      state =
        if state.current_move == nil and not has_offsets?(state.offsets) and is_nil(state.dpad_target) and
             not should_update?(pose, FullBodyPose.neutral()) do
          if state.idle_breathing and awake_and_armed?(state) do
            start_idle_breathing_move(%{state | settling: false, last_pose: FullBodyPose.neutral()})
          else
            %{state | settling: false, last_pose: FullBodyPose.neutral()}
          end
        else
          state
        end

      {:noreply, state}
    else
      # Completely quiescent: zero bus writes, never fights sleep/breathing/playground
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:maybe_start_breathing, state) do
    {:noreply, maybe_start_idle_breathing(state)}
  end

  def handle_info({:sleep_phase, :awake, _lang}, state) do
    next = %{state | sleep_phase: :awake, listening: false, frozen_antennas: nil}
    {:noreply, maybe_start_idle_breathing(next)}
  end

  def handle_info({:sleep_phase, phase, _lang}, state)
      when phase in [:falling_asleep, :sleeping, :waking] do
    {:noreply, clear_for_rest(%{state | sleep_phase: phase})}
  end

  def handle_info({:body, :armed}, state) do
    {:noreply, maybe_start_idle_breathing(state)}
  end

  def handle_info({:body, :disarmed}, state) do
    {:noreply, clear_for_rest(state)}
  end

  def handle_info({:sleep_phase, _other, _lang}, state), do: {:noreply, state}
  def handle_info({:body, _other}, state), do: {:noreply, state}
  def handle_info({:body, _other, _detail}, state), do: {:noreply, state}
  def handle_info({:drive_fault, _reason}, state), do: {:noreply, clear_for_rest(state)}

  @impl true
  def handle_info(msg, state) do
    Logger.warning("[Motion.Manager] Unexpected message: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  defp maybe_start_next_move(%{current_move: nil} = state) do
    case :queue.out(state.move_queue) do
      {{:value, move}, remaining} ->
        %{
          state
          | move_queue: remaining,
            current_move: move,
            move_start_time: System.monotonic_time(:millisecond),
            blend_from_pose: state.last_pose || FullBodyPose.neutral(),
            settling: false
        }

      {:empty, _} ->
        state
    end
  end

  defp maybe_start_next_move(state), do: state

  defp check_move_completion(%{current_move: nil} = state), do: state

  defp check_move_completion(state) do
    elapsed_seconds = elapsed_time(state)
    duration = Move.duration(state.current_move)

    if Move.complete?(state.current_move, elapsed_seconds) or
         (is_number(duration) and elapsed_seconds >= duration) do
      # Move complete, start next or gently settle to neutral
      new_state = %{state | current_move: nil, move_start_time: nil, blend_from_pose: nil}
      started = maybe_start_next_move(new_state)

      if started.current_move == nil and not has_offsets?(started.offsets) do
        if started.idle_breathing and awake_and_armed?(started) do
          start_idle_breathing_move(started)
        else
          %{started | settling: true}
        end
      else
        started
      end
    else
      state
    end
  end

  defp active?(state) do
    state.current_move != nil or has_offsets?(state.offsets) or state.dpad_target != nil or
      state.settling or state.slew_active
  end

  defp step_dpad_glide(%{dpad_target: nil, offsets: %{dpad: nil}} = state), do: state

  defp step_dpad_glide(%{dpad_target: nil, offsets: %{dpad: cur}} = state) do
    neutral = FullBodyPose.neutral()

    if should_update?(cur, neutral) do
      next = FullBodyPose.interpolate(cur, neutral, 0.22)
      %{state | offsets: Map.put(state.offsets, :dpad, next)}
    else
      cleared = %{state | offsets: Map.put(state.offsets, :dpad, nil)}

      if cleared.current_move == nil and not has_offsets?(cleared.offsets) and
           cleared.idle_breathing and awake_and_armed?(cleared) do
        start_idle_breathing_move(cleared)
      else
        cleared
      end
    end
  end

  defp step_dpad_glide(%{dpad_target: target, offsets: %{dpad: cur}} = state) do
    base = cur || FullBodyPose.neutral()

    next =
      if should_update?(base, target) do
        FullBodyPose.interpolate(base, target, 0.22)
      else
        target
      end

    %{state | offsets: Map.put(state.offsets, :dpad, next)}
  end

  defp has_offsets?(offsets) do
    Enum.any?(Map.values(offsets), &(&1 != nil))
  end

  defp elapsed_time(%{move_start_time: nil}), do: 0.0

  defp elapsed_time(%{move_start_time: start_time}) do
    now = System.monotonic_time(:millisecond)
    (now - start_time) / 1000.0
  end

  defp compute_pose(state) do
    # Get primary pose (with smooth 0.6s minjerk cross-fade at move start)
    primary = get_primary_pose(state)

    # Compose additive offsets (speech wobble, face tracking, dpad)
    composed =
      primary
      |> compose_offset(state.offsets.speech)
      |> compose_offset(state.offsets.face)
      |> compose_offset(state.offsets.dpad)

    # Quiet listening mode: freeze antennas so Dynamixel whine stays silent near XMOS mics
    case {state.listening, state.frozen_antennas} do
      {true, {left, right}} ->
        %{composed | antenna_left: left, antenna_right: right}

      _ ->
        composed
    end
  end

  # last_pose already includes additive offsets. Feeding it back while an
  # offset is held multiplies a fixed gaze each tick until it hits a limit.
  defp get_primary_pose(%{current_move: nil, settling: false}), do: FullBodyPose.neutral()

  defp get_primary_pose(%{current_move: nil, last_pose: %FullBodyPose{} = last}) do
    # Gently settle toward neutral without abrupt jumps (Pollen SettleMove principle)
    FullBodyPose.interpolate(last, FullBodyPose.neutral(), 0.06)
  end

  defp get_primary_pose(%{current_move: nil}), do: FullBodyPose.neutral()

  defp get_primary_pose(state) do
    t = elapsed_time(state)
    target = Move.evaluate(state.current_move, t)

    if state.blend_from_pose != nil and t < @blend_seconds do
      u = max(min(t / @blend_seconds, 1.0), 0.0)
      smooth = u * u * u * (10.0 + u * (-15.0 + 6.0 * u))
      FullBodyPose.interpolate(state.blend_from_pose, target, smooth)
    else
      target
    end
  end

  defp compose_offset(pose, nil), do: pose
  defp compose_offset(pose, offset), do: FullBodyPose.compose(pose, offset)

  defp apply_pose(pose, %{enabled: false} = state) do
    %{state | last_pose: pose}
  end

  defp apply_pose(pose, state) do
    # Send commands whenever the pose changed OR we are still slewing smoothly
    # from a distant physical pose toward the target without slamming motors.
    if should_update?(pose, state.last_pose) or state.slew_active do
      case send_pose_commands(pose, state.output_fn, state.last_sent_ticks) do
        {:ok, sent_ticks, slewing?} ->
          %{state | last_pose: pose, last_sent_ticks: sent_ticks, slew_active: slewing?}

        :ok ->
          %{state | last_pose: pose, slew_active: false}
      end
    else
      %{state | last_pose: pose}
    end
  end

  defp should_update?(new_pose, old_pose) do
    # Check if any field has changed by more than threshold
    threshold = 0.001

    fields = [
      :head_x,
      :head_y,
      :head_z,
      :head_roll,
      :head_pitch,
      :head_yaw,
      :antenna_left,
      :antenna_right,
      :body_yaw
    ]

    Enum.any?(fields, fn field ->
      new_val = Map.get(new_pose, field)
      old_val = Map.get(old_pose, field)
      abs(new_val - old_val) > threshold
    end)
  end

  defp send_pose_commands(pose, output_fn, _last_sent_ticks) when is_function(output_fn, 1) do
    output_fn.(pose)
    :ok
  end

  defp send_pose_commands(%FullBodyPose{} = pose, _output_fn, last_sent_ticks) do
    if Body.armed_ready?() do
      # Clamp physical ranges safely to Pollen mechanical limits before 6-DOF Stewart IK
      target_ticks =
        ConversationProsody.pose_to_positions(%{
          x: clamp(pose.head_x, -0.02, 0.02),
          y: clamp(pose.head_y, -0.02, 0.02),
          z: clamp(pose.head_z, -0.02, 0.02),
          roll: clamp(pose.head_roll, -0.45, 0.45),
          pitch: clamp(pose.head_pitch, -0.45, 0.45),
          yaw: clamp(pose.head_yaw, -0.75, 0.75),
          body_yaw: clamp(pose.body_yaw, -1.5, 1.5),
          antenna_left: clamp(pose.antenna_left, -0.75, 0.75),
          antenna_right: clamp(pose.antenna_right, -0.75, 0.75)
        })

      baseline =
        case last_sent_ticks do
          %{} = prev when map_size(prev) > 0 -> prev
          _ -> Body.get_positions()
        end

      {clamped_ticks, slewing?} = slew_limit_ticks(target_ticks, baseline)
      Body.set_positions(clamped_ticks)
      {:ok, clamped_ticks, slewing?}
    else
      :ok
    end
  end

  @doc false
  def slew_limit_ticks(target_ticks, baseline, max_step \\ @max_tick_step_per_frame)

  def slew_limit_ticks(target_ticks, baseline, max_step)
      when is_map(target_ticks) and is_map(baseline) and map_size(baseline) > 0 do
    Enum.reduce(target_ticks, {%{}, false}, fn {id, goal}, {acc, slewing?} ->
      case Map.get(baseline, id) do
        prev when is_integer(prev) ->
          delta = goal - prev

          cond do
            delta > max_step ->
              {Map.put(acc, id, prev + max_step), true}

            delta < -max_step ->
              {Map.put(acc, id, prev - max_step), true}

            true ->
              {Map.put(acc, id, goal), slewing?}
          end

        _ ->
          {Map.put(acc, id, goal), slewing?}
      end
    end)
  end

  def slew_limit_ticks(target_ticks, _baseline, _max_step), do: {target_ticks, false}

  defp clamp(val, lo, hi) when is_number(val), do: val |> max(lo) |> min(hi)
  defp clamp(_, lo, _), do: lo

  defp maybe_start_idle_breathing(%{idle_breathing: true, current_move: nil} = state) do
    if awake_and_armed?(state), do: start_idle_breathing_move(state), else: state
  end

  defp maybe_start_idle_breathing(state), do: state

  defp start_idle_breathing_move(state) do
    from_pose = state.last_pose || FullBodyPose.neutral()

    move =
      BreathingMove.new(
        start_pose: from_pose,
        interpolation_duration: 1.0,
        breathing_z_amplitude: 0.005,
        breathing_frequency: 0.14,
        antenna_sway_amplitude: 0.22,
        antenna_frequency: 0.35
      )

    %{
      state
      | current_move: move,
        move_start_time: System.monotonic_time(:millisecond),
        blend_from_pose: from_pose,
        settling: false
    }
  end

  defp clear_for_rest(state) do
    %{
      state
      | move_queue: :queue.new(),
        current_move: nil,
        move_start_time: nil,
        blend_from_pose: nil,
        last_pose: FullBodyPose.neutral(),
        last_sent_ticks: nil,
        slew_active: false,
        settling: false,
        listening: false,
        frozen_antennas: nil,
        dpad_target: nil,
        offsets: %{speech: nil, face: nil, dpad: nil}
    }
  end

  defp awake_and_armed?(%{sleep_phase: :awake}) do
    Body.armed_ready?()
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp awake_and_armed?(_state), do: false

  defp initial_sleep_phase do
    case Oira.Sleep.phase() do
      phase when phase in [:awake, :falling_asleep, :sleeping, :waking] -> phase
      _ -> :awake
    end
  rescue
    _ -> :awake
  catch
    _, _ -> :awake
  end
end
