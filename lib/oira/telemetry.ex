defmodule Oira.Telemetry do
  @moduledoc """
  Telemetry instrumentation for Oira.

  ## Phase 4 Architecture

  Provides timing and observability for:
  - Motor movements
  - Command execution
  - Behavior execution
  - IK computation
  - Motion coordination

  ## Events

  All events follow the pattern `[:oira, <subsystem>, <action>, <stage>]`:

  - `[:oira, :motor, :move, :start/:stop]` - Motor movement timing
  - `[:oira, :command, :execute, :start/:stop]` - Command execution
  - `[:oira, :behavior, :execute, :start/:stop]` - Behavior execution
  - `[:oira, :ik, :solve, :start/:stop]` - IK computation
  - `[:oira, :motion, :move, :start/:stop]` - Motion coordination
  - `[:oira, :diagnostic, :check, :complete]` - Diagnostic events

  ## Usage

      require Oira.Telemetry

      Oira.Telemetry.span [:oira, :ik, :solve], %{solver: :pollen} do
        PollenSolver.solve(pose)
      end

  ## Attaching Handlers

      Oira.Telemetry.attach_default_handlers()
  """

  require Logger

  # ============================================================================
  # Supervisor Integration
  # ============================================================================

  @doc """
  Child specification for supervision tree.
  """
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5000
    }
  end

  @doc """
  Start telemetry and attach default handlers.

  This is called by the supervisor to initialize telemetry.
  """
  def start_link(_opts \\ []) do
    # Attach handlers on startup
    attach_default_handlers()
    # Return :ignore since this is a one-time setup, not a running process
    :ignore
  end

  # ============================================================================
  # Span Macro
  # ============================================================================

  @doc """
  Execute a block with telemetry instrumentation.

  Emits :start event before execution and :stop event after.
  If an exception occurs, emits :exception event.

  ## Parameters

  - `event` - Event name prefix (e.g., `[:oira, :ik, :solve]`)
  - `metadata` - Metadata map to include in events
  - `block` - Code to execute

  ## Example

      Oira.Telemetry.span [:oira, :motor, :move], %{motor_id: 11} do
        Actuator.move_absolute(11, 2048)
      end
  """
  defmacro span(event, metadata, do: block) do
    quote do
      start_time = System.monotonic_time()
      start_metadata = Map.put(unquote(metadata), :system_time, System.system_time())

      :telemetry.execute(
        unquote(event) ++ [:start],
        %{system_time: System.system_time()},
        start_metadata
      )

      try do
        result = unquote(block)

        duration = System.monotonic_time() - start_time

        :telemetry.execute(
          unquote(event) ++ [:stop],
          %{duration: duration},
          Map.put(unquote(metadata), :result, :ok)
        )

        result
      rescue
        e ->
          duration = System.monotonic_time() - start_time

          :telemetry.execute(
            unquote(event) ++ [:exception],
            %{duration: duration},
            Map.merge(unquote(metadata), %{kind: :error, reason: e})
          )

          reraise e, __STACKTRACE__
      end
    end
  end

  @doc """
  Emit a telemetry event.

  Convenience wrapper around `:telemetry.execute/3`.
  """
  @spec emit(list(), map(), map()) :: :ok
  def emit(event, measurements \\ %{}, metadata \\ %{}) do
    :telemetry.execute(event, measurements, metadata)
    :ok
  end

  @doc """
  Emit motor position event.
  """
  @spec motor_position(non_neg_integer(), integer()) :: :ok
  def motor_position(motor_id, position) do
    emit(
      [:oira, :motor, :position],
      %{value: position},
      %{motor_id: motor_id}
    )
  end

  @doc """
  Emit motor temperature event.
  """
  @spec motor_temperature(non_neg_integer(), float()) :: :ok
  def motor_temperature(motor_id, temperature) do
    emit(
      [:oira, :motor, :temperature],
      %{value: temperature},
      %{motor_id: motor_id}
    )
  end

  @doc """
  Emit IK solve timing event.
  """
  @spec ik_solve(atom(), integer(), map()) :: :ok
  def ik_solve(solver, duration_us, metadata \\ %{}) do
    emit(
      [:oira, :ik, :solve, :stop],
      %{duration_us: duration_us},
      Map.put(metadata, :solver, solver)
    )
  end

  @doc """
  Attach default telemetry handlers for logging.
  """
  @spec attach_default_handlers() :: :ok
  def attach_default_handlers do
    events = [
      [:oira, :motor, :move, :stop],
      [:oira, :command, :execute, :stop],
      [:oira, :behavior, :execute, :stop],
      [:oira, :ik, :solve, :stop],
      [:oira, :motion, :move, :stop],
      [:oira, :diagnostic, :check, :complete]
    ]

    :telemetry.attach_many(
      "oira-default-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    )

    Logger.info("[Telemetry] Attached default handlers")
    :ok
  end

  @doc """
  Detach default handlers.
  """
  @spec detach_default_handlers() :: :ok | {:error, :not_found}
  def detach_default_handlers do
    :telemetry.detach("oira-default-handler")
  end

  # ============================================================================
  # Event Handlers
  # ============================================================================

  @doc false
  def handle_event([:oira, :motor, :move, :stop], %{duration: duration}, metadata, _config) do
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)
    motor_id = Map.get(metadata, :motor_id, "?")
    Logger.debug("[Telemetry] Motor #{motor_id} move: #{duration_ms}ms")
  end

  def handle_event([:oira, :command, :execute, :stop], %{duration: duration}, metadata, _config) do
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)
    command = Map.get(metadata, :command, "?")
    Logger.info("[Telemetry] Command #{inspect(command)}: #{duration_ms}ms")
  end

  def handle_event(
        [:oira, :behavior, :execute, :stop],
        %{duration: duration},
        metadata,
        _config
      ) do
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)
    behavior = Map.get(metadata, :behavior, "?")
    Logger.info("[Telemetry] Behavior #{behavior}: #{duration_ms}ms")
  end

  def handle_event([:oira, :ik, :solve, :stop], measurements, metadata, _config) do
    duration_us =
      case measurements do
        %{duration_us: us} -> us
        %{duration: native} -> System.convert_time_unit(native, :native, :microsecond)
        _ -> 0
      end

    solver = Map.get(metadata, :solver, :unknown)
    Logger.debug("[Telemetry] IK #{solver}: #{duration_us}μs")
  end

  def handle_event([:oira, :motion, :move, :stop], %{duration: duration}, metadata, _config) do
    duration_ms = System.convert_time_unit(duration, :native, :millisecond)
    type = Map.get(metadata, :type, :unknown)
    Logger.info("[Telemetry] Motion #{type}: #{duration_ms}ms")
  end

  def handle_event([:oira, :diagnostic, :check, :complete], _measurements, metadata, _config) do
    status = Map.get(metadata, :status, :unknown)
    Logger.info("[Telemetry] Diagnostic: #{status}")
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok
end
