defmodule Oira.Motor.StateTable do
  @moduledoc """
  ETS-backed state storage for fast concurrent reads.

  ## BB Reference

  Follows the BeamBots (BB) ETS robot state pattern.

  ## Design Decisions

  1. **ETS with read_concurrency: true** - Lock-free reads for multiple consumers
  2. **Single writer pattern** - Controller updates positions after writes
  3. **Named table** - Easy access without passing references
  4. **Public access** - Any process can read (actuators, behaviors, LiveView)

  ## Why Not GenServer?

  If 9 actuators each called a GenServer to read position at 50Hz,
  that's 450 serialized calls/second. ETS allows all reads in parallel.

  ## Table Structure

  Key: motor_id (integer)
  Value: Oira.Motor.State struct
  """

  alias Oira.Motor.State

  @table_name :oira_motor_state

  @doc """
  Initialize the ETS table.

  Called once at application start by Motor.Supervisor.
  Creates named table with read concurrency optimization.
  """
  @spec init() :: :ok
  def init do
    case :ets.whereis(@table_name) do
      :undefined ->
        :ets.new(@table_name, [
          :named_table,
          :set,
          :public,
          read_concurrency: true,
          write_concurrency: false
        ])

        :ok

      _ref ->
        # Table already exists (e.g., supervisor restarted)
        :ok
    end
  end

  @doc """
  Store motor state.

  ## Examples

      iex> StateTable.put(10, %State{id: 10, position: 2000})
      :ok
  """
  @spec put(non_neg_integer(), State.t()) :: :ok
  def put(motor_id, %State{} = state) when is_integer(motor_id) do
    :ets.insert(@table_name, {motor_id, state})
    :ok
  end

  @doc """
  Get motor state.

  ## Examples

      iex> StateTable.get(10)
      {:ok, %State{id: 10, position: 2000}}

      iex> StateTable.get(99)
      :error
  """
  @spec get(non_neg_integer()) :: {:ok, State.t()} | :error
  def get(motor_id) when is_integer(motor_id) do
    case :ets.lookup(@table_name, motor_id) do
      [{^motor_id, state}] -> {:ok, state}
      [] -> :error
    end
  end

  @doc """
  Get position for motor.

  Convenience function for position-only reads.
  """
  @spec get_position(non_neg_integer()) :: {:ok, integer()} | :error
  def get_position(motor_id) when is_integer(motor_id) do
    case get(motor_id) do
      {:ok, state} -> {:ok, state.position}
      :error -> :error
    end
  end

  @doc """
  Get home position for motor.
  """
  @spec get_home(non_neg_integer()) :: {:ok, integer()} | :error
  def get_home(motor_id) when is_integer(motor_id) do
    case get(motor_id) do
      {:ok, state} -> {:ok, state.home}
      :error -> :error
    end
  end

  @doc """
  Get all motor states as map.

  ## Examples

      iex> StateTable.get_all()
      %{10 => %State{...}, 11 => %State{...}, ...}
  """
  @spec get_all() :: %{non_neg_integer() => State.t()}
  def get_all do
    :ets.tab2list(@table_name)
    |> Map.new(fn {id, state} -> {id, state} end)
  end

  @doc """
  Get all positions as map.

  Efficient for LiveView displays that only need positions.
  """
  @spec get_all_positions() :: %{non_neg_integer() => integer()}
  def get_all_positions do
    :ets.tab2list(@table_name)
    |> Map.new(fn {id, state} -> {id, state.position} end)
  end

  @doc """
  Get all motor temperatures as a map (motor_id => temperature in °C).
  """
  @spec get_all_temperatures() :: %{non_neg_integer() => float()}
  def get_all_temperatures do
    case :ets.whereis(@table_name) do
      :undefined ->
        %{}

      _ref ->
        :ets.tab2list(@table_name)
        |> Enum.reduce(%{}, fn {id, state}, acc ->
          if is_number(state.temperature) and state.temperature > 0 do
            Map.put(acc, id, state.temperature)
          else
            acc
          end
        end)
    end
  end

  @doc """
  Update position for motor.

  Creates state if not exists, updates if exists.
  """
  @spec update_position(non_neg_integer(), integer()) :: :ok
  def update_position(motor_id, position) when is_integer(motor_id) and is_integer(position) do
    case get(motor_id) do
      {:ok, state} ->
        put(motor_id, State.update_position(state, position))

      :error ->
        put(motor_id, State.from_position(motor_id, position))
    end
  end

  @doc """
  Update enabled status for motor.
  """
  @spec update_enabled(non_neg_integer(), boolean()) :: :ok
  def update_enabled(motor_id, enabled) when is_integer(motor_id) and is_boolean(enabled) do
    case get(motor_id) do
      {:ok, state} ->
        new_state = if enabled, do: State.enable(state), else: State.disable(state)
        put(motor_id, new_state)

      :error ->
        :ok
    end
  end

  @doc """
  Capture current position as home for motor.
  """
  @spec capture_home(non_neg_integer()) :: :ok
  def capture_home(motor_id) when is_integer(motor_id) do
    case get(motor_id) do
      {:ok, state} ->
        put(motor_id, State.capture_home(state, state.position))

      :error ->
        :ok
    end
  end

  @doc """
  Check if motor is enabled.
  """
  @spec enabled?(non_neg_integer()) :: boolean()
  def enabled?(motor_id) when is_integer(motor_id) do
    case get(motor_id) do
      {:ok, state} -> state.enabled
      :error -> false
    end
  end

  @doc """
  Get count of motors in table.
  """
  @spec count() :: non_neg_integer()
  def count do
    :ets.info(@table_name, :size)
  end
end
