defmodule Oira.Sound do
  @moduledoc """
  Sound playback for behaviors.

  Uses system audio (aplay on Linux, afplay on macOS).
  Non-blocking - spawns process for each sound.

  ## Sound Library

  Sounds are stored in `priv/sounds/`:

      priv/sounds/
      ├── expressions/     # Emotion sounds
      │   ├── confused1.wav
      │   ├── dance1.wav
      │   ├── impatient1.wav
      │   └── count.wav
      └── system/          # System sounds
          ├── wake_up.wav
          └── go_sleep.wav

  ## Usage

      # Play a sound (non-blocking)
      Sound.play("expressions/dance1.wav")

      # Play with delay
      Sound.play_after("expressions/dance1.wav", 500)

      # Stop all sounds
      Sound.stop_all()

      # List available sounds
      Sound.list()
      # => ["expressions/confused1.wav", "expressions/dance1.wav", ...]
  """

  require Logger

  @sounds_path "priv/sounds"

  @doc """
  Play sound file. Non-blocking.

  Returns `:ok` immediately and plays sound in background.
  """
  @spec play(String.t()) :: :ok | {:error, term()}
  def play(path) when is_binary(path) do
    full_path = resolve_path(path)

    if File.exists?(full_path) do
      spawn(fn -> play_sync(full_path) end)
      :ok
    else
      Logger.warning("[Sound] File not found: #{full_path}")
      {:error, :not_found}
    end
  end

  def play(nil), do: :ok

  @doc """
  Play sound after delay (milliseconds).
  """
  @spec play_after(String.t(), non_neg_integer()) :: :ok
  def play_after(path, delay_ms) when delay_ms > 0 do
    spawn(fn ->
      Process.sleep(delay_ms)
      play(path)
    end)

    :ok
  end

  def play_after(path, _), do: play(path)

  @doc """
  Play sound and return task for synchronization.

  Useful when you need to know when sound finishes.
  """
  @spec play_async(String.t()) :: Task.t() | nil
  def play_async(path) when is_binary(path) do
    full_path = resolve_path(path)

    if File.exists?(full_path) do
      Task.async(fn -> play_sync(full_path) end)
    else
      Logger.warning("[Sound] File not found: #{full_path}")
      nil
    end
  end

  def play_async(nil), do: nil

  @doc """
  Play raw WAV binary directly on the host/CM4 speaker (non-blocking).

  On Reachy Mini CM4 (Linux ALSA), prefers `plug:reachymini_audio_sink` (from
  Reachy's `~/.asoundrc`) so 24kHz TTS WAVs resample cleanly to the XMOS 5W
  speaker without blocking other ALSA streams, falling back to `default`.
  """
  @spec play_wav_binary(binary(), keyword()) :: :ok | {:error, term()}
  def play_wav_binary(wav_bytes, opts \\ [])

  def play_wav_binary(wav_bytes, opts) when is_binary(wav_bytes) and byte_size(wav_bytes) > 0 do
    tmp_dir = Path.join(System.tmp_dir!(), "oira_sound")
    File.mkdir_p!(tmp_dir)
    path = Path.join(tmp_dir, "tts_#{System.unique_integer([:positive])}.wav")
    device = Keyword.get(opts, :alsa_device)

    case File.write(path, wav_bytes) do
      :ok ->
        play_fn = fn ->
          try do
            play_sync(path, device)
          after
            _ = File.rm(path)
          end
        end

        if Process.whereis(Oira.IOTasks) do
          Task.Supervisor.start_child(Oira.IOTasks, play_fn)
        else
          spawn(play_fn)
        end

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def play_wav_binary(_, _), do: {:error, :empty_audio}

  @doc """
  Stop all playing sounds.
  """
  @spec stop_all() :: :ok
  def stop_all do
    case :os.type() do
      {:unix, :darwin} ->
        System.cmd("pkill", ["-x", "afplay"], stderr_to_stdout: true)

      {:unix, _} ->
        System.cmd("pkill", ["-x", "aplay"], stderr_to_stdout: true)
    end

    :ok
  end

  @doc """
  List available sounds.

  Returns relative paths from the sounds directory.
  """
  @spec list() :: [String.t()]
  def list do
    sounds_dir()
    |> Path.join("**/*.wav")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, sounds_dir()))
    |> Enum.sort()
  end

  @doc """
  List sounds by category.
  """
  @spec list_by_category() :: %{String.t() => [String.t()]}
  def list_by_category do
    list()
    |> Enum.group_by(fn path ->
      path
      |> Path.dirname()
      |> String.replace("/", "")
      |> case do
        "" -> "root"
        dir -> dir
      end
    end)
  end

  @doc """
  Check if sound exists.
  """
  @spec exists?(String.t()) :: boolean()
  def exists?(path) when is_binary(path) do
    path
    |> resolve_path()
    |> File.exists?()
  end

  def exists?(_), do: false

  @doc """
  Get sound duration in milliseconds.

  Uses ffprobe if available, otherwise estimates from file size.
  """
  @spec duration_ms(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def duration_ms(path) when is_binary(path) do
    full_path = resolve_path(path)

    if File.exists?(full_path) do
      case get_duration_ffprobe(full_path) do
        {:ok, ms} -> {:ok, ms}
        _ -> estimate_duration(full_path)
      end
    else
      {:error, :not_found}
    end
  end

  # ============================================================================
  # Private
  # ============================================================================

  defp resolve_path(path) do
    if Path.type(path) == :absolute do
      path
    else
      Path.join(sounds_dir(), path)
    end
  end

  defp sounds_dir do
    case Application.get_env(:oira, :sounds_path) do
      nil -> Application.app_dir(:oira, @sounds_path)
      path -> path
    end
  rescue
    # During compilation, app_dir may not be available
    _ -> Path.join(File.cwd!(), "priv/sounds")
  end

  defp play_sync(path, alsa_device \\ nil) do
    Logger.debug("[Sound] Playing: #{path}")

    case :os.type() do
      {:unix, :darwin} ->
        System.cmd("afplay", [path], stderr_to_stdout: true)

      {:unix, _} ->
        play_linux_aplay(path, alsa_device)
    end

    Logger.debug("[Sound] Finished: #{path}")
    :ok
  end

  defp play_linux_aplay(path, explicit_device) do
    devices =
      case explicit_device || System.get_env("OIRA_ALSA_DEVICE") do
        dev when is_binary(dev) and dev != "" ->
          [dev]

        _ ->
          if reachy_alsa_configured?(),
            do: ["plug:reachymini_audio_sink", "plughw:0,0", "default"],
            else: ["default"]
      end

    Enum.reduce_while(devices, :error, fn dev, _acc ->
      case System.cmd("aplay", ["-q", "-D", dev, path], stderr_to_stdout: true) do
        {_out, 0} -> {:halt, :ok}
        {out, code} ->
          Logger.debug("[Sound] aplay -D #{dev} exited #{code}: #{String.trim(out)}")
          {:cont, :error}
      end
    end)
  end

  defp reachy_alsa_configured? do
    case System.user_home() do
      home when is_binary(home) ->
        asoundrc = Path.join(home, ".asoundrc")
        File.exists?(asoundrc) and String.contains?(File.read!(asoundrc), "reachymini_audio_sink")

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp get_duration_ffprobe(path) do
    case System.cmd("ffprobe", [
           "-v", "error",
           "-show_entries", "format=duration",
           "-of", "default=noprint_wrappers=1:nokey=1",
           path
         ],
         stderr_to_stdout: true
       ) do
      {output, 0} ->
        case Float.parse(String.trim(output)) do
          {seconds, _} -> {:ok, round(seconds * 1000)}
          _ -> {:error, :parse_error}
        end

      _ ->
        {:error, :ffprobe_failed}
    end
  rescue
    _ -> {:error, :ffprobe_not_found}
  end

  defp estimate_duration(path) do
    # Rough estimate for 16-bit 44.1kHz mono WAV
    # ~88 KB per second
    case File.stat(path) do
      {:ok, %{size: size}} ->
        # Subtract 44 byte header, estimate duration
        bytes = max(size - 44, 0)
        ms = round(bytes / 88.2)
        {:ok, ms}

      _ ->
        {:error, :stat_failed}
    end
  end
end
