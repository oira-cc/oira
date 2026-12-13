defmodule Oira.Voice.Cache do
  @moduledoc """
  Caches synthesized audio to avoid re-synthesis.

  Cache key: sha256(length-prefixed voice + text)
  Cache format: Raw int16 PCM files

  ## Directory Structure

      priv/voice_cache/
      ├── a1b2c3d4e5f6g7h8.pcm    # Cached audio
      ├── a1b2c3d4e5f6g7h8.meta   # Metadata (duration, voice)
      └── ...

  ## AI-Native Design

  The cache is inspectable with standard tools:
  - `ls priv/voice_cache/` to see cached entries
  - `cat *.meta | jq .` to see metadata
  - `aplay -f S16_LE -r 24000 -c 1 *.pcm` to play cached audio
  """

  require Logger

  @cache_dir "priv/voice_cache"

  @doc """
  Generate cache key from text and voice.
  """
  @spec cache_key(String.t(), String.t()) :: String.t()
  def cache_key(text, voice) do
    payload = <<byte_size(voice)::64, voice::binary, byte_size(text)::64, text::binary>>

    :crypto.hash(:sha256, payload)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  @doc """
  Get cached audio if available.
  """
  @spec get(String.t()) :: {:ok, binary(), map()} | :miss
  def get(key) do
    pcm_path = cache_path(key, "pcm")
    meta_path = cache_path(key, "meta")

    with {:ok, audio} <- File.read(pcm_path),
         {:ok, meta_json} <- File.read(meta_path),
         {:ok, meta} <- Jason.decode(meta_json) do
      Logger.debug("[Voice.Cache] Hit: #{key}")
      {:ok, audio, meta}
    else
      _ ->
        Logger.debug("[Voice.Cache] Miss: #{key}")
        :miss
    end
  end

  @doc """
  Store audio in cache.
  """
  @spec put(String.t(), binary(), map()) :: :ok | {:error, term()}
  def put(key, audio, meta) when is_binary(audio) and is_map(meta) do
    try do
      File.mkdir_p!(cache_dir())

      pcm_path = cache_path(key, "pcm")
      meta_path = cache_path(key, "meta")

      # Add timestamp to meta
      meta = Map.put(meta, "cached_at", DateTime.utc_now() |> DateTime.to_iso8601())

      File.write!(pcm_path, audio)
      File.write!(meta_path, Jason.encode!(meta, pretty: true))

      Logger.debug("[Voice.Cache] Stored: #{key} (#{byte_size(audio)} bytes)")
      :ok
    rescue
      e ->
        Logger.warning("[Voice.Cache] Failed to store #{key}: #{inspect(e)}")
        {:error, e}
    end
  end

  @doc """
  Check if key exists in cache.
  """
  @spec exists?(String.t()) :: boolean()
  def exists?(key) do
    pcm_path = cache_path(key, "pcm")
    File.exists?(pcm_path)
  end

  @doc """
  Delete cached entry.
  """
  @spec delete(String.t()) :: :ok
  def delete(key) do
    File.rm(cache_path(key, "pcm"))
    File.rm(cache_path(key, "meta"))
    :ok
  end

  @doc """
  Clear all cached audio.
  """
  @spec clear() :: :ok
  def clear do
    Logger.info("[Voice.Cache] Clearing cache")
    File.rm_rf!(cache_dir())
    File.mkdir_p!(cache_dir())
    :ok
  end

  @doc """
  Get cache statistics.
  """
  @spec stats() :: map()
  def stats do
    dir = cache_dir()

    if File.dir?(dir) do
      files = Path.wildcard(Path.join(dir, "*.pcm"))

      total_size =
        Enum.reduce(files, 0, fn f, acc ->
          case File.stat(f) do
            {:ok, %{size: size}} -> acc + size
            _ -> acc
          end
        end)

      %{
        entries: length(files),
        total_bytes: total_size,
        total_mb: Float.round(total_size / 1_048_576, 2),
        cache_dir: dir
      }
    else
      %{entries: 0, total_bytes: 0, total_mb: 0.0, cache_dir: dir}
    end
  end

  @doc """
  List all cached entries with metadata.
  """
  @spec list() :: [map()]
  def list do
    dir = cache_dir()

    if File.dir?(dir) do
      Path.wildcard(Path.join(dir, "*.meta"))
      |> Enum.map(fn meta_path ->
        key = Path.basename(meta_path, ".meta")

        case File.read(meta_path) do
          {:ok, json} ->
            case Jason.decode(json) do
              {:ok, meta} -> Map.put(meta, "cache_key", key)
              _ -> nil
            end

          _ ->
            nil
        end
      end)
      |> Enum.reject(&is_nil/1)
    else
      []
    end
  end

  # Private helpers

  defp cache_dir do
    Application.app_dir(:oira, @cache_dir)
  end

  defp cache_path(key, ext) do
    Path.join(cache_dir(), "#{key}.#{ext}")
  end
end
