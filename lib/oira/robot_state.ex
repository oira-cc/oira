defmodule Oira.RobotState do
  @moduledoc """
  Centralized robot state using ETS for fast reads.

  This is the SINGLE SOURCE OF TRUTH for:
  - Current joint positions
  - Current joint velocities
  - Motor temperatures
  - Safety status
  - Digital twin predictions
  - Command history

  ## Design

  Uses ETS with `:read_concurrency` for lock-free reads from any process.
  Writes go through the GenServer for consistency and change notifications.

  ## Usage

      # Fast reads (from any process)
      joints = RobotState.get_joints()
      status = RobotState.get_safety_status()

      # Writes (through GenServer)
      RobotState.update_joints([0.0, 0.1, ...])

      # Subscribe to changes
      RobotState.subscribe()

  """

  use GenServer
  require Logger

  @table :reachy_robot_state
  @pubsub Oira.PubSub
  @topic "robot_state"

  # Joint indices
  @joint_count 9
  @body_yaw 0
  @stewart_range 1..6
  @antenna_right 7
  @antenna_left 8

  # =============================================================================
  # Types
  # =============================================================================

  @type joint_positions :: [float()]
  @type joint_velocities :: [float()]
  @type temperatures :: [float()]
  @type safety_status :: :disarmed | :idle | :moving | :error
  @type timestamp :: integer()

  defmodule Snapshot do
    @moduledoc "Point-in-time robot state snapshot"
    defstruct [
      :joints,
      :velocities,
      :accelerations,
      :temperatures,
      :safety_status,
      :timestamp,
      :source
    ]

    @type t :: %__MODULE__{
            joints: [float()],
            velocities: [float()],
            accelerations: [float()],
            temperatures: [float()],
            safety_status: atom(),
            timestamp: integer(),
            source: :hardware | :simulation | :prediction
          }
  end

  # =============================================================================
  # Client API - Fast Reads (ETS)
  # =============================================================================

  @doc """
  Get current joint positions.

  Returns a list of 9 joint positions in radians.
  """
  @spec get_joints() :: joint_positions()
  def get_joints do
    case :ets.lookup(@table, :joints) do
      [{:joints, joints}] -> joints
      [] -> List.duplicate(0.0, @joint_count)
    end
  end

  @doc """
  Get a specific joint position.
  """
  @spec get_joint(non_neg_integer()) :: float()
  def get_joint(idx) when idx >= 0 and idx < @joint_count do
    Enum.at(get_joints(), idx, 0.0)
  end

  @doc """
  Get current joint velocities.
  """
  @spec get_velocities() :: joint_velocities()
  def get_velocities do
    case :ets.lookup(@table, :velocities) do
      [{:velocities, vels}] -> vels
      [] -> List.duplicate(0.0, @joint_count)
    end
  end

  @doc """
  Get current joint accelerations.
  """
  @spec get_accelerations() :: [float()]
  def get_accelerations do
    case :ets.lookup(@table, :accelerations) do
      [{:accelerations, accels}] -> accels
      [] -> List.duplicate(0.0, @joint_count)
    end
  end

  @doc """
  Get motor temperatures.
  """
  @spec get_temperatures() :: temperatures()
  def get_temperatures do
    case :ets.lookup(@table, :temperatures) do
      [{:temperatures, temps}] -> temps
      [] -> List.duplicate(25.0, @joint_count)  # Ambient
    end
  end

  @doc """
  Get current safety status.
  """
  @spec get_safety_status() :: safety_status()
  def get_safety_status do
    case :ets.lookup(@table, :safety_status) do
      [{:safety_status, status}] -> status
      [] -> :disarmed
    end
  end

  @doc """
  Get last update timestamp.
  """
  @spec get_timestamp() :: timestamp()
  def get_timestamp do
    case :ets.lookup(@table, :timestamp) do
      [{:timestamp, ts}] -> ts
      [] -> 0
    end
  end

  @doc """
  Get a full state snapshot.
  """
  @spec snapshot() :: Snapshot.t()
  def snapshot do
    %Snapshot{
      joints: get_joints(),
      velocities: get_velocities(),
      accelerations: get_accelerations(),
      temperatures: get_temperatures(),
      safety_status: get_safety_status(),
      timestamp: get_timestamp(),
      source: :hardware
    }
  end

  @doc """
  Get Stewart platform joints (1-6).
  """
  @spec get_stewart_joints() :: [float()]
  def get_stewart_joints do
    Enum.slice(get_joints(), @stewart_range)
  end

  @doc """
  Get body yaw position.
  """
  @spec get_body_yaw() :: float()
  def get_body_yaw, do: get_joint(@body_yaw)

  @doc """
  Get antenna positions (right, left).
  """
  @spec get_antennas() :: {float(), float()}
  def get_antennas do
    joints = get_joints()
    {Enum.at(joints, @antenna_right), Enum.at(joints, @antenna_left)}
  end

  # =============================================================================
  # Client API - Writes (Through GenServer)
  # =============================================================================

  @doc """
  Update joint positions.
  """
  @spec update_joints(joint_positions(), keyword()) :: :ok
  def update_joints(joints, opts \\ []) when is_list(joints) do
    source = Keyword.get(opts, :source, :hardware)
    GenServer.cast(__MODULE__, {:update_joints, joints, source})
  end

  @doc """
  Update joint velocities.
  """
  @spec update_velocities(joint_velocities()) :: :ok
  def update_velocities(velocities) when is_list(velocities) do
    GenServer.cast(__MODULE__, {:update_velocities, velocities})
  end

  @doc """
  Update motor temperatures.
  """
  @spec update_temperatures(temperatures()) :: :ok
  def update_temperatures(temps) when is_list(temps) do
    GenServer.cast(__MODULE__, {:update_temperatures, temps})
  end

  @doc """
  Update safety status.
  """
  @spec update_safety_status(safety_status()) :: :ok
  def update_safety_status(status) do
    GenServer.cast(__MODULE__, {:update_safety_status, status})
  end

  @doc """
  Bulk update from hardware reading.
  """
  @spec update_from_hardware(map()) :: :ok
  def update_from_hardware(readings) when is_map(readings) do
    GenServer.cast(__MODULE__, {:update_from_hardware, readings})
  end

  # =============================================================================
  # Client API - Subscriptions
  # =============================================================================

  @doc """
  Subscribe to state changes.

  Receives:
  - `{:joints_updated, joints, source}`
  - `{:velocities_updated, velocities}`
  - `{:temperatures_updated, temperatures}`
  - `{:safety_status_changed, old, new}`
  """
  @spec subscribe() :: :ok
  def subscribe do
    Phoenix.PubSub.subscribe(@pubsub, @topic)
  end

  @doc """
  Unsubscribe from state changes.
  """
  @spec unsubscribe() :: :ok
  def unsubscribe do
    Phoenix.PubSub.unsubscribe(@pubsub, @topic)
  end

  # =============================================================================
  # Server Implementation
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # Create ETS table with read concurrency for fast reads
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])

    # Initialize with defaults
    initial_joints = List.duplicate(0.0, @joint_count)
    initial_temps = List.duplicate(25.0, @joint_count)

    :ets.insert(@table, [
      {:joints, initial_joints},
      {:velocities, List.duplicate(0.0, @joint_count)},
      {:accelerations, List.duplicate(0.0, @joint_count)},
      {:temperatures, initial_temps},
      {:safety_status, :disarmed},
      {:timestamp, System.monotonic_time(:millisecond)}
    ])

    Logger.info("[RobotState] Initialized with #{@joint_count} joints")

    {:ok, %{
      prev_joints: initial_joints,
      prev_velocities: List.duplicate(0.0, @joint_count),
      prev_timestamp: System.monotonic_time(:millisecond)
    }}
  end

  @impl true
  def handle_cast({:update_joints, joints, source}, state) do
    now = System.monotonic_time(:millisecond)
    dt = (now - state.prev_timestamp) / 1000.0  # seconds

    # Compute velocities from position change
    velocities =
      if dt > 0.001 do
        Enum.zip(joints, state.prev_joints)
        |> Enum.map(fn {curr, prev} -> (curr - prev) / dt end)
      else
        state.prev_velocities
      end

    # Compute accelerations from velocity change
    accelerations =
      if dt > 0.001 do
        Enum.zip(velocities, state.prev_velocities)
        |> Enum.map(fn {curr, prev} -> (curr - prev) / dt end)
      else
        List.duplicate(0.0, @joint_count)
      end

    # Update ETS
    :ets.insert(@table, [
      {:joints, joints},
      {:velocities, velocities},
      {:accelerations, accelerations},
      {:timestamp, now}
    ])

    # Broadcast change
    broadcast({:joints_updated, joints, source})

    {:noreply, %{state |
      prev_joints: joints,
      prev_velocities: velocities,
      prev_timestamp: now
    }}
  end

  @impl true
  def handle_cast({:update_velocities, velocities}, state) do
    :ets.insert(@table, {:velocities, velocities})
    broadcast({:velocities_updated, velocities})
    {:noreply, %{state | prev_velocities: velocities}}
  end

  @impl true
  def handle_cast({:update_temperatures, temps}, state) do
    :ets.insert(@table, {:temperatures, temps})
    broadcast({:temperatures_updated, temps})
    {:noreply, state}
  end

  @impl true
  def handle_cast({:update_safety_status, new_status}, state) do
    [{:safety_status, old_status}] = :ets.lookup(@table, :safety_status)

    if old_status != new_status do
      :ets.insert(@table, {:safety_status, new_status})
      broadcast({:safety_status_changed, old_status, new_status})
    end

    {:noreply, state}
  end

  @impl true
  def handle_cast({:update_from_hardware, readings}, state) do
    now = System.monotonic_time(:millisecond)

    updates = [
      {:timestamp, now}
    ]

    updates =
      if Map.has_key?(readings, :joints) do
        [{:joints, readings.joints} | updates]
      else
        updates
      end

    updates =
      if Map.has_key?(readings, :velocities) do
        [{:velocities, readings.velocities} | updates]
      else
        updates
      end

    updates =
      if Map.has_key?(readings, :temperatures) do
        [{:temperatures, readings.temperatures} | updates]
      else
        updates
      end

    :ets.insert(@table, updates)

    # Update tracking state if joints changed
    new_state =
      if Map.has_key?(readings, :joints) do
        %{state |
          prev_joints: readings.joints,
          prev_timestamp: now
        }
      else
        state
      end

    {:noreply, new_state}
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  defp broadcast(message) do
    Phoenix.PubSub.broadcast(@pubsub, @topic, message)
  end
end
