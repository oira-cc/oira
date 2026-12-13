defmodule Oira.Motion.Move do
  @moduledoc """
  Behaviour for time-parameterized movements.

  All moves implement `evaluate/2` which returns a `FullBodyPose` at time `t`.
  This abstraction enables:
  - RecordedMoves (from HuggingFace datasets)
  - Procedural moves (breathing, goto, emotion)
  - Custom animations

  ## Design

  Following the Python reachy_mini pattern, moves are pure functions of time:

      pose = Move.evaluate(move, t)

  The move system doesn't know about hardware or control loops - it just
  computes poses. The caller is responsible for sending poses to actuators.

  ## Duration

  Moves can have:
  - Fixed duration (dances, emotions) - returns float
  - Infinite duration (breathing, face tracking) - returns `:infinity`

  ## Sound

  Moves may have associated audio (sound effects, speech).
  The `sound_path/1` callback returns the path or `nil`.

  ## Example Implementation

      defmodule MyCustomMove do
        use Oira.Motion.Move

        defstruct [:amplitude, :frequency]

        @impl true
        def duration(_move), do: 5.0  # 5 second move

        @impl true
        def evaluate(%__MODULE__{} = move, t) do
          offset = move.amplitude * :math.sin(2 * :math.pi * move.frequency * t)
          %Oira.Motion.FullBodyPose{head_pitch: offset}
        end
      end

  """

  alias Oira.Motion.FullBodyPose

  @type duration :: float() | :infinity

  @doc """
  Returns the duration of the move in seconds.

  Return `:infinity` for continuous moves (breathing, tracking).
  """
  @callback duration(move :: struct()) :: duration()

  @doc """
  Evaluates the move at time `t` (seconds since move started).

  Returns the pose at that instant. The implementation should be a
  pure function - same `t` always returns same pose.
  """
  @callback evaluate(move :: struct(), t :: float()) :: FullBodyPose.t()

  @doc """
  Returns the path to an associated sound file, or `nil`.

  Sound is played concurrently with the move.
  """
  @callback sound_path(move :: struct()) :: Path.t() | nil

  @optional_callbacks sound_path: 1

  defmacro __using__(_opts) do
    quote do
      @behaviour Oira.Motion.Move

      @doc false
      def sound_path(_move), do: nil

      defoverridable sound_path: 1
    end
  end

  @doc """
  Evaluates a move at time `t`.

  Delegates to the move's struct module.

  ## Examples

      iex> move = %BreathingMove{frequency: 0.1}
      iex> pose = Move.evaluate(move, 2.5)
      %FullBodyPose{...}

  """
  @spec evaluate(struct(), float()) :: FullBodyPose.t()
  def evaluate(%{__struct__: module} = move, t) do
    module.evaluate(move, t)
  end

  @doc """
  Returns the duration of a move.

  ## Examples

      iex> move = %GotoMove{duration: 1.5}
      iex> Move.duration(move)
      1.5

      iex> move = %BreathingMove{}
      iex> Move.duration(move)
      :infinity

  """
  @spec duration(struct()) :: duration()
  def duration(%{__struct__: module} = move) do
    module.duration(move)
  end

  @doc """
  Returns the sound path for a move, or `nil`.

  ## Examples

      iex> move = %RecordedMove{sound_path: "/path/to/sound.wav"}
      iex> Move.sound_path(move)
      "/path/to/sound.wav"

  """
  @spec sound_path(struct()) :: Path.t() | nil
  def sound_path(%{__struct__: module} = move) do
    if function_exported?(module, :sound_path, 1) do
      module.sound_path(move)
    else
      nil
    end
  end

  @doc """
  Checks if a move is complete at time `t`.

  ## Examples

      iex> move = %GotoMove{duration: 1.0}
      iex> Move.complete?(move, 0.5)
      false

      iex> Move.complete?(move, 1.5)
      true

      iex> Move.complete?(%BreathingMove{}, 100.0)
      false  # Infinite moves never complete

  """
  @spec complete?(struct(), float()) :: boolean()
  def complete?(move, t) do
    case duration(move) do
      :infinity -> false
      d -> t >= d
    end
  end

  @doc """
  Returns remaining time for a move at time `t`.

  Returns `:infinity` for infinite-duration moves.

  ## Examples

      iex> move = %GotoMove{duration: 2.0}
      iex> Move.remaining(move, 0.5)
      1.5

      iex> Move.remaining(move, 3.0)
      0.0

  """
  @spec remaining(struct(), float()) :: float() | :infinity
  def remaining(move, t) do
    case duration(move) do
      :infinity -> :infinity
      d -> max(0.0, d - t)
    end
  end
end
