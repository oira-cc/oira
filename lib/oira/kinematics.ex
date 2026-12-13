defmodule Oira.Kinematics do
  @moduledoc """
  Pluggable kinematics for different robot types.

  This is the **BOUNDARY** between task-space and motor-space.
  Used only at import/export time, NOT during runtime.

  ## Philosophy

  "Transform at the boundary. Store motor ticks. Runtime stays pure."

  - Task-space: SE(3) matrices, radians (HuggingFace, AI, face tracking)
  - Motor-space: Dynamixel ticks 0-4095 (behaviors, runtime, body)

  Kinematics conversion happens ONCE at import/export, not during
  the 50Hz runtime loop.

  ## Configuration

      config :oira, :kinematics, Oira.Kinematics.ReachyMini

  ## Usage

      # At import (HuggingFace -> Behavior)
      {:ok, positions} = Kinematics.task_to_positions(hf_frame)

      # At export (Behavior -> HuggingFace)
      {:ok, task_frame} = Kinematics.positions_to_task(positions)

  ## HuggingFace Frame Format (task-space)

      %{
        "head" => [[4x4 SE(3) matrix]],
        "antennas" => [left_rad, right_rad],
        "body_yaw" => rad
      }

  ## Motor Positions (motor-space)

      %{
        10 => 2048,   # base
        11 => 2595,   # stewart_1
        ...
        17 => 466,    # antenna_L
        18 => 3460    # antenna_R
      }
  """

  @doc """
  Convert task-space frame to motor positions.

  Input: HuggingFace frame format (SE(3) matrix, radians)
  Output: Motor positions map (motor_id => ticks)
  """
  @callback task_to_positions(task_frame :: map()) ::
              {:ok, %{integer() => integer()}} | {:error, term()}

  @doc """
  Convert motor positions to task-space frame.

  Input: Motor positions map (motor_id => ticks)
  Output: HuggingFace frame format (SE(3) matrix, radians)
  """
  @callback positions_to_task(positions :: %{integer() => integer()}) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Get the configured kinematics implementation.

  Defaults to `Oira.Kinematics.ReachyMini`.
  """
  @spec impl() :: module()
  def impl do
    Application.get_env(:oira, :kinematics, Oira.Kinematics.ReachyMini)
  end

  @doc """
  Convert task-space frame to motor positions.

  Delegates to the configured implementation.
  """
  @spec task_to_positions(map()) :: {:ok, %{integer() => integer()}} | {:error, term()}
  def task_to_positions(frame), do: impl().task_to_positions(frame)

  @doc """
  Convert motor positions to task-space frame.

  Delegates to the configured implementation.
  """
  @spec positions_to_task(%{integer() => integer()}) :: {:ok, map()} | {:error, term()}
  def positions_to_task(positions), do: impl().positions_to_task(positions)
end
