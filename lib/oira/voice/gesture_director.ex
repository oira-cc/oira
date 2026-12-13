defmodule Oira.Voice.GestureDirector do
  @moduledoc """
  Pure functional per-sentence emotion choreographer & single-source-of-truth
  audio-envelope speech wobble for Reachy Mini.

  Separates **pure choreography decisions** (100% deterministic, zero I/O) from
  the thin **OTP motion & PubSub boundary**, shared identically across all three
  speech surfaces:

  1. Hands-free streaming voice (`Oira.Voice.RobotConversationLoop`)
  2. Full-duplex Realtime WebSocket (`Oira.Voice.RealtimeSession`)
  3. Web Chat showcase replies (`OiraWeb.ShowcaseLive`)

  Because `Oira.Motion.Manager` composes `primary_move (50 Hz recorded emotion)`
  + `:speech (live RMS speech wobble)` + `:face (XMOS DOA)` additively at 50 Hz,
  every spoken sentence seamlessly blends a real Pollen ONNX-selected emotion
  with syllable-locked head and antenna emphasis, then auto-resumes continuous
  50 Hz breathing the instant speech ends.
  """

  alias Oira.Body
  alias Oira.Motion.{EmotionCatalog, FullBodyPose, Manager}
  alias Oira.Sleep
  alias Phoenix.PubSub

  @topic "voice:gestures"
  @expressive_calm_moves ~w(understanding2 thoughtful2 helpful1 welcoming2 calming1)
  @high_confidence_repeat_threshold 0.85

  defstruct last_move: nil,
            calm_index: 0,
            sentences_choreographed: 0,
            history: []

  @type prediction :: %{
          optional(:move) => String.t() | nil,
          optional(:confidence) => number(),
          optional(:latency_ms) => number(),
          optional(:source) => atom() | String.t()
        }

  @type t :: %__MODULE__{
          last_move: String.t() | nil,
          calm_index: non_neg_integer(),
          sentences_choreographed: non_neg_integer(),
          history: [map()]
        }

  @doc "PubSub topic broadcasting live emotion transitions for the real-time HUD."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Create a fresh per-turn choreographer state."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      last_move: Keyword.get(opts, :last_move),
      calm_index: Keyword.get(opts, :calm_index, 0)
    }
  end

  @doc "Default rotating conversational moves used when ONNX predicts `:none` on factual speech."
  @spec expressive_calm_moves() :: [String.t()]
  def expressive_calm_moves, do: @expressive_calm_moves

  @doc """
  Choose the next physical emotion move for a single spoken sentence (`:say`) or
  human reaction (`:react`), avoiding monotonous back-to-back repeats while
  honoring high-confidence ONNX emotion predictions.

  Returns `{chosen_move_or_nil, updated_director}`.
  """
  @spec select_move(t(), prediction() | nil, keyword()) :: {String.t() | nil, t()}
  def select_move(%__MODULE__{} = director, pred, opts \\ []) do
    kind = Keyword.get(opts, :kind, :say)
    expressive? = Keyword.get(opts, :expressive?, kind == :say)
    pred = pred || %{}
    raw_move = normalize_move(Map.get(pred, :move))
    conf = (Map.get(pred, :confidence) || 0.0) * 1.0

    {chosen, next_calm_idx} =
      cond do
        is_binary(raw_move) and raw_move != director.last_move ->
          {raw_move, director.calm_index}

        is_binary(raw_move) and conf >= @high_confidence_repeat_threshold ->
          {raw_move, director.calm_index}

        is_binary(raw_move) and expressive? ->
          next_calm_move(director.calm_index, director.last_move)

        is_binary(raw_move) ->
          {raw_move, director.calm_index}

        expressive? ->
          next_calm_move(director.calm_index, director.last_move)

        true ->
          {nil, director.calm_index}
      end

    if is_binary(chosen) do
      entry = %{
        move: chosen,
        kind: kind,
        confidence: Float.round(if(chosen == raw_move, do: conf, else: max(conf, 0.5)), 4),
        latency_ms: Map.get(pred, :latency_ms, 0),
        source: Map.get(pred, :source, :rust_onnx)
      }

      updated = %{
        director
        | last_move: chosen,
          calm_index: next_calm_idx,
          sentences_choreographed: director.sentences_choreographed + 1,
          history: director.history ++ [entry]
      }

      {chosen, updated}
    else
      {nil, %{director | calm_index: next_calm_idx}}
    end
  end

  @doc """
  Estimate natural emotion duration (in seconds) matched to spoken sentence length.
  Short utterances stay crisp (~2.2 s); longer explanatory sentences breathe (~3.5–4.2 s).
  """
  @spec estimate_duration_s(String.t()) :: float()
  def estimate_duration_s(sentence) when is_binary(sentence) do
    words = sentence |> String.split(~r/\s+/, trim: true) |> length()
    Float.round(min(max(words * 0.38, 2.2), 4.2), 2)
  end

  def estimate_duration_s(_), do: 2.8

  @doc """
  Compute a lively, hardware-safe 50 Hz additive speech emphasis pose from
  `(time_seconds, normalized_energy)`.

  Shared by both `Oira.Motion.HeadWobbler` (WAV envelope) and
  `Oira.Voice.RealtimeSession` (live streaming PCM16 chunks) so voice motion
  feels consistent and expressive across every mode.
  """
  @spec speech_wobble_pose(number(), number()) :: FullBodyPose.t()
  def speech_wobble_pose(time_s, energy) when is_number(time_s) and is_number(energy) do
    t = time_s * 1.0
    amp = energy |> max(0.0) |> min(1.0)

    %FullBodyPose{
      head_z: Float.round(0.006 * amp * :math.sin(t * 8.5), 4),
      head_pitch: Float.round(-0.025 * amp + 0.115 * amp * :math.sin(t * 7.0), 4),
      head_roll: Float.round(0.085 * amp * :math.sin(t * 4.1), 4),
      head_yaw: Float.round(0.095 * amp * :math.cos(t * 3.0), 4),
      antenna_right: Float.round(0.24 * amp * :math.sin(t * 7.8), 4),
      antenna_left: Float.round(-0.24 * amp * :math.sin(t * 7.8), 4)
    }
  end

  @doc """
  Summarize a turn's choreographed `:say` history into telemetry fields
  (`move`, `confidence`, `latency_ms`, `source`, `sequence`).
  """
  @spec telemetry_summary(t()) :: map()
  def telemetry_summary(%__MODULE__{history: []}) do
    %{move: nil, confidence: 0.0, latency_ms: 0, source: :rust_onnx, sequence: []}
  end

  def telemetry_summary(%__MODULE__{history: history}) do
    last = List.last(history)
    total_ms = Enum.reduce(history, 0.0, fn e, acc -> acc + (e[:latency_ms] || 0) end)

    %{
      move: last.move,
      confidence: last.confidence,
      latency_ms: round(total_ms),
      source: last.source,
      sequence: Enum.map(history, & &1.move)
    }
  end

  # ===========================================================================
  # Thin Hardware & Live HUD Boundary
  # ===========================================================================

  @doc """
  Play or queue an allowlisted Pollen recorded emotion through `Oira.Motion.Manager`
  (only when armed & awake) and broadcast the live transition to `"voice:gestures"`
  so the LiveView HUD updates immediately on every sentence.
  """
  @spec perform(String.t() | nil, map(), keyword()) :: boolean()
  def perform(move_name, meta \\ %{}, opts \\ [])
  def perform(nil, _meta, _opts), do: false
  def perform("", _meta, _opts), do: false

  def perform(move_name, meta, opts) when is_binary(move_name) and is_map(meta) do
    mode = Keyword.get(opts, :mode, :play)
    max_dur_s = Keyword.get(opts, :max_duration_s, 3.2)
    kind = Keyword.get(opts, :kind, :say)

    broadcast_live_gesture(move_name, kind, meta)

    if motion_ready?() do
      case EmotionCatalog.load_move(move_name, max_duration_s: max_dur_s) do
        {:ok, move} ->
          case mode do
            :queue -> Manager.queue_move(move)
            _ -> Manager.play_move(move)
          end

          true

        _ ->
          false
      end
    else
      false
    end
  end

  @doc "Broadcast a live gesture transition for real-time HUD telemetry."
  @spec broadcast_live_gesture(String.t(), atom(), map()) :: :ok
  def broadcast_live_gesture(move_name, kind, meta \\ %{}) when is_binary(move_name) do
    if Process.whereis(Oira.PubSub) do
      payload = %{
        move: move_name,
        kind: kind,
        confidence: Map.get(meta, :confidence),
        latency_ms: round_ms(Map.get(meta, :latency_ms)),
        source: to_string(Map.get(meta, :source, :rust_onnx)),
        at_ms: System.system_time(:millisecond)
      }

      PubSub.broadcast(Oira.PubSub, @topic, {:live_gesture, payload})
    end

    :ok
  end

  # ===========================================================================
  # Pure Internal Helpers
  # ===========================================================================

  defp next_calm_move(idx, avoid_move) do
    total = length(@expressive_calm_moves)
    candidate = Enum.at(@expressive_calm_moves, rem(idx, total))

    if candidate == avoid_move and total > 1 do
      {Enum.at(@expressive_calm_moves, rem(idx + 1, total)), idx + 2}
    else
      {candidate, idx + 1}
    end
  end

  defp normalize_move(m) when is_binary(m) do
    case String.trim(m) do
      "" -> nil
      "none" -> nil
      clean -> clean
    end
  end

  defp normalize_move(_), do: nil

  defp motion_ready? do
    Body.armed_ready?() and Sleep.phase() == :awake and Process.whereis(Manager) != nil
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp round_ms(v) when is_number(v), do: round(v)
  defp round_ms(_), do: nil
end
