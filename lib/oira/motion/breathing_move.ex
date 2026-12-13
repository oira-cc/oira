defmodule Oira.Motion.BreathingMove do
  @moduledoc """
  Continuous breathing animation with smooth interpolation.

  The breathing animation creates subtle, lifelike movements:
  - Z-axis oscillation (head bobs up and down)
  - Antenna counter-sway (natural, organic feel)

  ## Phases

  1. **Interpolation Phase** (0 to `interpolation_duration`):
     Smoothly transitions from `start_pose` to neutral

  2. **Breathing Phase** (after interpolation):
     Continuous sinusoidal oscillation from neutral

  ## Parameters

  Default parameters match the Python reachy_mini implementation:
  - Z amplitude: 5mm (0.005m)
  - Breathing frequency: 0.1 Hz (6 breaths per minute)
  - Antenna sway: ~15 degrees (0.26 rad)
  - Antenna frequency: 0.5 Hz

  ## Usage

      # Simple breathing from neutral
      breathing = BreathingMove.new()

      # Breathing with custom start pose and parameters
      breathing = BreathingMove.new(
        start_pose: current_pose,
        interpolation_duration: 0.5,
        breathing_frequency: 0.15
      )

      # Evaluate at time t
      pose = Move.evaluate(breathing, 2.5)

  """

  use Oira.Motion.Move

  alias Oira.Motion.FullBodyPose

  @type t :: %__MODULE__{
          start_pose: FullBodyPose.t(),
          interpolation_duration: float(),
          breathing_z_amplitude: float(),
          breathing_frequency: float(),
          antenna_sway_amplitude: float(),
          antenna_frequency: float()
        }

  defstruct start_pose: nil,
            interpolation_duration: 1.0,
            breathing_z_amplitude: 0.005,
            breathing_frequency: 0.1,
            antenna_sway_amplitude: 0.26,
            antenna_frequency: 0.5

  @doc """
  Creates a new breathing move.

  ## Options

  - `:start_pose` - Starting pose for interpolation (default: neutral)
  - `:interpolation_duration` - Time to transition to neutral (default: 1.0s)
  - `:breathing_z_amplitude` - Z-axis amplitude in meters (default: 0.005)
  - `:breathing_frequency` - Breathing rate in Hz (default: 0.1)
  - `:antenna_sway_amplitude` - Antenna sway in radians (default: 0.26)
  - `:antenna_frequency` - Antenna sway rate in Hz (default: 0.5)

  ## Examples

      # Default breathing
      iex> BreathingMove.new()
      %BreathingMove{start_pose: %FullBodyPose{}, ...}

      # Custom breathing from current pose
      iex> BreathingMove.new(start_pose: current, breathing_frequency: 0.15)
      %BreathingMove{start_pose: current, breathing_frequency: 0.15, ...}

  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    start_pose = Keyword.get(opts, :start_pose, FullBodyPose.neutral())
    struct(__MODULE__, Keyword.put(opts, :start_pose, start_pose))
  end

  @impl true
  def duration(_move), do: :infinity

  @impl true
  def evaluate(%__MODULE__{} = move, t) do
    if t < move.interpolation_duration do
      # Phase 1: Smooth transition to neutral
      progress = t / move.interpolation_duration
      # Use ease-out for natural deceleration
      eased_progress = ease_out_quad(progress)
      FullBodyPose.interpolate(move.start_pose, FullBodyPose.neutral(), eased_progress)
    else
      # Phase 2: Continuous breathing oscillation
      breathing_time = t - move.interpolation_duration

      # Z-axis breathing (gentle up/down)
      z_offset =
        move.breathing_z_amplitude *
          :math.sin(2 * :math.pi * move.breathing_frequency * breathing_time)

      # Antenna counter-sway (opposite directions for natural look)
      antenna_sway =
        move.antenna_sway_amplitude *
          :math.sin(2 * :math.pi * move.antenna_frequency * breathing_time)

      %FullBodyPose{
        head_z: z_offset,
        antenna_left: antenna_sway,
        antenna_right: -antenna_sway
      }
    end
  end

  # Quadratic ease-out: decelerates towards the end
  defp ease_out_quad(t), do: t * (2 - t)
end

defimpl Inspect, for: Oira.Motion.BreathingMove do
  def inspect(move, _opts) do
    z_mm = Float.round(move.breathing_z_amplitude * 1000, 1)
    freq = move.breathing_frequency
    "#BreathingMove<z=#{z_mm}mm @#{freq}Hz>"
  end
end
