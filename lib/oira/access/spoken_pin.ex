defmodule Oira.Access.SpokenPin do
  @moduledoc """
  Physical-presence acoustic pairing announcer for Reachy Mini.

  Speaks a single-use 6-digit pairing code **only** through the robot's physical
  5W speaker in the room — never sent to the browser, never written to logs, and
  never echoed into cloud microphones (`RobotConversationLoop` pauses and
  `RealtimeSession` mutes outbound mic PCM during playback).

  ## Two-Tier Synthesis (Zero Dead-Ends)
  1. **Natural AI Voice (`Oira.Voice.TTS`)** when Hugging Face / configured TTS is
     authenticated and reachable (`Qwen3-TTS Aiden` or active preset), layered
     with a welcoming 50 Hz `GestureDirector` motion + `HeadWobbler` when awake.
  2. **Instant 100% Offline Fallback (`espeak-ng` on Linux CM4 / `say` on macOS)**
     when not yet signed in to Hugging Face, offline, or if cloud TTS times out —
     so an owner sitting next to their robot can *always* pair without SSH.
  """

  require Logger

  alias Oira.Body
  alias Oira.Companion.HFAuth
  alias Oira.Motion.{HeadWobbler, Manager}
  alias Oira.Sleep
  alias Oira.Voice.{GestureDirector, RealtimeSession, RobotConversationLoop, TTS}

  @ai_tts_timeout_ms 10_000
  @realtime_mute_ms 15_000

  @doc """
  Build a clear, slow-paced spoken announcement reading the 6 digits in two
  3-digit groups twice (EN or ES).
  """
  @spec build_speech(String.t(), String.t()) :: String.t()
  def build_speech(pin, lang \\ "en") when is_binary(pin) do
    digits =
      pin
      |> String.trim()
      |> String.graphemes()

    {first_half, second_half} = Enum.split(digits, 3)
    grouped = "#{Enum.join(first_half, ", ")}... #{Enum.join(second_half, ", ")}"

    if lang == "es" do
      "Tu código de acceso de Oira es: #{grouped}. Repito: #{grouped}."
    else
      "Your Oira pairing code is: #{grouped}. Again: #{grouped}."
    end
  end

  @doc """
  Speak `pin` aloud through Reachy Mini's speaker with mic-privacy muting and
  embodied welcoming motion. Returns `:ok` or `{:error, reason}`.
  """
  @spec announce(String.t(), keyword()) :: :ok | {:error, term()}
  def announce(pin, opts \\ []) when is_binary(pin) do
    lang = if Keyword.get(opts, :language) == "es", do: "es", else: "en"
    text = build_speech(pin, lang)
    play_fn = Keyword.get(opts, :play_fn)

    was_listening? = safe_pause_rest_mic()
    _ = RealtimeSession.mute_mic_for(@realtime_mute_ms)

    try do
      case synthesize_wav(text, lang, opts) do
        {:ok, wav, engine} when is_binary(wav) and byte_size(wav) > 0 ->
          Logger.info("[Access.SpokenPin] Speaking pairing code aloud (#{engine}, #{lang})")

          if is_function(play_fn, 1) do
            play_fn.(wav)
          else
            play_with_embodied_motion(wav)
          end

          :ok

        {:error, reason} ->
          Logger.warning("[Access.SpokenPin] Unable to speak pairing code: #{inspect(reason)}")
          {:error, reason}
      end
    after
      if was_listening?, do: safe_resume_rest_mic()
    end
  end

  @doc false
  @spec synthesize_wav(String.t(), String.t(), keyword()) ::
          {:ok, binary(), :ai_tts | :offline_espeak | :offline_say} | {:error, term()}
  def synthesize_wav(text, lang, opts \\ []) when is_binary(text) do
    ai_tts_fn = Keyword.get(opts, :ai_tts_fn, &default_ai_tts/2)
    offline_fn = Keyword.get(opts, :offline_fn, &default_offline_tts/2)

    case ai_tts_fn.(text, lang) do
      {:ok, wav} when is_binary(wav) and byte_size(wav) > 0 ->
        {:ok, wav, :ai_tts}

      _fallback ->
        offline_fn.(text, lang)
    end
  end

  # ===========================================================================
  # Tier 1: Natural AI Voice (when configured & authenticated)
  # ===========================================================================

  defp default_ai_tts(text, lang) do
    if ai_tts_available?() do
      case TTS.synthesize(text, language: lang, timeout_ms: @ai_tts_timeout_ms) do
        {:ok, %TTS.AudioResult{audio: wav}} when is_binary(wav) and byte_size(wav) > 0 ->
          {:ok, wav}

        other ->
          {:error, other}
      end
    else
      {:error, :ai_tts_not_authenticated}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    _, reason -> {:error, reason}
  end

  defp ai_tts_available? do
    case TTS.adapter() do
      Oira.Voice.TTS.HuggingFace ->
        Process.whereis(HFAuth) != nil and HFAuth.authenticated?()

      _other ->
        true
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # ===========================================================================
  # Tier 2: Instant 100% Offline Local TTS (espeak-ng on CM4 / say on macOS)
  # ===========================================================================

  defp default_offline_tts(text, lang) do
    cond do
      espeak = System.find_executable("espeak-ng") || System.find_executable("espeak") ->
        synthesize_with_espeak(espeak, text, lang)

      say_bin = System.find_executable("say") ->
        synthesize_with_macos_say(say_bin, text, lang)

      true ->
        {:error, :no_local_tts_available}
    end
  end

  defp synthesize_with_espeak(espeak_bin, text, lang) do
    tmp_path = temp_audio_path("wav")
    voice = if lang == "es", do: "es", else: "en"

    try do
      case System.cmd(espeak_bin, ["-s", "128", "-g", "10", "-v", voice, "-w", tmp_path, text],
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          case File.read(tmp_path) do
            {:ok, wav} when byte_size(wav) > 44 -> {:ok, wav, :offline_espeak}
            _ -> {:error, :empty_espeak_wav}
          end

        {err, code} ->
          {:error, {:espeak_failed, code, String.trim(err)}}
      end
    after
      _ = File.rm(tmp_path)
    end
  end

  defp synthesize_with_macos_say(say_bin, text, lang) do
    tmp_path = temp_audio_path("wav")
    voice_args = if lang == "es", do: ["-v", "Monica"], else: []

    try do
      args = voice_args ++ ["--data-format=LEI16@16000", "--file-format=WAVE", "-o", tmp_path, text]

      case System.cmd(say_bin, args, stderr_to_stdout: true) do
        {_, 0} ->
          case File.read(tmp_path) do
            {:ok, wav} when byte_size(wav) > 44 -> {:ok, wav, :offline_say}
            _ -> {:error, :empty_say_wav}
          end

        {err, code} ->
          {:error, {:say_failed, code, String.trim(err)}}
      end
    after
      _ = File.rm(tmp_path)
    end
  end

  defp temp_audio_path(ext) do
    id = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    Path.join(System.tmp_dir!(), "oira_pin_#{id}.#{ext}")
  end

  # ===========================================================================
  # Embodied Playback & Microphone Privacy Guards
  # ===========================================================================

  defp play_with_embodied_motion(wav) do
    awake_armed? = motion_ready?()

    if awake_armed? do
      GestureDirector.perform("welcoming2", %{source: :pairing, latency_ms: 0},
        mode: :play,
        max_duration_s: 3.5,
        kind: :pairing
      )
    end

    wobble_pid = if awake_armed?, do: HeadWobbler.start_for_wav(wav), else: nil

    try do
      RobotConversationLoop.play_wav_blocking(wav)
    after
      if wobble_pid, do: HeadWobbler.stop(wobble_pid)
    end
  end

  defp motion_ready? do
    Body.armed_ready?() and Sleep.phase() == :awake and Process.whereis(Manager) != nil
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp safe_pause_rest_mic do
    if Process.whereis(RobotConversationLoop) != nil and RobotConversationLoop.active?() do
      _ = RobotConversationLoop.stop_listening()
      true
    else
      false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp safe_resume_rest_mic do
    if Process.whereis(RobotConversationLoop) != nil do
      _ = RobotConversationLoop.start_listening()
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
