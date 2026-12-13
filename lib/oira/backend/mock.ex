defmodule Oira.Backend.Mock do
  @moduledoc """
  Mock backend for testing.

  Stores joint state in-process. No physics simulation.
  Perfect for unit tests where you don't need real physics.

  ## Usage

      # In config/test.exs
      config :oira, backend: :mock

      # Or start directly in tests
      start_supervised!({Oira.Backend.Mock, []})
  """

  use GenServer
  require Logger

  @joint_count 9

  defstruct joints: nil,
            velocities: nil,
            temperatures: nil,
            torque_enabled: nil

  # ===========================================================================
  # Client API
  # ===========================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get the mock backend struct for protocol dispatch"
  def get do
    %__MODULE__{}
  end

  # Direct API (for convenience in tests)

  def set_joints(joints), do: GenServer.call(__MODULE__, {:set_joints, joints})
  def get_joints, do: GenServer.call(__MODULE__, :get_joints)
  def get_velocities, do: GenServer.call(__MODULE__, :get_velocities)
  def get_temperatures, do: GenServer.call(__MODULE__, :get_temperatures)
  def set_torque(idx, enabled), do: GenServer.call(__MODULE__, {:set_torque, idx, enabled})
  def step(_dt \\ 0.02), do: :ok

  # ===========================================================================
  # Server Implementation
  # ===========================================================================

  @impl true
  def init(_opts) do
    Logger.info("[Backend.Mock] Starting mock backend")

    state = %{
      joints: List.duplicate(0.0, @joint_count),
      velocities: List.duplicate(0.0, @joint_count),
      temperatures: List.duplicate(25.0, @joint_count),
      torque_enabled: List.duplicate(false, @joint_count)
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:set_joints, joints}, _from, state) when is_list(joints) do
    # Compute velocities from position change (simple mock)
    velocities =
      Enum.zip(joints, state.joints)
      |> Enum.map(fn {new, old} -> (new - old) * 50.0 end)

    new_state = %{state | joints: joints, velocities: velocities}
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call(:get_joints, _from, state) do
    {:reply, {:ok, state.joints}, state}
  end

  @impl true
  def handle_call(:get_velocities, _from, state) do
    {:reply, {:ok, state.velocities}, state}
  end

  @impl true
  def handle_call(:get_temperatures, _from, state) do
    {:reply, {:ok, state.temperatures}, state}
  end

  @impl true
  def handle_call({:set_torque, :all, enabled}, _from, state) do
    torque = List.duplicate(enabled, @joint_count)
    {:reply, :ok, %{state | torque_enabled: torque}}
  end

  @impl true
  def handle_call({:set_torque, idx, enabled}, _from, state) when is_integer(idx) do
    torque = List.replace_at(state.torque_enabled, idx, enabled)
    {:reply, :ok, %{state | torque_enabled: torque}}
  end
end

# Protocol implementation
defimpl Oira.Backend, for: Oira.Backend.Mock do
  def set_joints(_mock, joints) do
    Oira.Backend.Mock.set_joints(joints)
  end

  def get_joints(_mock) do
    Oira.Backend.Mock.get_joints()
  end

  def get_velocities(_mock) do
    Oira.Backend.Mock.get_velocities()
  end

  def get_temperatures(_mock) do
    Oira.Backend.Mock.get_temperatures()
  end

  def set_torque(_mock, idx, enabled) do
    Oira.Backend.Mock.set_torque(idx, enabled)
  end

  def step(_mock, _dt) do
    :ok
  end

  def simulated?(_mock) do
    true
  end

  def describe(_mock) do
    %{
      name: "Mock (Testing)",
      type: :mock,
      connected: true,
      capabilities: [:movement, :state]
    }
  end

  def check_collisions(_mock) do
    # Mock backend doesn't have physics, always returns empty
    {:ok, []}
  end
end
