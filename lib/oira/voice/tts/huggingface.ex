defmodule Oira.Voice.TTS.HuggingFace do
  @moduledoc """
  Hugging Face Inference Providers (`router.huggingface.co`) Text-to-Speech adapter
  for `Oira.Voice.TTS`.

  Zero Python on the CM4 and zero extra vendor keys — uses the user's single
  1-click Hugging Face sign-in (`Oira.Companion.HFAuth`) to synthesize natural
  speech directly over `router.huggingface.co`:

  - **`Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice`** *(Default)* — Warm multilingual
    CustomVoice family (Pollen Robotics' exact voice set: `"Serena"`, `"Aiden"`,
    `"Vivian"`, `"Ryan"`, `"Dylan"`, `"Eric"`, `"Ono_Anna"`, `"Sohee"`, `"Uncle_Fu"`)
    via unified HF Router (`POST https://router.huggingface.co/v1/audio/speech`).
  - **`hexgrad/Kokoro-82M`** — Ultra-fast low-latency preset (`"af_heart"` EN /
    `"ef_dora"` ES) via HF Router `deepinfra` WAV (`POST https://router.huggingface.co/deepinfra/v1/openai/audio/speech`)
    with automatic unified `/v1/audio/speech` fallback.

  Streams sentence-by-sentence via `Oira.Voice.TTS.split_sentences/1` and ensures
  ALSA-ready RIFF WAV output so Linux `aplay` on Reachy Mini's 5W speaker always
  plays cleanly.
  """

  @behaviour Oira.Voice.TTS

  alias Oira.Companion.HFAuth
  alias Oira.Voice.TTS
  alias Oira.Voice.TTS.AudioResult

  @default_router_base "https://router.huggingface.co"
  @default_model "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice"
  @default_qwen_voice "Aiden"
  @default_kokoro_voice "af_heart"

  @qwen3_voices [
    "Serena",
    "Aiden",
    "Vivian",
    "Ryan",
    "Dylan",
    "Eric",
    "Ono_Anna",
    "Sohee",
    "Uncle_Fu"
  ]

  @impl true
  def capabilities do
    %{
      streaming: true,
      languages: ["en", "es", "fr", "de", "it", "pt", "ru", "zh", "ja", "ko"],
      local: false,
      protocol: :hf_router_tts
    }
  end

  @doc "Curated live TTS models verified on Hugging Face Inference Providers."
  @spec recommended_models() :: [map()]
  def recommended_models do
    [
      %{
        id: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
        provider: :unified_router,
        label: "Qwen 3 TTS CustomVoice (Warm Multilingual EN/ES — Default)"
      },
      %{
        id: "hexgrad/Kokoro-82M",
        provider: :deepinfra,
        label: "Kokoro-82M (Fast Low-Latency)"
      }
    ]
  end

  @doc "Official Qwen3-TTS CustomVoice speakers matching Pollen Robotics' catalog."
  @spec qwen3_voices() :: [String.t()]
  def qwen3_voices, do: @qwen3_voices

  @doc "Return the active Hugging Face TTS model ID."
  @spec default_model() :: String.t()
  def default_model do
    tts_cfg = Application.get_env(:oira, :voice_pipeline, []) |> Keyword.get(:tts, [])

    Keyword.get(tts_cfg, :hf_model) ||
      System.get_env("OIRA_HF_TTS_MODEL") ||
      @default_model
  end

  @impl true
  def synthesize(text, opts \\ []) when is_binary(text) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, cfg} <- resolve_config(opts) do
      case request_speech(cfg.model, text, cfg, opts) do
        {:ok, raw_audio} ->
          {audio, fmt} = normalize_audio(raw_audio, cfg.ensure_wav)

          {:ok,
           %AudioResult{
             audio: audio,
             format: fmt,
             sample_rate: cfg.sample_rate,
             voice: cfg.voice,
             duration_ms: System.monotonic_time(:millisecond) - t0,
             provider: provider_tag(cfg.model)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def stream(text, opts \\ []) when is_binary(text) do
    sentences = TTS.split_sentences(text)

    audio_stream =
      Stream.map(sentences, fn sentence ->
        case synthesize(sentence, opts) do
          {:ok, result} -> {:ok, sentence, result}
          {:error, reason} -> {:error, sentence, reason}
        end
      end)

    {:ok, audio_stream}
  end

  @doc "Return primary (and optional fallback) `{url, provider_model_id, response_format}` for an HF TTS model."
  @spec routes_for_model(String.t(), String.t()) :: [{String.t(), String.t(), String.t()}]
  def routes_for_model(model, router_base \\ @default_router_base) when is_binary(model) do
    base = String.trim_trailing(router_base, "/")
    down = String.downcase(model)

    cond do
      String.contains?(down, "kokoro") ->
        [
          {"#{base}/deepinfra/v1/openai/audio/speech", "hexgrad/Kokoro-82M", "wav"},
          {"#{base}/v1/audio/speech", "hexgrad/Kokoro-82M", "mp3"}
        ]

      true ->
        [
          {"#{base}/v1/audio/speech", model, "mp3"}
        ]
    end
  end

  @doc "Detect audio container format from binary header magic bytes."
  @spec detect_format(binary()) :: :wav | :mp3 | :flac | :ogg | :pcm16
  def detect_format(<<"RIFF", _::binary-size(4), "WAVE", _::binary>>), do: :wav
  def detect_format(<<"ID3", _::binary>>), do: :mp3
  def detect_format(<<0xFF, b, _::binary>>) when b in [0xFB, 0xF3, 0xF2, 0xE3], do: :mp3
  def detect_format(<<"fLaC", _::binary>>), do: :flac
  def detect_format(<<"OggS", _::binary>>), do: :ogg
  def detect_format(_), do: :wav

  # ===========================================================================
  # HTTP & Audio Helpers
  # ===========================================================================

  defp request_speech(model, text, cfg, opts) do
    routes = routes_for_model(model, cfg.router_base)
    try_routes(routes, text, cfg, opts, nil)
  end

  defp try_routes([], _text, _cfg, _opts, last_err), do: last_err || {:error, :no_tts_route}

  defp try_routes([{url, provider_model, route_format} | rest], text, cfg, opts, _last_err) do
    fmt = cfg.response_format || route_format

    payload = %{
      "model" => provider_model,
      "input" => text,
      "voice" => cfg.voice,
      "response_format" => fmt
    }

    req_opts =
      [
        url: url,
        headers: [{"authorization", "Bearer #{cfg.token}"}],
        json: payload,
        decode_body: false,
        receive_timeout: cfg.timeout_ms,
        retry: false
      ]
      |> maybe_put_plug(opts[:plug])

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: status, body: body}}
      when status in 200..299 and is_binary(body) and byte_size(body) > 0 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}}
      when status in [429, 500, 502, 503, 504] and rest != [] ->
        try_routes(rest, text, cfg, opts, {:error, {:http_error, status, body}})

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} when rest != [] ->
        try_routes(rest, text, cfg, opts, {:error, reason})

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_audio(bytes, false), do: {bytes, detect_format(bytes)}

  defp normalize_audio(bytes, true) do
    case detect_format(bytes) do
      :wav ->
        {bytes, :wav}

      other ->
        case transcode_to_wav(bytes) do
          {:ok, wav} -> {wav, :wav}
          :error -> {bytes, other}
        end
    end
  end

  defp transcode_to_wav(bytes) do
    case System.find_executable("ffmpeg") do
      nil ->
        :error

      ffmpeg ->
        tmp_in = Path.join(System.tmp_dir!(), "oira_hf_tts_#{System.unique_integer([:positive])}.audio")
        tmp_out = tmp_in <> ".wav"

        try do
          with :ok <- File.write(tmp_in, bytes),
               {_out, 0} <-
                 System.cmd(
                   ffmpeg,
                   ["-y", "-loglevel", "error", "-i", tmp_in, "-ar", "24000", "-ac", "1", "-f", "wav", tmp_out],
                   stderr_to_stdout: true
                 ),
               {:ok, wav} when byte_size(wav) > 44 <- File.read(tmp_out) do
            {:ok, wav}
          else
            _ -> :error
          end
        after
          _ = File.rm(tmp_in)
          _ = File.rm(tmp_out)
        end
    end
  end

  defp resolve_config(opts) do
    tts_cfg = Application.get_env(:oira, :voice_pipeline, []) |> Keyword.get(:tts, [])
    hf_server = Keyword.get(opts, :hf_auth_server, HFAuth)

    token =
      Keyword.get(opts, :token) ||
        Keyword.get(opts, :api_key) ||
        HFAuth.get_token(hf_server)

    if is_binary(token) and String.trim(token) != "" do
      model =
        Keyword.get(opts, :model) ||
          Keyword.get(tts_cfg, :hf_model) ||
          System.get_env("OIRA_HF_TTS_MODEL") ||
          @default_model

      language = Keyword.get(opts, :language, Keyword.get(tts_cfg, :language, "en"))

      explicit_voice =
        Keyword.get(opts, :voice) ||
          Keyword.get(tts_cfg, :hf_voice) ||
          Keyword.get(tts_cfg, :voice) ||
          System.get_env("OIRA_HF_TTS_VOICE")

      {:ok,
       %{
         token: String.trim(token),
         router_base:
           Keyword.get(opts, :router_base) ||
             Keyword.get(tts_cfg, :hf_router_base) ||
             System.get_env("OIRA_HF_ROUTER_BASE") ||
             @default_router_base,
         model: model,
         voice: resolve_voice(model, explicit_voice, language),
         language: language,
         response_format: Keyword.get(opts, :response_format),
         sample_rate: Keyword.get(opts, :sample_rate, 24_000),
         timeout_ms: Keyword.get(opts, :timeout_ms, 45_000),
         ensure_wav: Keyword.get(opts, :ensure_wav, true)
       }}
    else
      {:error, :hf_auth_required}
    end
  end

  defp resolve_voice(model, explicit, language) do
    if String.contains?(String.downcase(model), "kokoro") do
      cond do
        is_binary(explicit) and Regex.match?(~r/^[abefhijpz][fm]_/i, explicit) ->
          if language == "es" and String.starts_with?(String.downcase(explicit), "af_"),
            do: "ef_dora",
            else: explicit

        language == "es" ->
          "ef_dora"

        true ->
          @default_kokoro_voice
      end
    else
      case Enum.find(@qwen3_voices, fn v -> is_binary(explicit) and String.downcase(v) == String.downcase(explicit) end) do
        nil -> @default_qwen_voice
        canonical -> canonical
      end
    end
  end

  defp maybe_put_plug(req_opts, nil), do: req_opts
  defp maybe_put_plug(req_opts, plug), do: Keyword.put(req_opts, :plug, plug)

  defp provider_tag(model) do
    if String.contains?(String.downcase(model), "kokoro"),
      do: :hf_kokoro_tts,
      else: :hf_qwen3_tts
  end
end
