defmodule Oira.Voice.TTS.Silent do
  @moduledoc """
  Deterministic offline `Oira.Voice.TTS` adapter for simulation and tests.

  Produces valid minimal silent WAV bytes proportional to text length, with
  optional artificial `chunk_delay_ms` for testing barge-in interruption timing.
  """

  @behaviour Oira.Voice.TTS

  alias Oira.Voice.{STT, TTS}
  alias Oira.Voice.TTS.AudioResult

  @impl true
  def capabilities do
    %{
      streaming: true,
      languages: ["en", "es"],
      local: true,
      deterministic: true
    }
  end

  @impl true
  def synthesize(text, opts \\ []) when is_binary(text) do
    delay_ms = Keyword.get(opts, :chunk_delay_ms, 0)
    if delay_ms > 0, do: Process.sleep(delay_ms)

    sample_rate = Keyword.get(opts, :sample_rate, 24_000)
    # 20ms of silence per chunk minimum so WAV is structurally valid
    samples = max(480, min(sample_rate, String.length(text) * 20))
    pcm = :binary.copy(<<0, 0>>, samples)
    wav = STT.ensure_wav(pcm, sample_rate, 1)

    {:ok,
     %AudioResult{
       audio: wav,
       format: :wav,
       sample_rate: sample_rate,
       voice: Keyword.get(opts, :voice, "silent"),
       duration_ms: max(1, delay_ms),
       provider: :silent_tts
     }}
  end

  @impl true
  def stream(text, opts \\ []) when is_binary(text) do
    sentences =
      case TTS.split_sentences(text) do
        [] -> [text]
        list -> list
      end

    {:ok,
     Stream.map(sentences, fn sentence ->
       {:ok, res} = synthesize(sentence, opts)
       {:ok, sentence, res}
     end)}
  end
end
