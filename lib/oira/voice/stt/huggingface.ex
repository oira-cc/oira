defmodule Oira.Voice.STT.HuggingFace do
  @moduledoc """
  Hugging Face Inference Providers (`router.huggingface.co`) Speech-to-Text adapter
  for `Oira.Voice.STT`.

  Zero Python on the CM4 and zero extra vendor keys — reuses the user's single
  1-click Hugging Face sign-in (`Oira.Companion.HFAuth`) to route across live
  Hugging Face Inference Provider ASR models:

  - **`Qwen/Qwen3-ASR-1.7B`** *(Default — ~0.86s on CM4)* — Qwen 3 ASR (10-language
    Pollen family) via unified HF Router (`POST https://router.huggingface.co/v1/audio/transcriptions`)
  - **`openai/whisper-large-v3-turbo`** *(~0.90s)* — Whisper Large v3 Turbo via HF Router
    `hf-inference` (`POST https://router.huggingface.co/hf-inference/models/openai/whisper-large-v3-turbo`),
    also used as an automatic resilient fallback if an upstream provider returns `429`/`5xx` or times out.
  - **`CohereLabs/cohere-transcribe-03-2026`** — Cohere Transcribe via HF Router `fal-ai`
    (`POST https://router.huggingface.co/fal-ai/fal-ai/cohere-transcribe`, slower cold starts).
  """

  @behaviour Oira.Voice.STT

  alias Oira.Companion.HFAuth
  alias Oira.Voice.STT
  alias Oira.Voice.STT.Transcript

  @default_router_base "https://router.huggingface.co"
  @default_model "Qwen/Qwen3-ASR-1.7B"
  @fallback_model "openai/whisper-large-v3-turbo"

  @impl true
  def capabilities do
    %{
      streaming: false,
      languages: ["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "auto"],
      local: false,
      protocol: :hf_router_asr
    }
  end

  @doc "Curated live ASR models verified on Hugging Face Inference Providers."
  @spec recommended_models() :: [map()]
  def recommended_models do
    [
      %{
        id: "Qwen/Qwen3-ASR-1.7B",
        provider: :unified_router,
        label: "⚡ Qwen 3 ASR 1.7B (Fast ~0.8s — Default)"
      },
      %{
        id: "openai/whisper-large-v3-turbo",
        provider: :hf_inference,
        label: "Whisper Large v3 Turbo (~0.9s · Fallback)"
      },
      %{
        id: "CohereLabs/cohere-transcribe-03-2026",
        provider: :fal_ai,
        label: "Cohere Transcribe (fal-ai · higher latency)"
      }
    ]
  end

  @doc "Return the active Hugging Face STT model ID."
  @spec default_model() :: String.t()
  def default_model do
    stt_cfg = Application.get_env(:oira, :voice_pipeline, []) |> Keyword.get(:stt, [])

    Keyword.get(stt_cfg, :hf_model) ||
      System.get_env("OIRA_HF_STT_MODEL") ||
      @default_model
  end

  @impl true
  def transcribe(audio, opts \\ []) when is_binary(audio) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, cfg} <- resolve_config(opts) do
      wav = STT.ensure_wav(audio, cfg.sample_rate, 1)

      case do_transcribe(cfg.model, wav, cfg, opts) do
        {:ok, text, lang, used_model} ->
          {:ok,
           %Transcript{
             text: String.trim(text),
             language: lang,
             confidence: nil,
             duration_ms: System.monotonic_time(:millisecond) - t0,
             provider: provider_tag(used_model)
           }}

        {:error, reason} = err ->
          if fallback_eligible?(reason) and cfg.fallback and cfg.model != @fallback_model do
            case do_transcribe(@fallback_model, wav, cfg, opts) do
              {:ok, text, lang, used_model} ->
                {:ok,
                 %Transcript{
                   text: String.trim(text),
                   language: lang,
                   confidence: nil,
                   duration_ms: System.monotonic_time(:millisecond) - t0,
                   provider: provider_tag(used_model)
                 }}

              _ ->
                err
            end
          else
            err
          end
      end
    end
  end

  @doc "Resolve the canonical HF Inference Router route tuple for a model ID."
  @spec route_for_model(String.t(), String.t()) ::
          {:fal_ai | :deepinfra_multipart | :hf_inference_binary, String.t()}
  def route_for_model(model, router_base \\ @default_router_base) when is_binary(model) do
    base = String.trim_trailing(router_base, "/")
    down = String.downcase(model)

    cond do
      String.contains?(down, "cohere-transcribe") ->
        {:fal_ai, "#{base}/fal-ai/fal-ai/cohere-transcribe"}

      String.contains?(down, "qwen3-asr") ->
        {:deepinfra_multipart, "#{base}/v1/audio/transcriptions"}

      true ->
        {:hf_inference_binary, "#{base}/hf-inference/models/#{model}"}
    end
  end

  # ===========================================================================
  # Provider Dispatch
  # ===========================================================================

  defp do_transcribe(model, wav, cfg, opts) do
    headers = [{"authorization", "Bearer #{cfg.token}"}]

    req_opts =
      case route_for_model(model, cfg.router_base) do
        {:fal_ai, url} ->
          payload =
            %{"audio_url" => encode_fal_audio_data_uri(wav, opts)}
            |> maybe_put_map_language(cfg.language)

          [
            url: url,
            headers: headers,
            json: payload,
            receive_timeout: cfg.timeout_ms,
            retry: false
          ]

        {:deepinfra_multipart, url} ->
          fields =
            [
              {"model", model},
              {"file", {wav, filename: "audio.wav", content_type: "audio/wav"}}
            ]
            |> maybe_add_field_language(cfg.language)

          [
            url: url,
            headers: headers,
            form_multipart: fields,
            receive_timeout: cfg.timeout_ms,
            retry: false
          ]

        {:hf_inference_binary, url} ->
          [
            url: url,
            headers: [{"content-type", "audio/wav"} | headers],
            body: wav,
            receive_timeout: cfg.timeout_ms,
            retry: false
          ]
      end
      |> maybe_put_plug(opts[:plug])

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, extract_text(body), extract_language(body, cfg.language), model}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_config(opts) do
    stt_cfg = Application.get_env(:oira, :voice_pipeline, []) |> Keyword.get(:stt, [])
    hf_server = Keyword.get(opts, :hf_auth_server, HFAuth)

    token =
      Keyword.get(opts, :token) ||
        Keyword.get(opts, :api_key) ||
        HFAuth.get_token(hf_server)

    if is_binary(token) and String.trim(token) != "" do
      {:ok,
       %{
         token: String.trim(token),
         router_base:
           Keyword.get(opts, :router_base) ||
             Keyword.get(stt_cfg, :hf_router_base) ||
             System.get_env("OIRA_HF_ROUTER_BASE") ||
             @default_router_base,
         model:
           Keyword.get(opts, :model) ||
             Keyword.get(stt_cfg, :hf_model) ||
             System.get_env("OIRA_HF_STT_MODEL") ||
             @default_model,
         language: Keyword.get(opts, :language, Keyword.get(stt_cfg, :language, "auto")),
         sample_rate: Keyword.get(opts, :sample_rate, 16_000),
         timeout_ms: Keyword.get(opts, :timeout_ms, 8_000),
         fallback: Keyword.get(opts, :fallback, true)
       }}
    else
      {:error, :hf_auth_required}
    end
  end

  defp fallback_eligible?({:http_error, status, _body}) when status in [408, 429, 500, 502, 503, 504], do: true
  defp fallback_eligible?(%Req.TransportError{}), do: true
  defp fallback_eligible?(:timeout), do: true
  defp fallback_eligible?(_), do: false

  # Compress large WAV buffers (>32 KB) to compact 16 kHz mono MP3 (~10x smaller)
  # before sending as a Data URI to HF Router fal-ai/cohere-transcribe.
  defp encode_fal_audio_data_uri(wav, opts) do
    compress? = Keyword.get(opts, :compress_mp3, is_nil(opts[:plug]) and byte_size(wav) > 32_768)

    with true <- compress?,
         {:ok, mp3} <- transcode_wav_to_mp3(wav) do
      "data:audio/mpeg;base64,#{Base.encode64(mp3)}"
    else
      _ -> "data:audio/wav;base64,#{Base.encode64(wav)}"
    end
  end

  defp transcode_wav_to_mp3(wav) do
    case System.find_executable("ffmpeg") do
      nil ->
        :error

      ffmpeg ->
        tmp_in = Path.join(System.tmp_dir!(), "oira_hf_stt_#{System.unique_integer([:positive])}.wav")
        tmp_out = tmp_in <> ".mp3"

        try do
          with :ok <- File.write(tmp_in, wav),
               {_out, 0} <-
                 System.cmd(
                   ffmpeg,
                   ["-y", "-loglevel", "error", "-i", tmp_in, "-ar", "16000", "-ac", "1", "-b:a", "32k", "-f", "mp3", tmp_out],
                   stderr_to_stdout: true
                 ),
               {:ok, mp3} when byte_size(mp3) > 128 <- File.read(tmp_out) do
            {:ok, mp3}
          else
            _ -> :error
          end
        after
          _ = File.rm(tmp_in)
          _ = File.rm(tmp_out)
        end
    end
  end

  defp maybe_put_map_language(map, lang) when lang in [nil, "", "auto"], do: map
  defp maybe_put_map_language(map, lang), do: Map.put(map, "language", to_string(lang))

  defp maybe_add_field_language(fields, lang) when lang in [nil, "", "auto"], do: fields
  defp maybe_add_field_language(fields, lang), do: fields ++ [{"language", to_string(lang)}]

  defp maybe_put_plug(req_opts, nil), do: req_opts
  defp maybe_put_plug(req_opts, plug), do: Keyword.put(req_opts, :plug, plug)

  defp extract_text(%{"text" => text}) when is_binary(text), do: text
  defp extract_text(text) when is_binary(text), do: text
  defp extract_text(_), do: ""

  defp extract_language(%{"language" => lang}, _fallback) when is_binary(lang), do: lang
  defp extract_language(_body, fallback), do: fallback || "auto"

  defp provider_tag(model) do
    down = String.downcase(model)

    cond do
      String.contains?(down, "cohere") -> :hf_cohere_stt
      String.contains?(down, "qwen") -> :hf_qwen3_asr
      true -> :hf_whisper_stt
    end
  end
end
