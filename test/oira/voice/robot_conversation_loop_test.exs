defmodule Oira.Voice.RobotConversationLoopTest do
  use ExUnit.Case, async: false

  alias Oira.Brain.Mock
  alias Oira.Voice.{RobotConversationLoop, STT, TTS}
  alias Phoenix.PubSub

  defmodule FakeSpeechSTT do
    @behaviour Oira.Voice.STT
    def capabilities, do: %{streaming: false, languages: ["en", "es"], local: true}

    def transcribe(_audio, _opts) do
      {:ok, %STT.Transcript{text: "¡Hola Oira! ¿Por qué vuelan los cohetes?", language: "es", provider: :fake_stt}}
    end
  end

  defmodule FakeWavTTS do
    @behaviour Oira.Voice.TTS
    def capabilities, do: %{streaming: false, languages: ["en", "es"], local: true}

    def synthesize(_text, _opts) do
      {:ok, %TTS.AudioResult{audio: "RIFFfakewav", format: :wav, provider: :fake_tts}}
    end

    def stream(_text, _opts), do: {:ok, []}
  end

  defp pcm_frame(amplitude) do
    for _ <- 1..320, into: <<>>, do: <<amplitude::little-signed-16>>
  end

  test "pure helpers detect bilingual vision triggers, language, and sanitize speech" do
    assert RobotConversationLoop.vision_requested?("Look at what I built!")
    assert RobotConversationLoop.vision_requested?("¡Oira, mira esto por favor!")
    refute RobotConversationLoop.vision_requested?("Why is the sky blue?")

    assert RobotConversationLoop.infer_language("¿Cómo funcionan los engranajes?", "en") == "es"
    assert RobotConversationLoop.infer_language("How do rockets fly?", "en") == "en"

    assert RobotConversationLoop.sanitize_for_speech("Awesome **bridge**! 🚀🌟") == "Awesome bridge!"
  end

  test "adaptive VAD captures utterance, runs STT -> Teacher -> TTS, plays WAV, and broadcasts live turn" do
    :ok = PubSub.subscribe(Oira.PubSub, RobotConversationLoop.topic())
    parent = self()

    loop =
      start_supervised!(
        {RobotConversationLoop,
         name: nil,
         auto_start: false,
         stt_adapter: FakeSpeechSTT,
         brain_adapter: Mock,
         tts_adapter: FakeWavTTS,
         min_speech_rms: 500.0,
         play_fn: fn wav ->
           send(parent, {:played_wav, wav})
           :ok
         end}
      )

    # Feed 25 loud speech frames (~500ms) followed by 36 quiet frames (~720ms) to trigger end-of-speech
    loud = pcm_frame(2_500)
    quiet = pcm_frame(0)

    for _ <- 1..25, do: RobotConversationLoop.feed_pcm(loop, loud)
    for _ <- 1..36, do: RobotConversationLoop.feed_pcm(loop, quiet)

    assert_receive {:played_wav, "RIFFfakewav"}, 2_000
    assert_receive {:hands_free_turn, %{user: "¡Hola Oira! ¿Por qué vuelan los cohetes?", reply: reply, language: "es"}}, 2_000
    assert String.contains?(reply, "?")
  end

  test "half-duplex default ignores own speaker echo while speaking" do
    parent = self()

    loop =
      start_supervised!(
        {RobotConversationLoop,
         name: nil,
         auto_start: false,
         stt_adapter: FakeSpeechSTT,
         brain_adapter: Mock,
         tts_adapter: FakeWavTTS,
         min_speech_rms: 500.0,
         play_fn: fn _wav ->
           send(parent, :speaking_now)
           Process.sleep(600)
         end,
         stop_sound_fn: fn ->
           send(parent, :unexpected_barge_in)
           :ok
         end}
      )

    loud = pcm_frame(2_500)
    quiet = pcm_frame(0)
    echo = pcm_frame(5_000)

    for _ <- 1..25, do: RobotConversationLoop.feed_pcm(loop, loud)
    for _ <- 1..36, do: RobotConversationLoop.feed_pcm(loop, quiet)

    assert_receive :speaking_now, 2_000
    for _ <- 1..8, do: RobotConversationLoop.feed_pcm(loop, echo)
    refute_receive :unexpected_barge_in, 300
  end

  test "barge-in while speaking cancels playback immediately when barge_in_rms is configured" do
    parent = self()

    loop =
      start_supervised!(
        {RobotConversationLoop,
         name: nil,
         auto_start: false,
         stt_adapter: FakeSpeechSTT,
         brain_adapter: Mock,
         tts_adapter: FakeWavTTS,
         min_speech_rms: 500.0,
         barge_in_rms: 4_000.0,
         play_fn: fn _wav ->
           send(parent, :speaking_now)
           Process.sleep(5_000)
         end,
         stop_sound_fn: fn ->
           send(parent, :barge_in_stopped)
           :ok
         end}
      )

    loud = pcm_frame(2_500)
    quiet = pcm_frame(0)
    very_loud = pcm_frame(9_000)

    for _ <- 1..25, do: RobotConversationLoop.feed_pcm(loop, loud)
    for _ <- 1..36, do: RobotConversationLoop.feed_pcm(loop, quiet)

    assert_receive :speaking_now, 2_000
    # Wait past the 450ms echo guard window, then speak clearly to trigger barge-in
    Process.sleep(500)
    for _ <- 1..6, do: RobotConversationLoop.feed_pcm(loop, very_loud)

    assert_receive :barge_in_stopped, 1_000
  end
end
