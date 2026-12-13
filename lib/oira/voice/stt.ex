defmodule Oira.Voice.STT do
  @moduledoc """
  Hexagonal port (Elixir Behaviour) for Speech-to-Text providers.

  Adapters in Oira Open Core:
  - `Oira.Voice.STT.HuggingFace` — Cohere Transcribe, Qwen3-ASR, Whisper Turbo
  - `Oira.Voice.STT.Echo` — Deterministic offline echo for tests
  """

  defmodule Transcript do
    @moduledoc "Normalized transcription result returned by any `Oira.Voice.STT` adapter."
    @derive Jason.Encoder
    defstruct [
      :text,
      :provider,
      language: "auto",
      confidence: nil,
      duration_ms: 0
    ]

    @type t :: %__MODULE__{
            text: String.t(),
            provider: atom() | String.t(),
            language: String.t(),
            confidence: float() | nil,
            duration_ms: non_neg_integer()
          }
  end

  @callback transcribe(audio :: binary(), opts :: keyword()) ::
              {:ok, Transcript.t()} | {:error, term()}

  @callback capabilities() :: %{
              required(:streaming) => boolean(),
              required(:languages) => [String.t()],
              required(:local) => boolean(),
              optional(atom()) => term()
            }

  @adapters %{
    "huggingface" => Oira.Voice.STT.HuggingFace,
    "echo" => Oira.Voice.STT.Echo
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
      Application.put_env(:oira, :voice_pipeline, Keyword.put(cfg, :stt_adapter, mod))
      :ok
    else
      {:error, :unknown_adapter}
    end
  end

  @spec adapter(keyword()) :: module()
  def adapter(opts \\ []) do
    Keyword.get(opts, :adapter) ||
      Application.get_env(:oira, :voice_pipeline, [])
      |> Keyword.get(:stt_adapter, Oira.Voice.STT.HuggingFace)
  end

  @spec hf_model() :: String.t()
  def hf_model, do: Oira.Voice.STT.HuggingFace.default_model()

  @spec model() :: String.t()
  def model, do: hf_model()

  @spec set_hf_model(String.t() | nil) :: :ok
  def set_hf_model(model) when is_binary(model), do: put_stt_opt(:hf_model, String.trim(model))
  def set_hf_model(_), do: :ok

  defp put_stt_opt(key, value) do
    vp = Application.get_env(:oira, :voice_pipeline, [])
    stt_cfg = Keyword.get(vp, :stt, [])

    updated_stt =
      if value == "", do: Keyword.delete(stt_cfg, key), else: Keyword.put(stt_cfg, key, value)

    Application.put_env(:oira, :voice_pipeline, Keyword.put(vp, :stt, updated_stt))
    :ok
  end

  @spec transcribe(binary(), keyword()) :: {:ok, Transcript.t()} | {:error, term()}
  def transcribe(audio, opts \\ []) when is_binary(audio) do
    adapter(opts).transcribe(audio, opts)
  end

  @spec capabilities(keyword()) :: map()
  def capabilities(opts \\ []) do
    adapter(opts).capabilities()
  end

  @spec ensure_wav(binary(), pos_integer(), pos_integer()) :: binary()
  def ensure_wav(audio, sample_rate \\ 16_000, channels \\ 1)
  def ensure_wav(<<"RIFF", _::binary>> = wav, _sample_rate, _channels), do: wav

  def ensure_wav(pcm, sample_rate, channels) when is_binary(pcm) do
    bits_per_sample = 16
    byte_rate = sample_rate * channels * div(bits_per_sample, 8)
    block_align = channels * div(bits_per_sample, 8)
    data_size = byte_size(pcm)
    riff_size = 36 + data_size

    <<"RIFF", riff_size::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16,
      channels::little-16, sample_rate::little-32, byte_rate::little-32,
      block_align::little-16, bits_per_sample::little-16, "data", data_size::little-32,
      pcm::binary>>
  end
end
