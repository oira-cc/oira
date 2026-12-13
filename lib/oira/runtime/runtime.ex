defmodule Oira.Runtime do
  @moduledoc """
  State machine for robot control.

  ## States

  - `:disarmed` - Motors disabled, safe state
  - `:armed` - Motors enabled, ready for commands
  - `:executing` - Command in progress

  ## State Transitions

      :disarmed ──arm()──→ :armed ──execute()──→ :executing
           ↑                  ↑                      │
           └──────────disarm()──────────────────────┘

  ## Usage

      {:ok, _} = Runtime.start_link()

      :ok = Runtime.arm()
      :ok = Runtime.execute(Move, %{motor_id: 17, delta: 300})
      :ok = Runtime.disarm()

  ## Jose Valim Patterns

  - Minimal GenServer state (just coordination)
  - Commands execute in Task (async, cancellable)
  - Clean state transitions with pattern matching
  """
  use GenServer
  require Logger

  alias Oira.Motor.{Actuator, Config, Controller}
  alias Oira.Sleep

  defstruct [
    :state,
    :current_command,
    :task_ref,
    :step,
    :timer,
    :detector,
    :bus_monitor,
    drive_fault_streak: 0,
    phase: :awake,
    lang: "en"
  ]

  # States
  @disarmed :disarmed
  @armed :armed
  @executing :executing

  # ============================================================================
  # Client API
  # ============================================================================

  @doc "Start the runtime"
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Arm the robot - enable all motors"
  @spec arm() :: :ok | {:error, term()}
  def arm do
    GenServer.call(__MODULE__, :arm)
  end

  @doc "Disarm the robot - disable all motors, cancel current command"
  @spec disarm() :: :ok | {:error, term()}
  def disarm do
    GenServer.call(__MODULE__, :disarm)
  end

  @doc "Execute a command (must be armed)"
  @spec execute(module(), map()) :: :ok | {:error, term()}
  def execute(command, args) do
    GenServer.call(__MODULE__, {:execute, command, args})
  end

  @doc "Get current state"
  @spec state() :: :disarmed | :armed | :executing
  def state do
    GenServer.call(__MODULE__, :get_state)
  end

  @doc "Check if armed"
  @spec armed?() :: boolean()
  def armed? do
    state() in [@armed, @executing]
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    Logger.info("[Runtime] Started in :disarmed state")
    neutral =
      case Sleep.targets(:wake) do
        {:ok, [{ticks, _} | _]} -> ticks
        _ -> Oira.Config.HomePositions.all()
      end

    Sleep.remember_neutral(neutral)
    Process.send_after(self(), :verify_drive, 5_000)
    monitor = if Controller.alive?(), do: Process.monitor(Controller)
    {:ok, %__MODULE__{state: @disarmed, bus_monitor: monitor}}
  end

  @impl true
  def handle_call(:sleep_phase, _, s), do: {:reply, s.phase, s}

  def handle_call({:sleep, lang}, _, %{phase: :awake, state: @armed} = s) do
    with :ok <- Controller.check_drive(:enabled),
         {:ok, steps} <- Sleep.targets(:sleep),
         :ok <- reserve(true),
         {:ok, from} <- Sleep.present() do
      Oira.Motion.Manager.clear()
      {:reply, :ok, begin_motion(%{s | lang: lang}, :falling_asleep, from, steps)}
    else
      {:error, _} = error ->
        reserve(false)
        {:reply, error, s}
    end
  end

  def handle_call({:sleep, _}, _, s), do: {:reply, {:error, :not_ready}, s}

  def handle_call(:wake, _, %{phase: :sleeping} = s) do
    {result, s} = wake(s)
    {:reply, result, s}
  end

  def handle_call(:wake, _, s), do: {:reply, {:error, :not_sleeping}, s}

  # Explicit human-initiated Wake Up: smoothly lifts from actual physical
  # encoder pose to awake neutral whether recovering from :sleeping or from a
  # cold-boot / disarmed slumped rest pose (matching Pollen wake_up safety).
  def handle_call(:wake_up, _, %{state: @disarmed, phase: phase} = s)
      when phase in [:sleeping, :awake] do
    {result, s} = wake(s)
    {:reply, result, s}
  end

  def handle_call(:wake_up, _, %{state: @armed} = s), do: {:reply, {:error, :already_armed}, s}
  def handle_call(:wake_up, _, s), do: {:reply, {:error, :sleep_in_progress}, s}

  def handle_call(:arm, _, %{phase: phase} = s) when phase != :awake,
    do: {:reply, {:error, :sleep_in_progress}, s}

  def handle_call(:arm, _from, %{state: @disarmed} = s) do
    case enable_all_motors() do
      :ok -> {:reply, :ok, %{s | state: @armed}}
      error -> {:reply, error, s}
    end
  end

  def handle_call(:arm, _from, s) do
    {:reply, {:error, :already_armed}, s}
  end

  # Disarm: any → disarmed
  @impl true
  def handle_call(:disarm, _from, s) do
    # Cancel current command if executing
    if s.task_ref do
      Task.shutdown(s.task_ref, :brutal_kill)
      Logger.info("[Runtime] Cancelled executing command")
    end

    result = disable_all_motors()
    {:reply, result, reset(%{s | state: @disarmed, current_command: nil, task_ref: nil})}
  end

  def handle_call({:execute, _, _}, _, %{phase: phase} = s) when phase != :awake,
    do: {:reply, {:error, :sleep_in_progress}, s}

  # Execute: armed → executing
  @impl true
  def handle_call({:execute, command, args}, _from, %{state: @armed} = s) do
    # Validate if command supports it
    validation =
      if function_exported?(command, :validate, 1) do
        command.validate(args)
      else
        :ok
      end

    case validation do
      :ok ->
        # Execute in Task for async cancellation support
        task = Task.Supervisor.async_nolink(Oira.IOTasks, fn -> command.execute(args) end)
        Logger.info("[Runtime] Executing #{inspect(command)}")

        {:reply, :ok, %{s | state: @executing, current_command: command, task_ref: task}}

      {:error, reason} ->
        {:reply, {:error, {:validation_failed, reason}}, s}
    end
  end

  def handle_call({:execute, _, _}, _from, %{state: @disarmed} = s) do
    {:reply, {:error, :not_armed}, s}
  end

  def handle_call({:execute, _, _}, _from, %{state: @executing} = s) do
    {:reply, {:error, :already_executing}, s}
  end

  # Get state
  @impl true
  def handle_call(:get_state, _from, s) do
    {:reply, s.state, s}
  end

  @impl true
  def handle_info(:verify_drive, s) do
    Process.send_after(self(), :verify_drive, 5_000)

    if s.state in [@armed, @executing] and s.phase == :awake do
      case Controller.check_drive(:enabled) do
        :ok ->
          {:noreply, %{s | drive_fault_streak: 0}}

        {:error, reason} when reason in [:timeout, :incomplete_packet] and s.drive_fault_streak < 1 ->
          Logger.warning("[Runtime] Transient drive poll error (#{inspect(reason)}); rechecking before disarm")
          {:noreply, %{s | drive_fault_streak: s.drive_fault_streak + 1}}

        {:error, reason} ->
          if s.task_ref, do: Task.shutdown(s.task_ref, :brutal_kill)
          release = disable_all_motors()
          Logger.error("Motor fault: #{inspect(reason)}, torque-off: #{inspect(release)}")
          s = reset(%{s | state: @disarmed, task_ref: nil, current_command: nil, drive_fault_streak: 0})
          Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:body, :disarmed})
          Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:drive_fault, reason})
          {:noreply, s}
      end
    else
      {:noreply, %{s | drive_fault_streak: 0}}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{bus_monitor: ref} = s) do
    {:stop, {:controller_lost, reason}, s}
  end

  def handle_info(
        {:timeout, timer, :frame},
        %{timer: timer, step: {from, target, start, ms, rest}} = s
      ) do
    t = min(1.0, (now() - start) / ms)

    case Controller.write_positions(Sleep.frame(from, target, t)) do
      :ok when t < 1.0 -> {:noreply, schedule(s, :frame, 20)}
      :ok when rest != [] -> {:noreply, move(s, target, rest)}
      :ok -> {:noreply, schedule(s, :settle, 160)}
      {:error, reason} -> {:noreply, abort_motion(s, reason)}
    end
  end

  def handle_info(
        {:timeout, timer, :settle},
        %{timer: timer, step: {_, target, start, ms, _}} = s
      ) do
    reached =
      case Sleep.present() do
        {:ok, actual} -> Enum.all?(target, fn {id, p} -> abs(actual[id] - p) <= 110 end)
        _ -> false
      end

    cond do
      reached -> {:noreply, finish_motion(s)}
      now() - start < ms + 1000 -> {:noreply, schedule(s, :settle, 100)}
      true -> {:noreply, abort_motion(s, :pose_not_reached)}
    end
  end

  def handle_info({:timeout, timer, :poll}, %{timer: timer, phase: :sleeping} = s) do
    {pressed, detector} = Sleep.touch(s.detector)
    s = %{s | detector: detector}

    if pressed do
      {_, next} = wake(s)
      {:noreply, next}
    else
      {:noreply, schedule(s, :poll, 200)}
    end
  end

  def handle_info({:timeout, _, _}, s), do: {:noreply, s}

  # Task completed
  @impl true
  def handle_info({ref, result}, %{task_ref: %Task{ref: ref}} = s) do
    Process.demonitor(ref, [:flush])
    Logger.info("[Runtime] Command completed: #{inspect(result)}")
    {:noreply, %{s | state: @armed, current_command: nil, task_ref: nil}}
  end

  # Task crashed
  def handle_info({:DOWN, ref, :process, _, reason}, %{task_ref: %Task{ref: ref}} = s) do
    Logger.error("[Runtime] Command crashed: #{inspect(reason)}")
    {:noreply, %{s | state: @armed, current_command: nil, task_ref: nil}}
  end

  def handle_info(msg, s) do
    Logger.warning("[Runtime] Unexpected message: #{inspect(msg)}")
    {:noreply, s}
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp reserve(flag), do: GenServer.call(Controller, {:reserve, flag})
  defp now, do: System.monotonic_time(:millisecond)

  defp schedule(s, event, delay) do
    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | timer: :erlang.start_timer(delay, self(), event)}
  end

  defp begin_motion(s, phase, from, steps) do
    s |> publish(phase) |> move(from, steps)
  end

  defp move(s, from, [{target, ms} | rest]) do
    schedule(%{s | step: {from, target, now(), ms, rest}}, :frame, 20)
  end

  defp wake(s) do
    # Acquire bus reservation FIRST so Motion.Manager cannot send a jump frame
    # while enabling torque or smoothly lifting from a slumped/sleeping pose.
    # Pin all nine goals to fresh encoder readings *before* enabling any torque.
    with :ok <- reserve(true),
         :ok <- Controller.check_drive(),
         {:ok, steps} <- Sleep.targets(:wake),
         {:ok, from} <- Sleep.present(),
         :ok <- Controller.write_positions(from),
         :ok <- each_motor(&Controller.enable_torque/1) do
      {:ok, begin_motion(%{s | state: @armed}, :waking, from, steps)}
    else
      {:error, reason} = error -> {error, abort_motion(s, reason)}
    end
  end

  defp finish_motion(%{phase: :falling_asleep} = s) do
    case disable_all_motors() do
      :ok ->
        %{s | state: @disarmed, step: nil, detector: %Oira.AntennaTouchDetector{}}
        |> publish(:sleeping)
        |> schedule(:poll, 400)

      {:error, reason} ->
        abort_motion(s, reason)
    end
  end

  defp finish_motion(s) do
    {_, neutral, _, _, []} = s.step
    Sleep.remember_neutral(neutral)
    publish(s, :greeting)
    reset(s)
  end

  defp abort_motion(s, reason) do
    result = disable_all_motors()
    Logger.error("Sleep cycle aborted: #{inspect(reason)}, torque-off: #{inspect(result)}")
    s = publish(%{s | state: @disarmed}, :failed)
    reset(s)
  end

  defp reset(%{phase: :awake} = s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    if Controller.alive?(), do: _ = reserve(false)
    %{s | step: nil, timer: nil, detector: nil}
  end

  defp reset(s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    if Controller.alive?(), do: :ok = reserve(false)
    publish(%{s | step: nil, timer: nil, detector: nil}, :awake)
  end

  defp publish(s, phase) do
    Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:sleep_phase, phase, s.lang})
    Phoenix.PubSub.broadcast(Oira.PubSub, "body:state", {:body, s.state})
    %{s | phase: phase}
  end

  defp enable_all_motors do
    with :ok <- Controller.check_drive(), do: enable_checked_motors()
  end

  defp enable_checked_motors do
    case each_motor(&Actuator.enable/1) do
      :ok ->
        :ok

      error ->
        disable_all_motors()
        error
    end
  end

  defp disable_all_motors do
    each_motor(
      fn id ->
        if Actuator.exists?(id), do: Actuator.disable(id), else: Controller.disable_torque(id)
      end,
      :all
    )
  end

  defp each_motor(fun, mode \\ :halt) do
    Enum.reduce_while(Config.all_ids(), :ok, fn id, result ->
      outcome =
        try do
          fun.(id)
        catch
          :exit, {:noproc, _} -> {:error, :unavailable}
          :exit, {:timeout, _} -> {:error, :timeout}
        end

      case outcome do
        :ok ->
          {:cont, result}

        {:error, reason} ->
          Logger.error("Motor #{id} failed: #{inspect(reason)}")
          {if(mode == :all, do: :cont, else: :halt), {:error, {:motor, id, reason}}}
      end
    end)
  end
end
