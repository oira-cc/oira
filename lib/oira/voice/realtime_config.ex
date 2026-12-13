defmodule Oira.Voice.RealtimeConfig do
  @moduledoc """
  Persistent `0600` configuration for Oira's pluggable voice backend modes:

  1. **`:hf_router`** *(Default, $0)* — Hugging Face Inference Providers REST stack
     (`Qwen/Qwen3-ASR-1.7B` + `google/gemma-4-26B-A4B-it` + `Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice`)
     using the user's 1-click Hugging Face OAuth sign-in.
  2. **`:openai_realtime`** — OpenAI Realtime API WebSocket (`wss://api.openai.com/v1/realtime?model=gpt-realtime`,
     24 kHz PCM16, sub-second full-duplex speech-to-speech).
  3. **`:custom_realtime`** — Any OpenAI-Realtime-compatible WebSocket (`ws://...` or `wss://...`)
     or session allocator URL (`https://.../session` returning `{"connect_url": "wss://..."}`),
     including local Apple Silicon / `huggingface/speech-to-speech` servers and HF/Pollen Realtime backends.

  Raw API keys are stored strictly `0600` on disk and NEVER emitted in public status maps,
  LiveView assigns, or logs (only a masked preview like `"sk-…abcd"` is exposed).
  """

  alias Oira.Companion.HFAuth
  alias Oira.Storage

  @default_openai_url "wss://api.openai.com/v1/realtime?model=gpt-realtime"
  @default_openai_voice "marin"
  @default_custom_url "ws://127.0.0.1:8765/v1/realtime"
  @default_custom_voice "Aiden"

  @openai_voices ~w(marin cedar alloy ash ballad coral echo sage shimmer verse)
  @hf_voices ~w(Aiden Ryan Dylan Eric Ono_Anna Serena Sohee Uncle_Fu Vivian)

  @type mode :: :hf_router | :openai_realtime | :custom_realtime
  @type auth_source :: :api_key | :hf_oauth | :none

  @doc "Return curated voice options for a given mode."
  @spec voices_for_mode(mode()) :: [String.t()]
  def voices_for_mode(:openai_realtime), do: @openai_voices
  def voices_for_mode(_), do: @hf_voices

  @doc "Return the config file path (`0600` inside `Oira.Storage.memory_dir/0`)."
  @spec config_path(keyword()) :: Path.t()
  def config_path(opts \\ []) do
    dir = Keyword.get(opts, :data_dir, Storage.memory_dir()) |> Path.expand()
    Path.join(dir, "realtime_config.json")
  end

  @doc "Load raw internal config (including secret API key — never pass directly to UI/logs)."
  @spec load(keyword()) :: map()
  def load(opts \\ []) do
    stored = read_stored(config_path(opts))
    env_mode = parse_mode(System.get_env("OIRA_VOICE_MODE"))
    mode = parse_mode(stored["mode"]) || env_mode || :hf_router

    openai_url =
      non_empty(stored["openai_url"]) ||
        non_empty(System.get_env("OIRA_OPENAI_REALTIME_URL")) ||
        @default_openai_url

    custom_url =
      non_empty(stored["custom_url"]) ||
        non_empty(System.get_env("OIRA_REALTIME_WS_URL")) ||
        @default_custom_url

    openai_api_key =
      non_empty(stored["openai_api_key"]) ||
        non_empty(System.get_env("OPENAI_API_KEY"))

    custom_api_key =
      non_empty(stored["custom_api_key"]) ||
        non_empty(System.get_env("OIRA_REALTIME_API_KEY"))

    openai_voice =
      non_empty(stored["openai_voice"]) ||
        non_empty(System.get_env("OIRA_OPENAI_REALTIME_VOICE")) ||
        @default_openai_voice

    custom_voice =
      non_empty(stored["custom_voice"]) ||
        non_empty(System.get_env("OIRA_REALTIME_VOICE")) ||
        @default_custom_voice

    custom_rate =
      parse_rate(stored["custom_sample_rate"]) ||
        parse_rate(System.get_env("OIRA_REALTIME_SAMPLE_RATE")) ||
        16_000

    custom_native_rate =
      case Map.fetch(stored, "custom_native_rate") do
        {:ok, v} when is_boolean(v) -> v
        _ -> custom_rate == 16_000
      end

    custom_use_hf_token =
      case Map.fetch(stored, "custom_use_hf_token") do
        {:ok, v} when is_boolean(v) -> v
        _ -> true
      end

    %{
      mode: mode,
      openai_url: openai_url,
      openai_api_key: openai_api_key,
      openai_voice: openai_voice,
      custom_url: custom_url,
      custom_api_key: custom_api_key,
      custom_voice: custom_voice,
      custom_sample_rate: custom_rate,
      custom_native_rate: custom_native_rate,
      custom_use_hf_token: custom_use_hf_token
    }
  end

  @doc "Return a safe UI-friendly config snapshot with all API keys masked."
  @spec public_status(keyword()) :: map()
  def public_status(opts \\ []) do
    cfg = load(opts)

    %{
      mode: cfg.mode,
      realtime_mode?: cfg.mode in [:openai_realtime, :custom_realtime],
      openai_url: cfg.openai_url,
      openai_voice: cfg.openai_voice,
      openai_key_configured: is_binary(cfg.openai_api_key),
      openai_key_preview: mask_secret(cfg.openai_api_key),
      custom_url: cfg.custom_url,
      custom_voice: cfg.custom_voice,
      custom_sample_rate: cfg.custom_sample_rate,
      custom_native_rate: cfg.custom_native_rate,
      custom_use_hf_token: cfg.custom_use_hf_token,
      custom_key_configured: is_binary(cfg.custom_api_key),
      custom_key_preview: mask_secret(cfg.custom_api_key),
      active_endpoint: active_endpoint_label(cfg),
      active_model_label: active_model_label(cfg),
      active_host: active_host_label(cfg),
      active_voice: active_voice(cfg),
      active_sample_rate: active_sample_rate(cfg)
    }
  end

  @doc """
  Update and persist configuration atomically with `0600` permissions.

  Accepts string or atom keys. Empty API key values preserve the existing stored key
  unless `clear_openai_key: true` / `clear_custom_key: true` is passed.
  """
  @spec save(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def save(updates, opts \\ []) when is_map(updates) do
    path = config_path(opts)
    File.mkdir_p!(Path.dirname(path))
    current = read_stored(path)

    next =
      current
      |> maybe_put_mode(updates)
      |> maybe_put_url("openai_url", get_param(updates, :openai_url))
      |> maybe_put_url("custom_url", get_param(updates, :custom_url))
      |> maybe_put_str("openai_voice", get_param(updates, :openai_voice))
      |> maybe_put_str("custom_voice", get_param(updates, :custom_voice))
      |> maybe_put_secret("openai_api_key", get_param(updates, :openai_api_key), truthy?(get_param(updates, :clear_openai_key)))
      |> maybe_put_secret("custom_api_key", get_param(updates, :custom_api_key), truthy?(get_param(updates, :clear_custom_key)))
      |> maybe_put_rate("custom_sample_rate", get_param(updates, :custom_sample_rate))
      |> maybe_put_bool("custom_native_rate", get_param(updates, :custom_native_rate))
      |> maybe_put_bool("custom_use_hf_token", get_param(updates, :custom_use_hf_token))

    with :ok <- validate_urls(next),
         :ok <- write_stored(path, next) do
      {:ok, public_status(opts)}
    end
  end

  @doc """
  Resolve the exact runtime connection spec for `Oira.Voice.RealtimeSession`.
  """
  @spec resolve_connection(keyword()) :: {:ok, map()} | {:error, term()}
  def resolve_connection(opts \\ []) do
    cfg = load(opts)
    mode = Keyword.get(opts, :mode, cfg.mode)

    case mode do
      :openai_realtime ->
        url = Keyword.get(opts, :url) || cfg.openai_url
        api_key = Keyword.get(opts, :api_key) || cfg.openai_api_key
        voice = Keyword.get(opts, :voice) || cfg.openai_voice

        cond do
          not valid_ws_or_http_url?(url) ->
            {:error, :invalid_realtime_url}

          not is_binary(api_key) or String.trim(api_key) == "" ->
            {:error, :openai_api_key_required}

          true ->
            {:ok,
             %{
               mode: :openai_realtime,
               url: String.trim(url),
               token: String.trim(api_key),
               auth_header: "authorization",
               sample_rate: 24_000,
               native_rate: false,
               voice: voice,
               model_label: extract_model_label(url, "gpt-realtime"),
               transcription_model: "gpt-4o-mini-transcribe"
             }}
        end

      :custom_realtime ->
        url = Keyword.get(opts, :url) || cfg.custom_url
        explicit_key = Keyword.get(opts, :api_key) || cfg.custom_api_key
        hf_token = if cfg.custom_use_hf_token, do: HFAuth.get_token(), else: nil
        token = non_empty(explicit_key) || non_empty(hf_token)
        sample_rate = Keyword.get(opts, :sample_rate) || cfg.custom_sample_rate
        native_rate = Keyword.get(opts, :native_rate, cfg.custom_native_rate)
        voice = Keyword.get(opts, :voice) || cfg.custom_voice

        if valid_ws_or_http_url?(url) do
          {:ok,
           %{
             mode: :custom_realtime,
             url: String.trim(url),
             token: token,
             auth_header: "authorization",
             sample_rate: sample_rate,
             native_rate: native_rate,
             voice: voice,
             model_label: extract_model_label(url, "custom-realtime"),
             transcription_model: "gpt-4o-transcribe"
           }}
        else
          {:error, :invalid_realtime_url}
        end

      _ ->
        {:error, :not_realtime_mode}
    end
  end

  @doc "Check if a URL is a valid `ws://`, `wss://`, `http://`, or `https://` realtime target."
  @spec valid_ws_or_http_url?(term()) :: boolean()
  def valid_ws_or_http_url?(url) when is_binary(url) do
    trimmed = String.trim(url)

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host}
      when scheme in ["ws", "wss", "http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  def valid_ws_or_http_url?(_), do: false

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp active_endpoint_label(%{mode: :openai_realtime, openai_url: u}), do: u
  defp active_endpoint_label(%{mode: :custom_realtime, custom_url: u}), do: u
  defp active_endpoint_label(_), do: "https://router.huggingface.co"

  defp active_model_label(%{mode: :openai_realtime, openai_url: u}),
    do: extract_model_label(u, "gpt-realtime")

  defp active_model_label(%{mode: :custom_realtime, custom_url: u}) do
    extract_model_label(u, active_host_label(%{mode: :custom_realtime, custom_url: u}))
  end

  defp active_model_label(_), do: "hf-router"

  defp active_host_label(%{mode: :openai_realtime, openai_url: u}), do: uri_host_port(u)
  defp active_host_label(%{mode: :custom_realtime, custom_url: u}), do: uri_host_port(u)
  defp active_host_label(_), do: "router.huggingface.co"

  defp uri_host_port(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and host != "" and port not in [nil, 80, 443] ->
        "#{host}:#{port}"

      %URI{host: host} when is_binary(host) and host != "" ->
        host

      _ ->
        url
    end
  end

  defp uri_host_port(_), do: "custom-ws"

  defp active_voice(%{mode: :openai_realtime, openai_voice: v}), do: v
  defp active_voice(%{mode: :custom_realtime, custom_voice: v}), do: v
  defp active_voice(_), do: Oira.Voice.TTS.voice()

  defp active_sample_rate(%{mode: :openai_realtime}), do: 24_000
  defp active_sample_rate(%{mode: :custom_realtime, custom_sample_rate: r}), do: r
  defp active_sample_rate(_), do: 16_000

  defp extract_model_label(url, default) do
    case URI.parse(url) do
      %URI{query: q} when is_binary(q) ->
        URI.decode_query(q) |> Map.get("model") || default

      _ ->
        default
    end
  end

  defp parse_mode(:hf_router), do: :hf_router
  defp parse_mode(:openai_realtime), do: :openai_realtime
  defp parse_mode(:custom_realtime), do: :custom_realtime
  defp parse_mode("hf_router"), do: :hf_router
  defp parse_mode("openai_realtime"), do: :openai_realtime
  defp parse_mode("custom_realtime"), do: :custom_realtime
  defp parse_mode(_), do: nil

  defp parse_rate(r) when r in [16_000, 24_000], do: r
  defp parse_rate("16000"), do: 16_000
  defp parse_rate("24000"), do: 24_000
  defp parse_rate(_), do: nil

  defp get_param(map, atom_key) do
    case Map.fetch(map, atom_key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(atom_key))
    end
  end

  defp maybe_put_mode(acc, updates) do
    case parse_mode(get_param(updates, :mode)) do
      nil -> acc
      mode -> Map.put(acc, "mode", Atom.to_string(mode))
    end
  end

  defp maybe_put_url(acc, _k, nil), do: acc
  defp maybe_put_url(acc, k, v) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: acc, else: Map.put(acc, k, trimmed)
  end
  defp maybe_put_url(acc, _k, _), do: acc

  defp maybe_put_str(acc, _k, nil), do: acc
  defp maybe_put_str(acc, k, v) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: acc, else: Map.put(acc, k, trimmed)
  end
  defp maybe_put_str(acc, _k, _), do: acc

  defp maybe_put_secret(acc, k, _v, true), do: Map.delete(acc, k)
  defp maybe_put_secret(acc, _k, nil, false), do: acc
  defp maybe_put_secret(acc, k, v, false) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed == "", do: acc, else: Map.put(acc, k, trimmed)
  end
  defp maybe_put_secret(acc, _k, _, false), do: acc

  defp maybe_put_rate(acc, k, v) do
    case parse_rate(v) do
      nil -> acc
      r -> Map.put(acc, k, r)
    end
  end

  defp maybe_put_bool(acc, _k, nil), do: acc
  defp maybe_put_bool(acc, k, v) when is_boolean(v), do: Map.put(acc, k, v)
  defp maybe_put_bool(acc, k, "true"), do: Map.put(acc, k, true)
  defp maybe_put_bool(acc, k, "false"), do: Map.put(acc, k, false)
  defp maybe_put_bool(acc, _k, _), do: acc

  defp truthy?(v) when v in [true, "true", "1"], do: true
  defp truthy?(_), do: false

  defp validate_urls(map) do
    cond do
      is_binary(map["openai_url"]) and not valid_ws_or_http_url?(map["openai_url"]) ->
        {:error, :invalid_openai_url}

      is_binary(map["custom_url"]) and not valid_ws_or_http_url?(map["custom_url"]) ->
        {:error, :invalid_custom_url}

      true ->
        :ok
    end
  end

  defp read_stored(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(raw) do
      decoded
    else
      _ -> %{}
    end
  end

  defp write_stored(path, data) do
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    payload = Jason.encode!(data)

    with :ok <- File.write(tmp, payload),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      err ->
        _ = File.rm(tmp)
        err
    end
  end

  defp non_empty(s) when is_binary(s) do
    trimmed = String.trim(s)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp mask_secret(nil), do: nil

  defp mask_secret(secret) when is_binary(secret) do
    len = String.length(secret)

    cond do
      len <= 8 -> "••••"
      true -> String.slice(secret, 0, 4) <> "…" <> String.slice(secret, len - 4, 4)
    end
  end
end
