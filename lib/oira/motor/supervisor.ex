defmodule Oira.Motor.Supervisor do
  @moduledoc """
  Supervises Controller and all Actuators.

  ## BB Reference

  Follows the BeamBots (BB) topology-mirrored supervision pattern.

  ## Supervision Strategy

  - `:rest_for_one` rebuilds dependent actuators after a controller restart
  - Controller is started first (actuators depend on it)
  - Registry for actuator process lookup by motor ID
  - DynamicSupervisor for actuators (can add/remove at runtime)

  ## Startup Sequence

  1. ETS StateTable initialized
  2. Registry started (for actuator lookup)
  3. Controller started (owns bus)
  4. DynamicSupervisor started (for actuators)
  5. `start_actuators/0` called to spawn all 9 actuators
  """
  use Supervisor

  alias Oira.Motor.{Controller, Actuator, Config, StateTable}

  @doc """
  Start the Motor supervision tree.

  ## Options

  - `:port` - Serial port for DynamixelBus (default: "/dev/ttyAMA3")
  - `:start_actuators` - Whether to start actuators immediately (default: true)
  """
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    port = Keyword.get(opts, :port, "/dev/ttyAMA3")
    start_actuators = Keyword.get(opts, :start_actuators, true)

    # Initialize ETS state table
    StateTable.init()

    children = [
      # Registry for actuator lookup by motor ID
      {Registry, keys: :unique, name: Oira.Motor.Registry},

      # Controller (owns bus) - must start before actuators
      {Controller, port: port},

      # DynamicSupervisor for actuators
      {DynamicSupervisor, strategy: :one_for_one, name: Oira.Motor.ActuatorSupervisor}
    ]

    # Finish discovery before Runtime can auto-arm. Fail startup if any
    # actuator is missing instead of racing a detached startup task.
    bootstrap = %{id: :actuator_bootstrap, start: {__MODULE__, :bootstrap, []}, restart: :transient}
    Supervisor.init(if(start_actuators, do: children ++ [bootstrap], else: children), strategy: :rest_for_one)
  end

  def bootstrap do
    case start_actuators() do
      :ok -> :ignore
      error -> error
    end
  end

  @doc """
  Start all actuators.

  Called automatically on startup, or manually after stopping.
  """
  @spec start_actuators() :: :ok | {:error, term()}
  def start_actuators do
    motor_ids = Config.all_ids()

    results =
      for motor_id <- motor_ids do
        start_actuator(motor_id)
      end

    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [] do
      :ok
    else
      {:error, {:partial_start, errors}}
    end
  end

  @doc """
  Start a single actuator.
  """
  @spec start_actuator(non_neg_integer()) :: {:ok, pid()} | {:error, term()}
  def start_actuator(motor_id) do
    DynamicSupervisor.start_child(
      Oira.Motor.ActuatorSupervisor,
      {Actuator, motor_id}
    )
  end

  @doc """
  Stop all actuators.
  """
  @spec stop_actuators() :: :ok
  def stop_actuators do
    DynamicSupervisor.which_children(Oira.Motor.ActuatorSupervisor)
    |> Enum.each(fn {_, pid, _, _} ->
      DynamicSupervisor.terminate_child(Oira.Motor.ActuatorSupervisor, pid)
    end)

    :ok
  end

  @doc """
  Stop a single actuator.
  """
  @spec stop_actuator(non_neg_integer()) :: :ok | {:error, :not_found}
  def stop_actuator(motor_id) do
    case Registry.lookup(Oira.Motor.Registry, motor_id) do
      [{pid, _}] ->
        DynamicSupervisor.terminate_child(Oira.Motor.ActuatorSupervisor, pid)
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Restart an actuator.
  """
  @spec restart_actuator(non_neg_integer()) :: {:ok, pid()} | {:error, term()}
  def restart_actuator(motor_id) do
    stop_actuator(motor_id)
    start_actuator(motor_id)
  end

  @doc """
  Get list of running actuator motor IDs.
  """
  @spec running_actuators() :: [non_neg_integer()]
  def running_actuators do
    Registry.select(Oira.Motor.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
  end

  @doc """
  Check if all expected actuators are running.
  """
  @spec all_running?() :: boolean()
  def all_running? do
    expected = Config.all_ids() |> MapSet.new()
    running = running_actuators() |> MapSet.new()
    MapSet.equal?(expected, running)
  end

  @doc """
  Get actuator count.
  """
  @spec actuator_count() :: non_neg_integer()
  def actuator_count do
    length(running_actuators())
  end
end
