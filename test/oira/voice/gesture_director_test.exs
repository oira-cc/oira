defmodule Oira.Voice.GestureDirectorTest do
  use ExUnit.Case, async: true

  alias Oira.Motion.HeadWobbler
  alias Oira.Voice.{GestureDirector, SentenceStreamer}
  alias OiraWeb.ShowcaseLive

  describe "pure per-sentence emotion choreography" do
    test "selects ONNX moves, avoids low-confidence repeats, and rotates calm moves on factual speech" do
      dir0 = GestureDirector.new()

      # Sentence 1: high-confidence ONNX emotion
      {m1, dir1} =
        GestureDirector.select_move(dir0, %{move: "welcoming2", confidence: 0.96, latency_ms: 52.0, source: :rust_onnx},
          kind: :say
        )

      assert m1 == "welcoming2"

      # Sentence 2: factual sentence where ONNX returns nil ("none") -> rotates calm conversational move
      {m2, dir2} =
        GestureDirector.select_move(dir1, %{move: nil, confidence: 0.01, latency_ms: 48.0, source: :rust_onnx},
          kind: :say
        )

      assert m2 in GestureDirector.expressive_calm_moves()
      assert m2 != m1

      # Sentence 3: another factual sentence -> never repeats sentence 2!
      {m3, dir3} =
        GestureDirector.select_move(dir2, %{move: nil, confidence: 0.02, latency_ms: 45.0, source: :rust_onnx},
          kind: :say
        )

      assert m3 in GestureDirector.expressive_calm_moves()
      assert m3 != m2

      # Sentence 4: low-confidence duplicate of m3 -> swaps to a distinct move
      {m4, dir4} =
        GestureDirector.select_move(dir3, %{move: m3, confidence: 0.55, latency_ms: 50.0, source: :rust_onnx},
          kind: :say
        )

      assert m4 != m3

      # Sentence 5: high-confidence (>= 0.85) repeat is honored when genuinely strong
      {m5, dir5} =
        GestureDirector.select_move(dir4, %{move: m4, confidence: 0.94, latency_ms: 41.0, source: :rust_onnx},
          kind: :say
        )

      assert m5 == m4

      summary = GestureDirector.telemetry_summary(dir5)
      assert summary.move == m5
      assert length(summary.sequence) == 5
      assert summary.latency_ms == 236
    end

    test ":react head stays calmly attentive when ONNX returns nil" do
      dir = GestureDirector.new()

      assert {nil, _} =
               GestureDirector.select_move(dir, %{move: nil, confidence: 0.01, latency_ms: 40.0}, kind: :react)

      assert {"amazed1", _} =
               GestureDirector.select_move(dir, %{move: "amazed1", confidence: 0.92, latency_ms: 40.0}, kind: :react)
    end

    test "estimate_duration_s scales naturally with sentence length" do
      assert GestureDirector.estimate_duration_s("Hi!") == 2.2
      assert GestureDirector.estimate_duration_s("Elixir runs hundreds of isolated actors smoothly.") > 2.2
      assert GestureDirector.estimate_duration_s(String.duplicate("word ", 40)) == 4.2
    end

    test "speech_wobble_pose is single source of truth shared with HeadWobbler and stays within hardware limits" do
      pose = GestureDirector.speech_wobble_pose(0.4, 1.0)
      assert pose == HeadWobbler.wobble_pose(400, 1.0)
      assert abs(pose.head_pitch) <= 0.25
      assert abs(pose.head_roll) <= 0.15
      assert abs(pose.head_yaw) <= 0.15
      assert abs(pose.antenna_left) <= 0.35
      assert abs(pose.antenna_right) <= 0.35
    end
  end

  describe "SentenceStreamer parallel prepare_fn + audio-locked 4-arity play_fn" do
    test "runs prepare_fn concurrently with synth_fn and delivers per-sentence metadata in exact order" do
      parent = self()

      {:ok, metrics} =
        SentenceStreamer.run_pipelined(
          stream_fn: fn on_chunk ->
            on_chunk.("Hello from Elixir OTP! ")
            on_chunk.("Every sentence gets its own emotion.")
            {:ok, %{text: "Hello from Elixir OTP! Every sentence gets its own emotion."}}
          end,
          prepare_fn: fn sentence ->
            if String.contains?(sentence, "Hello"), do: %{move: "welcoming2"}, else: %{move: "thoughtful2"}
          end,
          synth_fn: fn sentence -> {:ok, "WAV:" <> sentence} end,
          play_fn: fn sentence, wav, idx, meta ->
            send(parent, {:played_sentence, idx, sentence, wav, meta})
          end
        )

      assert metrics.sentences_played == 2
      assert_received {:played_sentence, 0, "Hello from Elixir OTP!", "WAV:Hello from Elixir OTP!", %{move: "welcoming2"}}

      assert_received {:played_sentence, 1, "Every sentence gets its own emotion.",
                       "WAV:Every sentence gets its own emotion.", %{move: "thoughtful2"}}
    end
  end

  describe "ShowcaseLive live gesture HUD integration" do
    test "pipeline_hud reflects live per-sentence gesture transitions immediately" do
      rt_cfg = %{mode: :openai_realtime, active_model_label: "gpt-realtime", active_voice: "marin", active_sample_rate: 24_000}
      rt_st = %{connected?: true, status: :connected, model_label: "gpt-realtime", voice: "marin", sample_rate: 24_000}
      hf_stack = %{active: true, stt_model: "Qwen/Qwen3-ASR-1.7B", brain_model: "google/gemma-4-26B-A4B-it", tts_model: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice", tts_voice: "Aiden"}
      live = %{move: "amazed1", latency_ms: 51, kind: :say, source: "rust_onnx"}

      rt_hud = ShowcaseLive.pipeline_hud(rt_cfg, rt_st, hf_stack, nil, live)
      assert rt_hud.gesture_label == "amazed1"
      assert rt_hud.gesture_ms == 51

      hf_hud = ShowcaseLive.pipeline_hud(%{mode: :hf_router}, %{connected?: false}, hf_stack, nil, live)
      assert hf_hud.gesture_label == "amazed1"
      assert hf_hud.gesture_ms == 51
    end
  end
end
