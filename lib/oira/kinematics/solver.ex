defmodule Oira.Kinematics.Solver do
  @moduledoc """
  Behavior for inverse kinematics solvers.

  ## Phase 4 Architecture

  Solvers convert between:
  - Cartesian poses (x, y, z, roll, pitch, yaw)
  - Motor positions (ticks for each motor)

  ## Example Implementation

      defmodule MySolver do
        @behaviour Oira.Kinematics.Solver

        @impl true
        def solve(target_pose, current_positions, opts) do
          # Compute motor positions from pose
          {:ok, %{11 => 2048, 12 => 2100, ...}, %{solver: :my_solver}}
        end
      end

  ## Usage with Motion

      Motion.move_head_to(%{pitch: 0.1}, solver: PollenSolver)
  """

  @type pose :: %{
          x: float(),
          y: float(),
          z: float(),
          roll: float(),
          pitch: float(),
          yaw: float()
        }

  @type motor_positions :: %{non_neg_integer() => integer()}
  @type solve_result :: {:ok, motor_positions(), map()} | {:error, term()}

  @doc """
  Solve IK for target pose.

  ## Parameters

  - `target_pose` - Desired end-effector pose
  - `current_positions` - Current motor positions (for incremental solving)
  - `opts` - Solver-specific options
    - `:body_yaw` - Current body yaw for constraint handling
    - `:duration_ms` - Planned motion duration (for velocity limits)

  ## Returns

  - `{:ok, motor_positions, metadata}` - Solution found
  - `{:error, reason}` - No solution (unreachable, singularity, etc.)
  """
  @callback solve(target :: pose(), current :: motor_positions(), opts :: keyword()) ::
              solve_result()

  @doc """
  Check if target pose is reachable.

  Faster than full solve when you only need reachability check.
  """
  @callback reachable?(target :: pose(), opts :: keyword()) :: boolean()

  @doc """
  Get the motor IDs this solver controls.

  For Stewart platform: [11, 12, 13, 14, 15, 16]
  """
  @callback motor_ids() :: [non_neg_integer()]

  @optional_callbacks [reachable?: 2]
end
