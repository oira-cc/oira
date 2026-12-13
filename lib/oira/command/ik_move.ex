defmodule Oira.Command.IKMove do
  @moduledoc """
  Command that moves the Stewart platform to a target pose using IK.

  ## Architecture Integration

  This command bridges the kinematics layer with the command layer:

  ```
  IKMove.execute(%{pose: pose, duration_ms: 2000})
      ↓
  PollenSolver.solve(pose) → motor positions
      ↓
  Interpolate.execute(%{targets: positions, duration_ms: 2000})
      ↓
  Smooth motion via Actuators
  ```

  ## Usage

      Runtime.execute(IKMove, %{
        pose: %{pitch: 0.1, yaw: 0.2},
        duration_ms: 2000
      })

  ## With Body Coordination

      Runtime.execute(IKMove, %{
        pose: %{pitch: 0.1, yaw: 0.8},
        duration_ms: 2000,
        coordinated: true  # Adjusts body yaw if needed
      })
  """

  @behaviour Oira.Command

  alias Oira.Kinematics.PollenSolver
  alias Oira.Command.Interpolate

  require Logger

  @default_duration_ms 1000
  @default_steps 50

  @impl true
  def execute(%{pose: pose} = args) do
    duration_ms = Map.get(args, :duration_ms, @default_duration_ms)
    steps = Map.get(args, :steps, @default_steps)
    coordinated = Map.get(args, :coordinated, false)

    Logger.info("[IKMove] Moving to pose: #{inspect(pose)}, duration: #{duration_ms}ms")

    # Choose solver mode based on coordination
    ik_result =
      if coordinated do
        PollenSolver.solve_safe(pose)
      else
        case PollenSolver.solve(pose, %{}, []) do
          {:ok, positions, meta} -> {:ok, positions, nil, meta}
          {:error, reason} -> {:error, reason}
        end
      end

    case ik_result do
      {:ok, stewart_positions, body_yaw_adjustment, meta} ->
        Logger.debug("[IKMove] IK solved: #{inspect(stewart_positions)}")

        # If coordinated and body needs to move, add body motor
        targets =
          if coordinated && body_yaw_adjustment != nil do
            # Convert body yaw to ticks (motor 10)
            case body_yaw_to_ticks(body_yaw_adjustment) do
              {:ok, body_ticks} ->
                Map.put(stewart_positions, 10, body_ticks)

              :error ->
                stewart_positions
            end
          else
            stewart_positions
          end

        # Execute via Interpolate command for smooth motion
        Interpolate.execute(%{
          targets: targets,
          duration_ms: duration_ms,
          steps: steps
        })

        Logger.info("[IKMove] Motion complete, meta: #{inspect(meta)}")
        :ok

      {:error, reason} ->
        Logger.error("[IKMove] IK failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl true
  def validate(%{pose: pose}) when is_map(pose) do
    # Check that pose has at least one orientation component
    has_orientation =
      Map.has_key?(pose, :pitch) or
        Map.has_key?(pose, :yaw) or
        Map.has_key?(pose, :roll)

    has_position =
      Map.has_key?(pose, :x) or
        Map.has_key?(pose, :y) or
        Map.has_key?(pose, :z)

    if has_orientation or has_position do
      # Check if solver is initialized
      if PollenSolver.initialized?() do
        :ok
      else
        {:error, :solver_not_initialized}
      end
    else
      {:error, :empty_pose}
    end
  end

  def validate(_), do: {:error, :invalid_args}

  @impl true
  def cancel do
    # Delegate to Interpolate's cancel
    Interpolate.cancel()
  end

  # Convert body yaw (radians) to motor 10 ticks
  defp body_yaw_to_ticks(body_yaw) do
    alias Oira.Motor.StateTable
    alias Oira.Kinematics.Calibration

    case StateTable.get_home(10) do
      {:ok, home} ->
        ticks = Calibration.radians_to_ticks(body_yaw, home)
        {:ok, ticks}

      :error ->
        :error
    end
  end
end
