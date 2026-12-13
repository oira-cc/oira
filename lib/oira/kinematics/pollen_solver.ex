defmodule Oira.Kinematics.PollenSolver do
  @moduledoc """
  IK solver using Pollen Robotics' Stewart Platform kinematics.

  ## Architecture

  Uses the production-grade Rust NIF from Pollen (ReachyNif) which matches
  the Python SDK's kinematics exactly.

  ```
  Input: pose %{x, y, z, roll, pitch, yaw}
      ↓
  ReachyNif.inverse_kinematics(pose, body_yaw)
      ↓
  Output: [s1, s2, s3, s4, s5, s6] in RADIANS
      ↓
  Calibration.stewart_radians_to_positions()
      ↓
  Output: %{11 => ticks, 12 => ticks, ...}
  ```

  ## Initialization

  The NIF must be initialized before use:

      PollenSolver.init()

  This loads the motor geometry from `priv/kinematics/kinematics_data.json`.
  """

  @behaviour Oira.Kinematics.Solver

  alias Oira.Kinematics.{ReachyNif, Calibration}
  alias Oira.Motor.StateTable

  require Logger

  @stewart_ids [11, 12, 13, 14, 15, 16]
  @base_motor_id 10

  @doc """
  Initialize the Pollen kinematics NIF.

  Must be called before any IK operations.
  Loads motor geometry from priv/kinematics/kinematics_data.json.
  """
  @spec init() :: :ok | {:error, term()}
  def init do
    case ReachyNif.init() do
      :ok ->
        Logger.info("[PollenSolver] Initialized with Pollen kinematics")
        :ok

      {:error, reason} ->
        Logger.error("[PollenSolver] Init failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Check if NIF is initialized.
  """
  @spec initialized?() :: boolean()
  def initialized?, do: ReachyNif.initialized?()

  @impl Oira.Kinematics.Solver
  def solve(target_pose, _current_positions, opts \\ []) do
    # Get current body yaw for constraint handling
    body_yaw = Keyword.get(opts, :body_yaw) || get_current_body_yaw()

    # Normalize pose with defaults
    pose = normalize_pose(target_pose)

    # Call Pollen NIF
    case ReachyNif.inverse_kinematics(pose, body_yaw) do
      {:ok, radians_list} when is_list(radians_list) ->
        # Convert radians to motor ticks
        case Calibration.stewart_radians_to_positions(radians_list) do
          {:ok, positions} ->
            metadata = %{
              solver: :pollen,
              body_yaw: body_yaw,
              radians: radians_list
            }

            {:ok, positions, metadata}

          {:error, reason} ->
            {:error, {:calibration_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:ik_failed, reason}}
    end
  end

  @doc """
  Solve IK with automatic body yaw adjustment for constraint handling.

  When the head yaw exceeds the relative yaw limit (65°), this function
  computes the required body rotation to achieve the desired look direction.

  ## Parameters

  - `target_pose` - Desired head pose
  - `opts` - Options:
    - `:max_relative_yaw` - Max head-to-body yaw (default: 1.13 rad / 65°)
    - `:max_body_yaw` - Max body rotation (default: 2.79 rad / 160°)

  ## Returns

  - `{:ok, stewart_positions, body_yaw, metadata}`
  - `{:error, reason}`
  """
  @spec solve_safe(map(), keyword()) ::
          {:ok, %{non_neg_integer() => integer()}, float(), map()} | {:error, term()}
  def solve_safe(target_pose, opts \\ []) do
    current_body_yaw = Keyword.get(opts, :body_yaw) || get_current_body_yaw()
    max_relative_yaw = Keyword.get(opts, :max_relative_yaw, 1.13)
    max_body_yaw = Keyword.get(opts, :max_body_yaw, 2.79)

    pose = normalize_pose(target_pose)

    case ReachyNif.inverse_kinematics_safe(pose, current_body_yaw, max_relative_yaw, max_body_yaw) do
      {:ok, [adjusted_body_yaw | radians_list]} when length(radians_list) == 6 ->
        case Calibration.stewart_radians_to_positions(radians_list) do
          {:ok, positions} ->
            metadata = %{
              solver: :pollen_safe,
              original_body_yaw: current_body_yaw,
              adjusted_body_yaw: adjusted_body_yaw,
              body_adjustment: adjusted_body_yaw - current_body_yaw,
              radians: radians_list
            }

            {:ok, positions, adjusted_body_yaw, metadata}

          {:error, reason} ->
            {:error, {:calibration_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:ik_safe_failed, reason}}
    end
  end

  @impl Oira.Kinematics.Solver
  def reachable?(target_pose, opts \\ []) do
    body_yaw = Keyword.get(opts, :body_yaw) || get_current_body_yaw()
    pose = normalize_pose(target_pose)

    case ReachyNif.inverse_kinematics(pose, body_yaw) do
      {:ok, _radians} -> true
      {:error, _} -> false
    end
  end

  @impl Oira.Kinematics.Solver
  def motor_ids, do: @stewart_ids

  @doc """
  Forward kinematics: motor positions → head pose.

  Converts current motor positions to joint angles (radians),
  then calls the Pollen FK.
  """
  @spec forward_kinematics(keyword()) :: {:ok, map()} | {:error, term()}
  def forward_kinematics(opts \\ []) do
    body_yaw = Keyword.get(opts, :body_yaw) || get_current_body_yaw()

    case Calibration.stewart_positions_to_radians() do
      {:ok, radians_list} ->
        ReachyNif.forward_kinematics(radians_list, body_yaw)

      {:error, reason} ->
        {:error, {:positions_to_radians_failed, reason}}
    end
  end

  @doc """
  Get current head pose from motor positions.
  """
  @spec current_head_pose() :: {:ok, map()} | {:error, term()}
  def current_head_pose do
    forward_kinematics()
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp normalize_pose(pose) when is_map(pose) do
    %{
      x: Map.get(pose, :x, 0.0),
      y: Map.get(pose, :y, 0.0),
      z: Map.get(pose, :z, 0.0),
      roll: Map.get(pose, :roll, 0.0),
      pitch: Map.get(pose, :pitch, 0.0),
      yaw: Map.get(pose, :yaw, 0.0)
    }
  end

  defp get_current_body_yaw do
    case StateTable.get_position(@base_motor_id) do
      {:ok, position} ->
        case StateTable.get_home(@base_motor_id) do
          {:ok, home} ->
            Calibration.ticks_to_radians(position, home)

          :error ->
            0.0
        end

      :error ->
        0.0
    end
  end
end
