defmodule Oira.Voice.TTS do
  @moduledoc """
  Hexagonal port (Elixir Behaviour) for Text-to-Speech providers.

  Adapters in Oira Open Core:
  - `Oira.Voice.TTS.HuggingFace` — Qwen3-TTS CustomVoice (`Aiden` default) & Kokoro-82M
  - `Oira.Voice.TTS.Silent` — Deterministic offline silent adapter for tests
  """

  defmodule AudioResult do
    @moduledoc "Normalized synthesized audio output from any `Oira.Voice.TTS` adapter."
    defstruct [
      :audio,
      :provider,
      :voice,
      format: :wav,
      sample_rate: 24_000,
      duration_ms: 0
    ]

    @type t :: %__MODULE__{
            audio: binary(),
            provider: atom() | String.t(),
            voice: String.t() | nil,
            format: :wav | :pcm16 | :mp3 | :opus,
            sample_rate: pos_integer(),
            duration_ms: non_neg_integer()
          }
  end

  @callback synthesize(text :: String.t(), opts :: keyword()) ::
              {:ok, AudioResult.t()} | {:error, term()}

  @callback stream(text :: String.t(), opts :: keyword()) ::
              {:ok, Enumerable.t()} | {:error, term()}

  @callback capabilities() :: %{
              required(:streaming) => boolean(),
              required(:languages) => [String.t()],
              required(:local) => boolean(),
              optional(atom()) => term()
            }

  @adapters %{
    "huggingface" => Oira.Voice.TTS.HuggingFace,
    "silent" => Oira.Voice.TTS.Silent
  }

  @spec available_adapters() :: %{String.t() => module()}
  def available_adapters, do: @adapters

  @spec adapter_key(module()) :: String.t()
  def adapter_key(mod) do
    Enum.find_value(@adapters, "huggingface", fn {k, v} -> if v == mod, do: k end)
  end

  @spec set_adapter(module() | String.t()) :: :ok | {:error, :unknown_adapter}
  def set_adapter(key) when is_binary(key) do
    case Map.fetch(@adapters, key) do
      {:ok, mod} -> set_adapter(mod)
      :error -> {:error, :unknown_adapter}
    end
  end

  def set_adapter(mod) when is_atom(mod) do
    if mod in Map.values(@adapters) do
      cfg = Application.get_env(:oira, :voice_pipeline, [])
      Application.put_env(:oira, :voice_pipeline, Keyword.put(cfg, :tts_adapter, mod))
      :ok
    else
      {:error, :unknown_adapter}
    end
  end

  @spec adapter(keyword()) :: module()
  def adapter(opts \\ []) do
    Keyword.get(opts, :adapter) ||
      Application.get_env(:oira, :voice_pipeline, [])
      |> Keyword.get(:tts_adapter, Oira.Voice.TTS.HuggingFace)
  end

  @spec hf_model() :: String.t()
  def hf_model, do: Oira.Voice.TTS.HuggingFace.default_model()

  @spec model() :: String.t()
  def model, do: hf_model()

  @spec voice() :: String.t()
  def voice do
    tts_cfg = Application.get_env(:oira, :voice_pipeline, []) |> Keyword.get(:tts, [])

    Keyword.get(tts_cfg, :voice) ||
      System.get_env("OIRA_HF_TTS_VOICE") ||
      System.get_env("OIRA_TTS_VOICE") ||
      default_voice_for_model(hf_model())
  end

  @spec speaker() :: :browser | :robot | :both
  def speaker do
    vp = Application.get_env(:oira, :voice_pipeline, [])

    case Keyword.get(vp, :speaker) || parse_speaker(System.get_env("OIRA_TTS_SPEAKER")) do
      s when s in [:browser, :robot, :both] ->
        s

      _ ->
        if Application.get_env(:oira, :backend) == :hardware, do: :robot, else: :browser
    end
  end

  @spec set_voice(String.t() | nil) :: :ok
  def set_voice(voice) when is_binary(voice), do: put_tts_opt(:voice, String.trim(voice))
  def set_voice(_), do: :ok

  @spec set_hf_model(String.t() | nil) :: :ok
  def set_hf_model(model) when is_binary(model), do: put_tts_opt(:hf_model, String.trim(model))
  def set_hf_model(_), do: :ok

  @spec set_speaker(:browser | :robot | :both | String.t()) :: :ok | {:error, :invalid_speaker}
  def set_speaker(speaker) when speaker in [:browser, :robot, :both] do
    vp = Application.get_env(:oira, :voice_pipeline, [])
    Application.put_env(:oira, :voice_pipeline, Keyword.put(vp, :speaker, speaker))
    :ok
  end

  def set_speaker(speaker) when is_binary(speaker) do
    case parse_speaker(speaker) do
      nil -> {:error, :invalid_speaker}
      atom -> set_speaker(atom)
    end
  end

  def set_speaker(_), do: {:error, :invalid_speaker}

  @spec apply_preset(String.t()) :: {:ok, map()} | {:error, :unknown_preset}
  def apply_preset("hf_qwen3") do
    :ok = set_adapter(Oira.Voice.TTS.HuggingFace)
    :ok = set_hf_model("Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice")
    :ok = set_voice("Aiden")
    {:ok, %{preset: "hf_qwen3", model: hf_model(), voice: voice()}}
  end

  def apply_preset("hf_kokoro") do
    :ok = set_adapter(Oira.Voice.TTS.HuggingFace)
    :ok = set_hf_model("hexgrad/Kokoro-82M")
    :ok = set_voice("af_heart")
    {:ok, %{preset: "hf_kokoro", model: hf_model(), voice: voice()}}
  end

  def apply_preset(_), do: {:error, :unknown_preset}

  defp parse_speaker("browser"), do: :browser
  defp parse_speaker("robot"), do: :robot
  defp parse_speaker("both"), do: :both
  defp parse_speaker(_), do: nil

  defp default_voice_for_model(model) when is_binary(model) do
    if String.contains?(String.downcase(model), "kokoro"), do: "af_heart", else: "Aiden"
  end

  defp put_tts_opt(key, value) do
    vp = Application.get_env(:oira, :voice_pipeline, [])
    tts_cfg = Keyword.get(vp, :tts, [])

    updated_tts =
      if value == "", do: Keyword.delete(tts_cfg, key), else: Keyword.put(tts_cfg, key, value)

    Application.put_env(:oira, :voice_pipeline, Keyword.put(vp, :tts, updated_tts))
    :ok
  end

  @spec synthesize(String.t(), keyword()) :: {:ok, AudioResult.t()} | {:error, term()}
  def synthesize(text, opts \\ []) when is_binary(text) do
    adapter(opts).synthesize(text, opts)
  end

  @spec stream(String.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def stream(text, opts \\ []) when is_binary(text) do
    adapter(opts).stream(text, opts)
  end

  @spec capabilities(keyword()) :: map()
  def capabilities(opts \\ []) do
    adapter(opts).capabilities()
  end

  @spec split_sentences(String.t()) :: [String.t()]
  def split_sentences(text) when is_binary(text) do
    text
    |> String.trim()
    |> case do
      "" ->
        []

      trimmed ->
        Regex.split(~r/(?<=[.!?¡¿])\s+/u, trimmed, trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
    end
  end
end
