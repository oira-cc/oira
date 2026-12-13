defmodule Oira.Motion do
  @moduledoc """
  High-level motion control using inverse kinematics.

  ## Phase 4 Architecture

  Motion provides user-friendly functions that:
  1. Accept poses or look-at targets
  2. Use PollenSolver for IK
  3. Execute via Runtime/Command system
  4. Optionally coordinate body rotation

  ## Usage

      # Move head to specific orientation
      Motion.move_head_to(%{pitch: 0.1, yaw: 0.2})

      # Look at a point in space
      Motion.look_at(0.5, 0.3, 0.1)

      # Coordinated movement (body rotates if needed)
      Motion.look_at(0.5, 1.0, 0.1, coordinated: true)

  ## Integration

      ┌───────────────────────────────────────────┐
      │              Motion (this module)          │
      │  move_head_to(), look_at()                 │
      ├───────────────────────────────────────────┤
      │                    ↓                       │
      │  ┌─────────────────────────────────────┐  │
      │  │  Runtime.execute(IKMove, args)      │  │
      │  └─────────────────────────────────────┘  │
      │                    ↓                       │
      │  ┌─────────────────────────────────────┐  │
      │  │  PollenSolver.solve() → positions   │  │
      │  └─────────────────────────────────────┘  │
      │                    ↓                       │
      │  ┌─────────────────────────────────────┐  │
      │  │  Interpolate → Actuators            │  │
      │  └─────────────────────────────────────┘  │
      └───────────────────────────────────────────┘
  """

  alias Oira.{Runtime, PubSub}
  alias Oira.Command.IKMove
  alias Oira.Kinematics.PollenSolver

  require Logger

  @default_duration_ms 1000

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
  Start the motion system (for supervision tree).

  Initializes the PollenSolver on startup.
  """
  def start_link(_opts \\ []) do
    # Initialize on startup, but don't fail if NIF isn't available
    case init() do
      :ok -> Logger.info("[Motion] Initialized successfully")
      {:error, reason} -> Logger.warning("[Motion] Init failed: #{inspect(reason)}, continuing...")
    end

    # Return :ignore since this is initialization, not a running process
    :ignore
  end

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Initialize the motion system.

  Loads kinematics data and prepares the solver.
  Call once at application start.
  """
  @spec init() :: :ok | {:error, term()}
  def init do
    PollenSolver.init()
  end

  @doc """
  Check if motion system is ready.
  """
  @spec ready?() :: boolean()
  def ready?, do: PollenSolver.initialized?()

  @doc """
  Move head to target pose.

  ## Parameters

  - `pose` - Target pose map with any of: :x, :y, :z, :roll, :pitch, :yaw
  - `opts` - Options:
    - `:duration_ms` - Motion duration in milliseconds (default: 1000)
    - `:coordinated` - If true, body rotates to help reach extreme yaw (default: false)
    - `:async` - If true, returns immediately (default: false)

  ## Examples

      # Simple head tilt
      Motion.move_head_to(%{pitch: 0.1})

      # Look to the side
      Motion.move_head_to(%{yaw: 0.3}, duration_ms: 2000)

      # Full pose
      Motion.move_head_to(%{x: 0.01, pitch: 0.1, yaw: 0.2})
  """
  @spec move_head_to(map(), keyword()) :: :ok | {:error, term()}
  def move_head_to(pose, opts \\ []) do
    duration_ms = Keyword.get(opts, :duration_ms, @default_duration_ms)
    coordinated = Keyword.get(opts, :coordinated, false)
    async = Keyword.get(opts, :async, false)

    args = %{
      pose: pose,
      duration_ms: duration_ms,
      coordinated: coordinated
    }

    # Publish motion started event
    PubSub.publish([:motion, :started], %{
      type: :move_head_to,
      pose: pose,
      duration_ms: duration_ms
    })

    result =
      if async do
        # Execute via Runtime (async)
        Runtime.execute(IKMove, args)
      else
        # Execute synchronously
        IKMove.execute(args)
      end

    # Publish completion
    case result do
      :ok ->
        PubSub.publish([:motion, :completed], %{
          type: :move_head_to,
          pose: pose,
          result: :ok
        })

        :ok

      {:error, reason} ->
        PubSub.publish([:motion, :failed], %{
          type: :move_head_to,
          pose: pose,
          error: reason
        })

        {:error, reason}
    end
  end

  @doc """
  Look at a point in 3D space.

  Computes the head orientation needed to look at the target point,
  then moves the head to that orientation.

  ## Parameters

  - `x`, `y`, `z` - Target point coordinates in meters
    - x: forward (positive = in front of robot)
    - y: left (positive = robot's left)
    - z: up (positive = above robot)
  - `opts` - Same as move_head_to/2, plus:
    - `:from_head` - Assume point is relative to head (default: true)

  ## Examples

      # Look at something 0.5m ahead and 0.1m up
      Motion.look_at(0.5, 0.0, 0.1)

      # Look at something to the left
      Motion.look_at(0.3, 0.5, 0.0)

      # Extreme angle - needs body coordination
      Motion.look_at(0.3, 1.0, 0.0, coordinated: true)
  """
  @spec look_at(float(), float(), float(), keyword()) :: :ok | {:error, term()}
  def look_at(x, y, z, opts \\ []) do
    duration_ms = Keyword.get(opts, :duration_ms, @default_duration_ms)
    coordinated = Keyword.get(opts, :coordinated, false)

    # Compute pitch and yaw to look at target
    pose = compute_look_at_pose(x, y, z)

    Logger.info("[Motion] look_at(#{x}, #{y}, #{z}) → pose: #{inspect(pose)}")

    move_head_to(pose, duration_ms: duration_ms, coordinated: coordinated)
  end

  @doc """
  Return head to neutral (home) position.

  ## Options

  - `:duration_ms` - Motion duration (default: 1000)
  """
  @spec go_home(keyword()) :: :ok | {:error, term()}
  def go_home(opts \\ []) do
    duration_ms = Keyword.get(opts, :duration_ms, @default_duration_ms)

    # Neutral pose is all zeros
    neutral = %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.0, yaw: 0.0}
    move_head_to(neutral, duration_ms: duration_ms)
  end

  @doc """
  Get current head pose from motor positions.

  Uses forward kinematics to compute the current pose.
  """
  @spec current_pose() :: {:ok, map()} | {:error, term()}
  def current_pose do
    PollenSolver.current_head_pose()
  end

  @doc """
  Check if a target pose is reachable.
  """
  @spec reachable?(map()) :: boolean()
  def reachable?(pose) do
    PollenSolver.reachable?(pose)
  end

  @doc """
  Cancel current motion.
  """
  @spec cancel() :: :ok
  def cancel do
    # Cancel is delegated to IKMove which uses Interpolate
    IKMove.cancel()
  end

  # ============================================================================
  # Compatibility API (for Oira facade)
  # ============================================================================

  @doc """
  Execute motion with head pose and body yaw (facade compatibility).

  This is the legacy API used by the Oira facade module.
  """
  @spec execute(map(), non_neg_integer()) :: :ok | {:error, term()}
  def execute(%{head_pose: head_pose} = args, duration_ms) do
    body_yaw = Map.get(args, :body_yaw, 0.0)

    # Convert 4x4 head_pose matrix to roll/pitch/yaw if needed
    pose = normalize_head_pose(head_pose)

    Logger.info("[Motion] execute with pose: #{inspect(pose)}, body_yaw: #{body_yaw}")

    # Execute with coordination if body_yaw is non-zero
    opts = [
      duration_ms: duration_ms,
      coordinated: body_yaw != 0.0
    ]

    move_head_to(pose, opts)
  end

  @doc """
  Move head to pose with duration and interpolation (facade compatibility).

  This is the legacy API used by the Oira facade module.
  """
  @spec goto_head_pose(map(), non_neg_integer(), atom()) :: :ok | {:error, term()}
  def goto_head_pose(target_pose, duration_ms, _interpolation \\ :linear) do
    pose = normalize_head_pose(target_pose)
    move_head_to(pose, duration_ms: duration_ms)
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  # Normalize head pose - convert 4x4 matrix to roll/pitch/yaw map if needed
  defp normalize_head_pose(pose) when is_map(pose) do
    cond do
      # Already in expected format with orientation keys
      Map.has_key?(pose, :pitch) or Map.has_key?(pose, :yaw) or Map.has_key?(pose, :roll) ->
        pose

      # 4x4 matrix format (from legacy API)
      Map.has_key?(pose, :m) or is_list(pose) ->
        # Extract rotation from 4x4 matrix
        # For now, return neutral - proper matrix decomposition would go here
        Logger.warning("[Motion] 4x4 matrix pose not yet supported, using neutral")
        %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: 0.0, yaw: 0.0}

      true ->
        # Default - use as-is, filling in missing values
        %{
          x: Map.get(pose, :x, 0.0),
          y: Map.get(pose, :y, 0.0),
          z: Map.get(pose, :z, 0.0),
          roll: Map.get(pose, :roll, 0.0),
          pitch: Map.get(pose, :pitch, 0.0),
          yaw: Map.get(pose, :yaw, 0.0)
        }
    end
  end

  # Compute head orientation to look at target point
  defp compute_look_at_pose(x, y, z) do
    # Distance in XY plane
    distance_xy = :math.sqrt(x * x + y * y)

    # Avoid division by zero
    distance_xy = max(distance_xy, 0.001)

    # Pitch: angle up/down to target
    # Negative because looking down is positive pitch in our convention
    pitch = -:math.atan2(z, distance_xy)

    # Yaw: angle left/right to target
    yaw = :math.atan2(y, x)

    # Clamp to reasonable ranges
    pitch = clamp(pitch, -0.7, 0.7)
    yaw = clamp(yaw, -1.2, 1.2)

    %{
      x: 0.0,
      y: 0.0,
      z: 0.0,
      roll: 0.0,
      pitch: pitch,
      yaw: yaw
    }
  end

  defp clamp(value, min_val, max_val) do
    value |> max(min_val) |> min(max_val)
  end
end
