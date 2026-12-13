defprotocol Oira.Backend do
  @moduledoc """
  Protocol for robot backends.

  Enables polymorphic access to:
  - Real hardware (Dynamixel motors)
  - MuJoCo physics simulation (WASM in browser, Python headless)
  - Kinematic simulation (pure Elixir FK/IK)
  - Mock backend (testing)

  All backends implement the same interface, allowing seamless
  switching between simulation and hardware.

  ## Backend Types

  | Type | Description | Capabilities |
  |------|-------------|--------------|
  | `:hardware` | Real Dynamixel motors | movement, state, torque |
  | `:wasm` | Browser MuJoCo | movement, state, physics, collisions |
  | `:simulation` | Python MuJoCo | movement, state, physics, collisions |
  | `:mock` | Testing only | movement, state |

  ## Usage

  Backends are dispatched via the protocol:

      backend = Oira.Backend.Mock.get()
      :ok = Oira.Backend.set_joints(backend, [0.0, 0.1, ...])
      {:ok, joints} = Oira.Backend.get_joints(backend)
  """

  @type joint_positions :: [float()]
  @type joint_velocities :: [float()]
  @type temperatures :: [float()]
  @type backend_type :: :hardware | :wasm | :simulation | :mock
  @type capability :: :movement | :state | :torque | :physics | :collisions

  @type description :: %{
          name: String.t(),
          type: backend_type(),
          connected: boolean(),
          capabilities: [capability()]
        }

  @doc """
  Set target joint positions.

  ## Parameters
  - `joints` - List of 9 joint positions in radians:
    [body_yaw, stewart_1..6, antenna_right, antenna_left]

  ## Returns
  - `:ok` on success
  - `{:error, reason}` on failure
  """
  @spec set_joints(t, joint_positions()) :: :ok | {:error, term()}
  def set_joints(backend, joints)

  @doc """
  Get current joint positions.

  ## Returns
  - `{:ok, positions}` - List of 9 joint positions in radians
  - `{:error, reason}` on failure
  """
  @spec get_joints(t) :: {:ok, joint_positions()} | {:error, term()}
  def get_joints(backend)

  @doc """
  Get current joint velocities.

  ## Returns
  - `{:ok, velocities}` - List of 9 joint velocities in rad/s
  - `{:error, reason}` on failure
  """
  @spec get_velocities(t) :: {:ok, joint_velocities()} | {:error, term()}
  def get_velocities(backend)

  @doc """
  Get motor temperatures.

  ## Returns
  - `{:ok, temperatures}` - List of 9 temperatures in Celsius
  - `{:error, reason}` on failure
  """
  @spec get_temperatures(t) :: {:ok, temperatures()} | {:error, term()}
  def get_temperatures(backend)

  @doc """
  Enable or disable motor torque.

  ## Parameters
  - `motor_idx` - Motor index (0-8) or :all
  - `enabled` - true to enable, false to disable

  ## Returns
  - `:ok` on success
  - `{:error, reason}` on failure
  """
  @spec set_torque(t, non_neg_integer() | :all, boolean()) :: :ok | {:error, term()}
  def set_torque(backend, motor_idx, enabled)

  @doc """
  Advance simulation by timestep (no-op for hardware).

  ## Parameters
  - `dt` - Timestep in seconds

  ## Returns
  - `:ok` on success
  - `{:error, reason}` on failure
  """
  @spec step(t, float()) :: :ok | {:error, term()}
  def step(backend, dt)

  @doc """
  Check if this is a simulated backend.
  """
  @spec simulated?(t) :: boolean()
  def simulated?(backend)

  @doc """
  Describe the backend (name, type, capabilities).

  ## Returns

  A map with:
  - `name` - Human-readable backend name
  - `type` - Backend type atom (:hardware, :wasm, :simulation, :mock)
  - `connected` - Whether backend is currently connected
  - `capabilities` - List of supported capabilities
  """
  @spec describe(t) :: description()
  def describe(backend)

  @doc """
  Check for collisions in the current pose.

  Only physics-capable backends (WASM, simulation) support this.
  Hardware and mock backends return empty list.

  ## Returns

  - `{:ok, collisions}` - List of collision pairs
  - `{:error, :not_supported}` - Backend doesn't support collisions
  """
  @spec check_collisions(t) :: {:ok, list()} | {:error, term()}
  def check_collisions(backend)
end
