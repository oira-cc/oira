defmodule Oira.Voice.RealtimeTest do
  use ExUnit.Case, async: true

  alias Oira.Voice.{RealtimeConfig, RealtimeProtocol}

  describe "RealtimeConfig persistence & secret safety" do
    test "saves OpenAI and Custom configs with 0600 permissions and masks keys in public_status" do
      tmp = Path.join(System.tmp_dir!(), "oira_rt_cfg_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(tmp) end)

      # Default is $0 Hugging Face Cloud router
      st0 = RealtimeConfig.public_status(data_dir: tmp)
      assert st0.mode == :hf_router
      assert st0.realtime_mode? == false

      # Save OpenAI Realtime config
      {:ok, st1} =
        RealtimeConfig.save(
          %{
            "mode" => "openai_realtime",
            "openai_api_key" => "mock_openai_key_1234567890abcd",
            "openai_voice" => "cedar"
          },
          data_dir: tmp
        )

      assert st1.mode == :openai_realtime
      assert st1.realtime_mode? == true
      assert st1.openai_key_configured == true
      assert st1.openai_key_preview == "mock…abcd"
      refute inspect(st1) =~ "1234567890"

      # Verify strict 0600 file permissions
      path = RealtimeConfig.config_path(data_dir: tmp)
      {:ok, stat} = File.stat(path)
      assert Bitwise.band(stat.mode, 0o777) == 0o600

      {:ok, conn_spec} = RealtimeConfig.resolve_connection(data_dir: tmp)
      assert conn_spec.mode == :openai_realtime
      assert conn_spec.sample_rate == 24_000
      assert conn_spec.native_rate == false
      assert conn_spec.voice == "cedar"
      assert conn_spec.token == "mock_openai_key_1234567890abcd"

      # Switch to Custom Realtime WS (e.g. local HF / Pollen S2S backend at 16 kHz native)
      {:ok, st2} =
        RealtimeConfig.save(
          %{
            "mode" => "custom_realtime",
            "custom_url" => "ws://192.168.1.50:8765/v1/realtime",
            "custom_sample_rate" => "16000",
            "custom_voice" => "Aiden"
          },
          data_dir: tmp
        )

      assert st2.mode == :custom_realtime
      {:ok, custom_spec} = RealtimeConfig.resolve_connection(data_dir: tmp)
      assert custom_spec.url == "ws://192.168.1.50:8765/v1/realtime"
      assert custom_spec.sample_rate == 16_000
      assert custom_spec.native_rate == true
      assert custom_spec.voice == "Aiden"
    end

    test "rejects invalid URL schemes" do
      tmp = Path.join(System.tmp_dir!(), "oira_rt_bad_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(tmp) end)

      assert {:error, :invalid_custom_url} =
               RealtimeConfig.save(%{"custom_url" => "ftp://bad.example/rt"}, data_dir: tmp)
    end
  end

  describe "RealtimeProtocol GA & Hugging Face S2S compatibility" do
    test "encodes OpenAI 24 kHz and HF native 16 kHz session.update payloads cleanly" do
      oa =
        RealtimeProtocol.encode_session_update(
          language: "en",
          voice: "marin",
          sample_rate: 24_000,
          native_rate: false,
          mcp_tools: [%{name: "get_weather", description: "Check weather", parameters: %{"type" => "object"}}]
        )
        |> Jason.decode!()

      assert oa["type"] == "session.update"
      assert oa["session"]["type"] == "realtime"
      assert oa["session"]["audio"]["input"]["format"] == %{"type" => "audio/pcm", "rate" => 24_000}
      assert oa["session"]["audio"]["input"]["noise_reduction"] == %{"type" => "far_field"}
      assert oa["session"]["audio"]["input"]["turn_detection"]["threshold"] == 0.45
      assert oa["session"]["audio"]["output"]["voice"] == "marin"
      tool_names = Enum.map(oa["session"]["tools"], & &1["name"])
      assert "look_at_camera" in tool_names
      assert "get_weather" in tool_names

      # HF / Pollen native 16 kHz rate=null extension
      hf =
        RealtimeProtocol.encode_session_update(
          mode: :custom_realtime,
          language: "es",
          voice: "Aiden",
          sample_rate: 16_000,
          native_rate: true
        )
        |> Jason.decode!()

      assert hf["session"]["audio"]["input"]["format"] == %{"type" => "audio/pcm", "rate" => nil}
      refute Map.has_key?(hf["session"]["audio"]["input"], "noise_reduction")
      assert hf["session"]["audio"]["output"]["voice"] == "Aiden"
    end

    test "apply_pcm_gain boosts quiet XMOS audio with saturation clamp and non-Latin ASR filter preserves EN/ES" do
      pcm = <<100::little-signed-16, -200::little-signed-16, 10_000::little-signed-16, -10_000::little-signed-16>>
      boosted = Oira.Voice.RealtimeSession.apply_pcm_gain(pcm, 6.0)
      assert boosted == <<600::little-signed-16, -1200::little-signed-16, 32_767::little-signed-16, -32_768::little-signed-16>>

      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("谢谢。")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("嗯")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("Слышь.")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("Привет")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("مرحبا")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("नमस्ते")
      assert Oira.Voice.RobotConversationLoop.non_latin_hallucination?("안녕")
      refute Oira.Voice.RobotConversationLoop.non_latin_hallucination?("Hello Oira!")
      refute Oira.Voice.RobotConversationLoop.non_latin_hallucination?("¿Hola, cómo estás? ¡Qué emoción!")
    end

    test "echo_guarded? and playback timers stay accurate under negative BEAM monotonic_time epochs" do
      neg_now = -576_460_079_920

      # Never drop mic frames when idle & echo_guard_until_ms is nil under negative monotonic clock!
      refute Oira.Voice.RealtimeSession.echo_guarded?(false, nil, neg_now)
      assert Oira.Voice.RealtimeSession.echo_guarded?(true, nil, neg_now)
      assert Oira.Voice.RealtimeSession.echo_guarded?(false, neg_now + 380, neg_now)
      refute Oira.Voice.RealtimeSession.echo_guarded?(false, neg_now - 1, neg_now)

      # Playback end & remaining timer stay relative to negative monotonic epoch (never ~18 years!)
      ends_at = Oira.Voice.RealtimeSession.next_playback_end_ms(nil, neg_now, 40)
      assert ends_at == neg_now + 40
      ends_at2 = Oira.Voice.RealtimeSession.next_playback_end_ms(ends_at, neg_now + 10, 40)
      assert ends_at2 == neg_now + 80
      assert Oira.Voice.RealtimeSession.remaining_playback_ms(ends_at2, neg_now + 20, 380) == 440
      assert Oira.Voice.RealtimeSession.remaining_playback_ms(nil, neg_now, 380) == 380
    end

    test "decodes GA & beta audio deltas, VAD, transcripts, tool calls, and HF latency metadata" do
      pcm = <<1, 2, 3, 4, 5, 6>>
      b64 = Base.encode64(pcm)

      assert :speech_started ==
               RealtimeProtocol.decode_event(Jason.encode!(%{"type" => "input_audio_buffer.speech_started"}))

      assert :speech_stopped ==
               RealtimeProtocol.decode_event(Jason.encode!(%{"type" => "input_audio_buffer.speech_stopped"}))

      assert {:audio_delta, ^pcm} =
               RealtimeProtocol.decode_event(Jason.encode!(%{"type" => "response.output_audio.delta", "delta" => b64}))

      assert {:audio_delta, ^pcm} =
               RealtimeProtocol.decode_event(Jason.encode!(%{"type" => "response.audio.delta", "delta" => b64}))

      assert {:user_transcript, "Hello Oira"} ==
               RealtimeProtocol.decode_event(
                 Jason.encode!(%{
                   "type" => "conversation.item.input_audio_transcription.completed",
                   "transcript" => "  Hello Oira "
                 })
               )

      assert {:function_call, "call_1", "look_at_camera", "{}"} ==
               RealtimeProtocol.decode_event(
                 Jason.encode!(%{
                   "type" => "response.function_call_arguments.done",
                   "call_id" => "call_1",
                   "name" => "look_at_camera",
                   "arguments" => "{}"
                 })
               )

      assert {:response_done, %{status: "completed", turn_latency: %{"ttfa_ms" => 310}}} ==
               RealtimeProtocol.decode_event(
                 Jason.encode!(%{
                   "type" => "response.done",
                   "response" => %{
                     "status" => "completed",
                     "metadata" => %{"speech_to_speech.turn_latency" => %{"ttfa_ms" => 310}}
                   }
                 })
               )
    end

    test "parses ws:// and wss:// targets accurately" do
      assert {:ok, %{http_scheme: :https, ws_scheme: :wss, host: "api.openai.com", port: 443, path: "/v1/realtime?model=gpt-realtime"}} =
               RealtimeProtocol.parse_ws_target("wss://api.openai.com/v1/realtime?model=gpt-realtime")

      assert {:ok, %{http_scheme: :http, ws_scheme: :ws, host: "192.168.1.50", port: 8765, path: "/v1/realtime"}} =
               RealtimeProtocol.parse_ws_target("ws://192.168.1.50:8765/v1/realtime")
    end
  end
end
