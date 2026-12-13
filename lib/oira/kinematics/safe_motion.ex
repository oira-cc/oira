defmodule Oira.Kinematics.SafeMotion do
  @moduledoc """
  Constraint-aware motion planning for coordinated body and head movement.

  This module computes motion plans that respect the coupled constraints
  between head orientation and body yaw. When the head alone cannot reach
  a target pose, it automatically computes the minimal body rotation needed.

  ## The Relative Yaw Constraint

  The Stewart platform has a practical limit on how far the head can yaw
  relative to the body before approaching singularities. This is the
  `max_relative_head_yaw` constraint (65° by default).

  When you want the head to look at a target that would require the head
  to yaw beyond this limit relative to the current body orientation, the
  body must rotate to help.

  ## Motion Planning vs Execution

  This module only computes motion plans - it does not execute them.
  Plans are returned as `%SafeMotion.Plan{}` structs that describe what
  movements are needed. The caller (typically `Oira.Motion`) is
  responsible for executing the plan.

  ## Usage

      # Plan a look-at motion
      case SafeMotion.plan_look_at({1.0, 0.5, 0.1}, current_body_yaw) do
        {:ok, %{type: :head_only, head_pose: pose}} ->
          # Direct head movement - body doesn't need to move
          Motion.goto_head_pose(pose, duration)

        {:ok, %{type: :coordinated, head_pose: pose, body_yaw: new_yaw}} ->
          # Coordinated movement - body and head move together
          Motion.execute_coordinated(pose, new_yaw, duration)

        {:error, :unreachable} ->
          # Target cannot be reached even with body rotation
          {:error, :target_unreachable}
      end

  """

  alias Oira.Kinematics.Stewart
  alias Oira.Limits

  @type point :: {float(), float(), float()}
  @type pose :: Stewart.pose()

  @typedoc """
  Motion plan describing how to achieve a desired head orientation.

  - `:head_only` - Head can reach target without body adjustment
  - `:coordinated` - Body must rotate to allow head to reach target
  """
  @type plan :: %{
          type: :head_only | :coordinated,
          head_pose: pose(),
          body_yaw: float(),
          body_adjustment: float()
        }

  @typedoc """
  Result of motion planning.
  """
  @type plan_result :: {:ok, plan()} | {:error, :unreachable}

  # =============================================================================
  # Public API
  # =============================================================================

  @doc """
  Plan a motion to look at a target point in world coordinates.

  Given a target point and the current body yaw, computes the head pose
  and any necessary body yaw adjustment to look at the target.

  ## Parameters

  - `target` - Target point as `{x, y, z}` in meters (world coordinates)
  - `current_body_yaw` - Current body yaw angle in radians
  - `opts` - Options:
    - `:max_relative_yaw` - Override max relative head yaw (default: from Limits)
    - `:max_body_yaw` - Override max body yaw (default: from Limits)

  ## Returns

  - `{:ok, plan}` - Motion plan with type, head pose, and body yaw
  - `{:error, :unreachable}` - Target cannot be reached

  ## Examples

      # Target directly ahead - head only
      {:ok, %{type: :head_only}} = SafeMotion.plan_look_at({1.0, 0.0, 0.1}, 0.0)

      # Target far to the left - needs body rotation
      {:ok, %{type: :coordinated, body_yaw: new_yaw}} =
        SafeMotion.plan_look_at({0.5, 1.5, 0.1}, 0.0)

  """
  @spec plan_look_at(point(), float(), keyword()) :: plan_result()
  def plan_look_at({x, y, z}, current_body_yaw, opts \\ []) do
    max_rel = Keyword.get(opts, :max_relative_yaw, Limits.max_relative_head_yaw())
    max_body = Keyword.get(opts, :max_body_yaw, Limits.max_body_yaw())

    # Use Elixir implementation (NIF look_at_safe not available in ReachyNif)
    plan_look_at_elixir({x, y, z}, current_body_yaw, max_rel, max_body)
  end

  @doc """
  Plan a motion to achieve a specific head pose.

  Unlike `plan_look_at/3`, this takes a desired head pose directly.
  It checks if the pose respects the relative yaw constraint and
  computes body adjustment if needed.

  ## Parameters

  - `pose` - Desired head pose
  - `current_body_yaw` - Current body yaw angle in radians
  - `opts` - Same as `plan_look_at/3`

  ## Returns

  - `{:ok, plan}` - Motion plan
  - `{:error, :unreachable}` - Pose cannot be achieved

  """
  @spec plan_head_pose(pose(), float(), keyword()) :: plan_result()
  def plan_head_pose(pose, current_body_yaw, opts \\ []) do
    max_rel = Keyword.get(opts, :max_relative_yaw, Limits.max_relative_head_yaw())
    max_body = Keyword.get(opts, :max_body_yaw, Limits.max_body_yaw())

    # Normalize pose and extract head yaw
    normalized = Stewart.clamp_pose(pose)
    head_yaw = normalized.yaw
    relative_yaw = abs(head_yaw - current_body_yaw)

    cond do
      # Case 1: Direct pose works - no body adjustment needed
      relative_yaw <= max_rel and Stewart.reachable?(normalized) ->
        {:ok, %{
          type: :head_only,
          head_pose: normalized,
          body_yaw: current_body_yaw,
          body_adjustment: 0.0
        }}

      # Case 2: Need body adjustment
      true ->
        compute_body_adjustment(normalized, current_body_yaw, max_rel, max_body)
    end
  end

  @doc """
  Compute the world yaw angle to a target point.

  This is the yaw angle in world frame that would point directly at
  the target (ignoring pitch).

  ## Examples

      # Target directly ahead
      SafeMotion.world_yaw_to({1.0, 0.0, 0.0})
      #=> 0.0

      # Target 45° to the left
      SafeMotion.world_yaw_to({1.0, 1.0, 0.0})
      #=> ~0.785 (π/4)

  """
  @spec world_yaw_to(point()) :: float()
  def world_yaw_to({x, y, _z}) do
    :math.atan2(y, x)
  end

  @doc """
  Check if a target can be reached with head-only movement.

  Returns `true` if the target can be reached without body rotation,
  `false` if body adjustment would be needed.

  """
  @spec head_only_reachable?(point(), float(), keyword()) :: boolean()
  def head_only_reachable?(target, current_body_yaw, opts \\ []) do
    max_rel = Keyword.get(opts, :max_relative_yaw, Limits.max_relative_head_yaw())

    world_yaw = world_yaw_to(target)
    required_head_yaw = world_yaw - current_body_yaw
    abs(required_head_yaw) <= max_rel
  end

  @doc """
  Compute the required body yaw to look at a target.

  This computes the body yaw that would allow the head to face the
  target with the head yaw centered at 0.

  """
  @spec required_body_yaw(point()) :: float()
  def required_body_yaw(target) do
    world_yaw_to(target) |> clamp(-Limits.max_body_yaw(), Limits.max_body_yaw())
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  # Pure Elixir look_at calculation with constraint handling
  defp plan_look_at_elixir({x, y, z}, current_body_yaw, max_rel, max_body) do
    # Compute desired head orientation
    head_height = 0.12  # Approximate head center height
    dx = x
    dy = y
    dz = z - head_height

    distance_xy = :math.sqrt(dx * dx + dy * dy)

    # Compute pitch (looking up/down at target)
    pitch = -:math.atan2(dz, max(distance_xy, 0.01))
    pitch = clamp(pitch, -0.7, 0.7)  # ~±40°

    # Compute world yaw (direction to target)
    world_yaw = :math.atan2(dy, dx)

    # Compute head yaw relative to current body
    head_yaw = world_yaw - current_body_yaw

    # Check if head yaw is within relative limit
    if abs(head_yaw) <= max_rel do
      # Try direct head movement
      pose = %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: pitch, yaw: head_yaw}

      # Clamp pose to Stewart workspace if not reachable
      clamped_pose = if Stewart.reachable?(pose), do: pose, else: Stewart.clamp_pose(pose)

      {:ok, %{
        type: :head_only,
        head_pose: clamped_pose,
        body_yaw: current_body_yaw,
        body_adjustment: 0.0
      }}
    else
      # Need body adjustment
      # Find feasible body_yaw range:
      # 1. head_yaw - body_yaw must be in [-max_rel, max_rel]
      #    So body_yaw must be in [world_yaw - max_rel, world_yaw + max_rel]
      # 2. body_yaw must be in [-max_body, max_body]

      feasible_min = max(world_yaw - max_rel, -max_body)
      feasible_max = min(world_yaw + max_rel, max_body)

      if feasible_min > feasible_max do
        # No feasible body_yaw exists - clamp and return best effort
        new_body_yaw = clamp(world_yaw, -max_body, max_body)
        adjusted_head_yaw = clamp(world_yaw - new_body_yaw, -max_rel, max_rel)
        pose = %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: pitch, yaw: adjusted_head_yaw}
        clamped_pose = Stewart.clamp_pose(pose)

        {:ok, %{
          type: :coordinated,
          head_pose: clamped_pose,
          body_yaw: new_body_yaw,
          body_adjustment: new_body_yaw - current_body_yaw
        }}
      else
        # Find closest feasible body_yaw to current
        new_body_yaw = clamp(current_body_yaw, feasible_min, feasible_max)

        # Recompute head yaw with new body yaw
        adjusted_head_yaw = world_yaw - new_body_yaw
        pose = %{x: 0.0, y: 0.0, z: 0.0, roll: 0.0, pitch: pitch, yaw: adjusted_head_yaw}

        # Clamp pose to Stewart workspace if not reachable
        clamped_pose = if Stewart.reachable?(pose), do: pose, else: Stewart.clamp_pose(pose)

        {:ok, %{
          type: :coordinated,
          head_pose: clamped_pose,
          body_yaw: new_body_yaw,
          body_adjustment: new_body_yaw - current_body_yaw
        }}
      end
    end
  end

  # Compute body adjustment for a specific pose
  defp compute_body_adjustment(pose, current_body_yaw, max_rel, max_body) do
    head_yaw = pose.yaw

    # World yaw that this head pose represents
    # (assuming head_yaw is relative to body)
    world_yaw = head_yaw + current_body_yaw

    # Find feasible body_yaw range
    feasible_min = max(world_yaw - max_rel, -max_body)
    feasible_max = min(world_yaw + max_rel, max_body)

    if feasible_min > feasible_max do
      {:error, :unreachable}
    else
      # Find closest feasible body_yaw
      new_body_yaw = clamp(current_body_yaw, feasible_min, feasible_max)

      # Adjust head yaw to compensate
      adjusted_head_yaw = world_yaw - new_body_yaw
      adjusted_pose = %{pose | yaw: adjusted_head_yaw}

      if Stewart.reachable?(adjusted_pose) do
        {:ok, %{
          type: :coordinated,
          head_pose: adjusted_pose,
          body_yaw: new_body_yaw,
          body_adjustment: new_body_yaw - current_body_yaw
        }}
      else
        {:error, :unreachable}
      end
    end
  end

  defp clamp(value, min_val, max_val) do
    value |> max(min_val) |> min(max_val)
  end
end
