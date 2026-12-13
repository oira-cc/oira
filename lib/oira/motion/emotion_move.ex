defmodule Oira.Motion.EmotionMove do
  @moduledoc """
  Simple emotion expressed as a static pose held for a duration.

  For quick emotional expressions that don't require complex animation.
  For animated emotions, use `RecordedMove` with emotion datasets.

  ## Usage

      # Create an emotion move
      move = %EmotionMove{
        pose: %FullBodyPose{head_pitch: 0.1, antenna_left: 0.5},
        hold_duration: 2.0
      }

      # Evaluate - always returns the same pose
      pose = Move.evaluate(move, 0.5)  # Same as Move.evaluate(move, 1.5)

  """

  use Oira.Motion.Move

  alias Oira.Motion.FullBodyPose

  @type t :: %__MODULE__{
          pose: FullBodyPose.t(),
          hold_duration: float()
        }

  defstruct pose: nil,
            hold_duration: 2.0

  @doc """
  Creates a new emotion move.

  ## Options

  - `:pose` - The pose to hold (required)
  - `:hold_duration` - How long to hold in seconds (default: 2.0)

  ## Examples

      move = EmotionMove.new(
        pose: %FullBodyPose{head_pitch: 0.1},
        hold_duration: 3.0
      )

  """
  @spec new(keyword()) :: t()
  def new(opts) do
    pose = Keyword.get(opts, :pose, FullBodyPose.neutral())
    struct(__MODULE__, Keyword.put(opts, :pose, pose))
  end

  @impl true
  def duration(%__MODULE__{hold_duration: d}), do: d

  @impl true
  def evaluate(%__MODULE__{pose: pose}, _t), do: pose
end

defimpl Inspect, for: Oira.Motion.EmotionMove do
  def inspect(move, _opts) do
    duration = Float.round(move.hold_duration, 1)
    "#EmotionMove<#{duration}s>"
  end
end
