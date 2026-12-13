defmodule Oira.Voice.TurnMachine do
  @moduledoc """
  Pure, immutable state machine for real-time
  full-duplex turn-taking and instant barge-in.

  Zero processes, zero I/O: `Oira.Voice.TurnCoordinator` executes the pure
  action list emitted by `transition/3` and filters every async LLM/TTS chunk
  through `accept_chunk?/2`.

  ## States

  - `:idle` — Waiting for speech or text input
  - `:listening` — Capturing user utterance (VAD active / mic open)
  - `:thinking` — Waiting for `Oira.Brain` streaming tokens
  - `:speaking` — Streaming `Oira.Voice.TTS` audio output

  ## Formally Verified Invariants (`test/laws/turn_machine_law_test.exs`)

  1. **Instant Barge-In**: From `:speaking`, `:barge_in` or `:speech_start` ALWAYS
     transitions to `:listening`, increments `turn_id` by 1, and emits both
     `:stop_tts` and `:cancel_brain`.
  2. **Monotonic Turn IDs**: `next_turn_id >= turn_id` for every valid state/event.
  3. **Stale Chunk Rejection**: `accept_chunk?(current_turn_id, chunk_turn_id)` is
     `false` whenever `chunk_turn_id < current_turn_id` (preventing stale audio
     from leaking out after a barge-in).
  4. **Clean Cancel/Error**: `:cancel` or `:error` from `:speaking` or `:thinking`
     ALWAYS returns to `:idle`, increments `turn_id`, and stops TTS & Brain.
  """

  @type phase :: :idle | :listening | :thinking | :speaking
  @type event ::
          :speech_start
          | :speech_end
          | :reply_ready
          | :tts_done
          | :barge_in
          | :cancel
          | :error
          | :reset
  @type action ::
          :start_listening
          | :start_brain
          | :start_speaking
          | :stop_tts
          | :cancel_brain
          | :prosody_idle
          | :prosody_listening
          | :prosody_thinking
          | :prosody_speaking
          | :prosody_interrupted

  @doc """
  Check if `phase` is a valid turn state.
  """
  @spec valid_phase?(term()) :: boolean()
  def valid_phase?(:idle), do: true
  def valid_phase?(:listening), do: true
  def valid_phase?(:thinking), do: true
  def valid_phase?(:speaking), do: true
  def valid_phase?(_), do: false

  @doc """
  Check if `event` is a valid turn event.
  """
  @spec valid_event?(term()) :: boolean()
  def valid_event?(:speech_start), do: true
  def valid_event?(:speech_end), do: true
  def valid_event?(:reply_ready), do: true
  def valid_event?(:tts_done), do: true
  def valid_event?(:barge_in), do: true
  def valid_event?(:cancel), do: true
  def valid_event?(:error), do: true
  def valid_event?(:reset), do: true
  def valid_event?(_), do: false

  @doc """
  Pure state transition: `{next_phase, next_turn_id, actions}`.
  """
  @spec transition(phase(), non_neg_integer(), event()) :: {phase(), non_neg_integer(), [action()]}
  # Instant barge-in while speaking (either explicit :barge_in or VAD :speech_start)
  def transition(:speaking, turn_id, :barge_in) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_interrupted, :start_listening]}
  end

  def transition(:speaking, turn_id, :speech_start) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_interrupted, :start_listening]}
  end

  # Interrupt while thinking
  def transition(:thinking, turn_id, :barge_in) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_interrupted, :start_listening]}
  end

  def transition(:thinking, turn_id, :speech_start) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_interrupted, :start_listening]}
  end

  # Normal conversational flow
  def transition(:idle, turn_id, :speech_start) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:start_listening, :prosody_listening]}
  end

  def transition(:listening, turn_id, :speech_end) when is_integer(turn_id) and turn_id >= 0 do
    {:thinking, turn_id, [:start_brain, :prosody_thinking]}
  end

  def transition(:thinking, turn_id, :reply_ready) when is_integer(turn_id) and turn_id >= 0 do
    {:speaking, turn_id, [:start_speaking, :prosody_speaking]}
  end

  def transition(:speaking, turn_id, :tts_done) when is_integer(turn_id) and turn_id >= 0 do
    {:idle, turn_id, [:prosody_idle]}
  end

  # Cancel / error / reset always halt active output and invalidate stale turn chunks
  def transition(:speaking, turn_id, event)
      when event in [:cancel, :error, :reset] and is_integer(turn_id) and turn_id >= 0 do
    {:idle, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_idle]}
  end

  def transition(:thinking, turn_id, event)
      when event in [:cancel, :error, :reset] and is_integer(turn_id) and turn_id >= 0 do
    {:idle, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_idle]}
  end

  def transition(:listening, turn_id, event)
      when event in [:cancel, :error, :reset] and is_integer(turn_id) and turn_id >= 0 do
    {:idle, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_idle]}
  end

  def transition(:idle, turn_id, :barge_in) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :start_listening, :prosody_listening]}
  end

  def transition(:listening, turn_id, :barge_in) when is_integer(turn_id) and turn_id >= 0 do
    {:listening, turn_id + 1, [:stop_tts, :cancel_brain, :start_listening, :prosody_listening]}
  end

  # Idempotent no-op for remaining valid phase/event combinations (e.g., :tts_done when already :idle)
  def transition(phase, turn_id, event)
      when is_integer(turn_id) and turn_id >= 0 do
    if valid_phase?(phase) and valid_event?(event) do
      {phase, turn_id, []}
    else
      {:idle, turn_id + 1, [:stop_tts, :cancel_brain, :prosody_idle]}
    end
  end

  @doc """
  Check whether an emitted action list contains a given action.
  Pure recursive helper.
  """
  @spec has_action?([action()], action()) :: boolean()
  def has_action?([], _target), do: false
  def has_action?([h | _t], target) when h === target, do: true
  def has_action?([_h | t], target), do: has_action?(t, target)

  @doc """
  Returns `true` iff an asynchronous audio or brain chunk belongs to the
  currently active turn (`chunk_turn_id === current_turn_id`).
  Stale chunks from interrupted turns are ALWAYS dropped.
  """
  @spec accept_chunk?(non_neg_integer(), non_neg_integer()) :: boolean()
  def accept_chunk?(current_turn_id, chunk_turn_id)
      when is_integer(current_turn_id) and is_integer(chunk_turn_id) do
    chunk_turn_id === current_turn_id
  end
end
