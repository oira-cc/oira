defmodule Oira.Companion.HFStack do
  @moduledoc """
  One-click **"Full Hugging Face Cloud"** stack coordinator for zero-Mac onboarding.

  Switches all three hexagonal AI/voice ports atomically onto Hugging Face
  Inference Providers (`router.huggingface.co`) using the user's single 1-click
  Hugging Face sign-in (`Oira.Companion.HFAuth`):

  - **Brain**: `Oira.Brain.HuggingFace` (`google/gemma-4-26B-A4B-it` — multimodal Vision + EN/ES)
  - **STT**: `Oira.Voice.STT.HuggingFace` (`CohereLabs/cohere-transcribe-03-2026` — Cohere Transcribe bilingual EN/ES default via HF Router `fal-ai`, with `Qwen/Qwen3-ASR-1.7B` & `openai/whisper-large-v3-turbo` fallback)
  - **TTS**: `Oira.Voice.TTS.HuggingFace` (`Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice` — Pollen's warm `"Serena"` voice, or 1-click `"hexgrad/Kokoro-82M"`)
  """

  alias Oira.Brain
  alias Oira.Brain.HuggingFace, as: HFBrain
  alias Oira.Companion.HFAuth
  alias Oira.Voice.{STT, TTS}
  alias Oira.Voice.STT.HuggingFace, as: HFSTT
  alias Oira.Voice.TTS.HuggingFace, as: HFTTS

  @doc "Activate the complete zero-Mac Hugging Face Cloud stack across Brain, STT, and TTS."
  @spec activate_full_hf_cloud(keyword()) :: {:ok, map()}
  def activate_full_hf_cloud(opts \\ []) do
    brain_model = Keyword.get(opts, :brain_model)
    stt_model = Keyword.get(opts, :stt_model)
    tts_model = Keyword.get(opts, :tts_model)
    tts_voice = Keyword.get(opts, :tts_voice)

    :ok = Brain.set_adapter(HFBrain)
    if is_binary(brain_model) and brain_model != "", do: :ok = Brain.set_hf_model(brain_model)

    :ok = STT.set_adapter(HFSTT)
    if is_binary(stt_model) and stt_model != "", do: :ok = STT.set_hf_model(stt_model)

    :ok = TTS.set_adapter(HFTTS)
    if is_binary(tts_model) and tts_model != "", do: :ok = TTS.set_hf_model(tts_model)

    cond do
      is_binary(tts_voice) and tts_voice != "" ->
        :ok = TTS.set_voice(tts_voice)

      not String.contains?(String.downcase(TTS.hf_model()), "kokoro") ->
        current = to_string(TTS.voice())
        valid_qwen? = Enum.any?(HFTTS.qwen3_voices(), &(String.downcase(&1) == String.downcase(current)))
        if not valid_qwen?, do: :ok = TTS.set_voice("Aiden")

      true ->
        :ok
    end

    {:ok, status()}
  end

  @doc "Return true when Brain, STT, and TTS are all running on their Hugging Face Cloud adapters."
  @spec active?() :: boolean()
  def active? do
    Brain.adapter() == HFBrain and
      STT.adapter() == HFSTT and
      TTS.adapter() == HFTTS
  end

  @doc "Return a structured summary of the Full Hugging Face Cloud stack."
  @spec status() :: map()
  def status do
    %{
      active: active?(),
      authenticated: HFAuth.authenticated?(),
      brain_adapter: Brain.adapter(),
      brain_model: Brain.hf_model(),
      stt_adapter: STT.adapter(),
      stt_model: STT.hf_model(),
      tts_adapter: TTS.adapter(),
      tts_model: TTS.hf_model(),
      tts_voice: TTS.voice()
    }
  end
end
