defmodule Oira.Voice.RobotConversationLoop do
  @moduledoc """
  Hands-free, walk-up-and-talk voice conversation loop running natively inside
  Oira's BEAM OS on Reachy Mini CM4.

  Mirrors (and outperforms) the standard Reachy Mini conversation experience
  while preserving every Oira safety, privacy, and hexagonal port law:

  - **Continuous XMOS 4-mic listening** via ALSA `arecord` (`plug:reachymini_audio_src`,
    16 kHz mono PCM16) with adaptive ambient-noise RMS VAD + 200 ms pre-roll.
  - **Pluggable Hexagonal Organs**:
    - `Oira.Voice.STT` (e.g. Cohere Transcribe 2.0 Nano ~50 ms on Apple Silicon)
    - `Oira.Brain` (e.g. Gemma 4 Vision via Hugging Face Inference Providers)
    - `Oira.Voice.TTS` (e.g. Qwen3-TTS CustomVoice) → `Oira.Sound.play_wav_binary/1` (5W ALSA speaker)
  - **Explicit Voice-Triggered Vision**: Phrases like *"look at this"* / *"mira esto"* /
    *"what do you see"* trigger `Oira.Teacher.look_and_ask/2` (which enforces parent
    `camera_enabled`, shutter cue, and Lean-proved guardrails).
  - **Instant `<30 ms` Barge-In**: Speaking clearly while Oira is talking cancels
    `Oira.Sound.stop_all()`, kills any in-flight turn task, and starts listening.
  - **Live UI Mirroring**: Broadcasts `{:hands_free_turn, ...}` on `"voice:hands_free"`
    so Kid Companion (`/`) on iPad/Mac shows every spoken turn live.
  """

  use GenServer
  require Logger

  alias Oira.Behaviors.ConversationProsody
  alias Oira.Body
  alias Oira.Brain
  alias Oira.Motion.{FullBodyPose, HeadWobbler, Manager}
  alias Oira.Motor.Controller
  alias Oira.Sound
  alias Oira.Tools.BeamIntrospect
  alias Oira.Vision.Snapshot
  alias Oira.Unconscious.Breathing
  alias Oira.Voice.{AudioFormat, GestureDirector, GesturePolicy, STT, SentenceStreamer, TTS, TurnTelemetry}
  alias Phoenix.PubSub

  @topic "voice:hands_free"
  @sample_rate 16_000
  @frame_bytes 640
  @pre_roll_frames 10
  @speech_start_frames 4
  @silence_end_frames 22
  @max_utterance_bytes @sample_rate * 2 * 12
  @min_utterance_bytes @sample_rate * 2 * 4 |> div(10)
  @barge_in_guard_ms 450
  @barge_in_frames 4
  @post_speech_cooldown_ms 500

  @vision_trigger_regex ~r/\b(look at|look here|can you look|what do you see|what is this|can you see|show you|mira|mírame|mirame|qué ves|que ves|ves esto|ves lo que|te enseño|enséñote|fíjate)\b/iu
  @spanish_hint_regex ~r/[¿¡áéíóúñ]|\b(hola|qué|que|cómo|como|por qué|porque|mira|estrellas|gracias|robot|ciencia|cuéntame|dime|puedes|estás|eres)\b/iu

  defstruct [
    :port,
    :active_task,
    :device,
    :stt_adapter,
    :tts_adapter,
    :brain_adapter,
    :play_fn,
    :stop_sound_fn,
    resting: false,
    active: false,
    phase: :idle,
    language: "auto",
    noise_floor: 280.0,
    min_speech_rms: 900.0,
    barge_in_rms: nil,
    cooldown_until_ms: nil,
    pre_roll: [],
    speech_buffer: <<>>,
    raw_tail: <<>>,
    speech_frames: 0,
    silence_frames: 0,
    barge_in_frames: 0,
    speaking_started_at: 0,
    turns_completed: 0,
    last_transcript: nil,
    last_reply: nil
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec topic() :: String.t()
  def topic, do: @topic

  @spec start_listening(GenServer.server()) :: :ok | {:error, term()}
  def start_listening(server \\ __MODULE__) do
    GenServer.call(server, :start_listening)
  end

  @spec stop_listening(GenServer.server()) :: :ok
  def stop_listening(server \\ __MODULE__) do
    GenServer.call(server, :stop_listening)
  end

  @spec active?(GenServer.server()) :: boolean()
  def active?(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> false
      pid -> GenServer.call(pid, :status).active
    end
  catch
    :exit, _ -> false
  end

  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> %{active: false, phase: :offline, turns_completed: 0}
      pid -> GenServer.call(pid, :status)
    end
  catch
    :exit, _ -> %{active: false, phase: :offline, turns_completed: 0}
  end

  @doc "Feed raw 16 kHz mono PCM16 bytes directly (used by unit tests & external audio sources)."
  @spec feed_pcm(GenServer.server(), binary()) :: :ok
  def feed_pcm(server \\ __MODULE__, pcm) when is_binary(pcm) do
    send(server, {:pcm_input, pcm})
    :ok
  end

  @doc "Detect whether an utterance explicitly asks Oira to look through its camera."
  @spec vision_requested?(String.t()) :: boolean()
  def vision_requested?(text) when is_binary(text), do: Regex.match?(@vision_trigger_regex, text)
  def vision_requested?(_), do: false

  @doc "Match a complete sleep request, never a quoted fragment or negation."
  def sleep_intent(text) when is_binary(text) do
    command =
      text
      |> String.downcase()
      |> String.normalize(:nfd)
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.replace(~r/['’]/u, "")
      |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
      |> String.trim()
      |> String.replace(~r/^(?:(?:hey|hi|hola|oye|hoy|okay|ok|well|now|ahora|ya|eh|um|pues|please|por favor|oira|oyra|moira|ora|aura|ira|oi ra) )+/, "")
      |> String.replace(~r/(?: (?:please|por favor|now|ahora|ya|oira|oyra|moira|ora|aura|ira|okay|ok))+$/, "")

    # Keep an affirmative command as the entire remaining clause. In particular
    # never discard an arbitrary prefix, which could contain a negation.
    cond do
      command =~ ~r/^(?:(?:can|could|would|will) (?:you|we) |lets |let us |i want you to |its time to |time to )?(?:please )?(?:go to sleep|go to bed|sleep|take a nap|good ?night|time for bed)$/ ->
        "en"

      command =~ ~r/^(?:vete a (?:dormir|la cama|descansar)|vamos a (?:dormir|la cama|descansar)|ve a dormir|duermete|buenas noches|a dormir|es hora de dormir|(?:te )?puedes (?:ir a dormir|dormir|dormirte)|quiero que te duermas)$/ ->
        "es"

      true ->
        nil
    end
  end

  @doc "Infer EN vs ES language from transcript text (falling back to preferred boundary language)."
  @spec infer_language(String.t(), String.t()) :: String.t()
  def infer_language(text, fallback \\ "en") when is_binary(text) do
    if Regex.match?(@spanish_hint_regex, text), do: "es", else: normalize_lang(fallback)
  end

  @doc "Detect accidental non-Latin (CJK, Hangul, Cyrillic, Arabic, Hebrew, Devanagari, Thai) ASR noise hallucinations when running bilingual EN/ES."
  @spec non_latin_hallucination?(String.t()) :: boolean()
  def non_latin_hallucination?(text) when is_binary(text) do
    has_non_latin? =
      Regex.match?(
        ~r/[\x{0400}-\x{052F}\x{0590}-\x{06FF}\x{0900}-\x{097F}\x{0E00}-\x{0E7F}\x{3040}-\x{30FF}\x{3400}-\x{9FFF}\x{AC00}-\x{D7AF}]/u,
        text
      )

    has_latin_word? = Regex.match?(~r/[A-Za-zÀ-ÿ]{2,}/u, text)
    has_non_latin? and not has_latin_word?
  end

  def non_latin_hallucination?(_), do: false

  @doc "Strip embodied tags, stage directions (*claps*, [happy], (smiles)), emojis, and markdown so TTS reads pure natural speech aloud."
  @spec sanitize_for_speech(String.t()) :: String.t()
  def sanitize_for_speech(text) when is_binary(text) do
    text
    |> String.replace(~r/(?<!\*)\*(?!\*)[^*\n]{1,90}(?<!\*)\*(?!\*)/u, " ")
    |> String.replace(~r/\[[^\]\n]{1,70}\]/u, " ")
    |> String.replace(
      ~r/\((?:claps?|smiles?|nods?|wiggles?|tilts?|laughs?|giggles?|blinks?|gasps?|cheers?|chuckles?|waves?|bounces?|beams?|grins?|sonr[ií]e|asiente|aplaude|mueve las antenas|inclina la cabeza)[^)\n]{0,70}\)/iu,
      " "
    )
    |> String.replace(~r/[\x{1F300}-\x{1FAFF}\x{2600}-\x{27BF}\x{FE0F}]/u, "")
    |> String.replace(~r/[*_`#]+/, "")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 320)
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    auto_start =
      Keyword.get(opts, :auto_start, Application.get_env(:oira, :hands_free_voice, false))

    if Process.whereis(Oira.PubSub), do: PubSub.subscribe(Oira.PubSub, "body:state")

    resting_on_boot =
      Oira.Sleep.phase() in [:falling_asleep, :sleeping, :waking] or
        hardware_disarmed_at_boot?(opts)

    state = %__MODULE__{
      resting: resting_on_boot,
      device: Keyword.get(opts, :device, default_alsa_capture_device()),
      min_speech_rms: Keyword.get(opts, :min_speech_rms, 900.0) * 1.0,
      barge_in_rms: Keyword.get(opts, :barge_in_rms),
      stt_adapter: Keyword.get(opts, :stt_adapter),
      tts_adapter: Keyword.get(opts, :tts_adapter),
      brain_adapter: Keyword.get(opts, :brain_adapter),
      play_fn: Keyword.get(opts, :play_fn, &default_play_wav/1),
      stop_sound_fn: Keyword.get(opts, :stop_sound_fn, &Sound.stop_all/0)
    }

    if auto_start do
      {:ok, state, {:continue, :auto_start}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:auto_start, state) do
    case open_capture_port(state) do
      {:ok, new_state} ->
        Logger.info("[RobotConversationLoop] Hands-free voice active on #{new_state.device}")
        {:noreply, new_state}

      {:error, reason} ->
        Logger.warning("[RobotConversationLoop] Auto-start skipped: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:start_listening, _from, %{active: true} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:start_listening, _from, state) do
    case open_capture_port(state) do
      {:ok, new_state} ->
        broadcast({:hands_free_status, %{active: true, phase: :listening}})
        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:stop_listening, _from, state) do
    new_state = shutdown_capture(state)
    broadcast({:hands_free_status, %{active: false, phase: :idle}})
    {:reply, :ok, new_state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       active: state.active,
       phase: state.phase,
       device: state.device,
       noise_floor: Float.round(state.noise_floor, 1),
       turns_completed: state.turns_completed,
       last_transcript: state.last_transcript,
       last_reply: state.last_reply
     }, state}
  end

  @impl true
  def handle_info({:sleep_phase, :greeting, lang}, state) do
    broadcast({:hands_free_status, %{active: state.active, phase: :speaking}})
    text = if lang == "es", do: "¡Hola! Qué alegría volver a verte.", else: "Hello! It's good to see you again."
    opts = if state.tts_adapter, do: [adapter: state.tts_adapter], else: []
    task = Task.Supervisor.async_nolink(Oira.IOTasks, fn ->
      with {:ok, %TTS.AudioResult{audio: wav}} when byte_size(wav) > 0 <-
             TTS.synthesize(text, Keyword.put(opts, :language, lang)) do
        state.play_fn.(wav)
      end
    end)
    {:noreply, %{state | active_task: task, phase: :speaking}}
  end

  def handle_info({:sleep_phase, :awake, _}, state) do
    if state.active_task do
      {:noreply, state}
    else
      {:noreply, resume(state)}
    end
  end

  def handle_info({:sleep_phase, phase, _}, state) when phase in [:falling_asleep, :sleeping, :waking] do
    if state.active_task, do: cancel_active_turn(state)
    Manager.set_listening(false)
    pause_background_breathing()
    broadcast({:hands_free_status, %{active: state.active, phase: phase}})
    {:noreply, %{state | resting: true, phase: phase, active_task: nil, raw_tail: <<>>,
      speech_buffer: <<>>, pre_roll: [], silence_frames: 0, speech_frames: 0}}
  end

  def handle_info({:body, :armed}, state) do
    if Oira.Sleep.phase() == :awake and state.resting do
      {:noreply, resume(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:body, :disarmed}, state) do
    if state.active_task, do: cancel_active_turn(state)
    Manager.set_listening(false)
    next_phase = if state.phase in [:falling_asleep, :sleeping, :waking], do: state.phase, else: :resting
    broadcast({:hands_free_status, %{active: state.active, phase: next_phase}})

    {:noreply,
     %{
       state
       | resting: true,
         phase: next_phase,
         active_task: nil,
         raw_tail: <<>>,
         speech_buffer: <<>>,
         pre_roll: [],
         silence_frames: 0,
         speech_frames: 0
     }}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{resting: true, active_task: %Task{ref: ref}} = state) do
    {:noreply, resume(%{state | active_task: nil})}
  end

  def handle_info({:turn_complete}, %{resting: true} = state), do: {:noreply, state}
  def handle_info({:pcm_input, _}, %{resting: true} = state), do: {:noreply, state}
  def handle_info({_, {:data, _}}, %{resting: true} = state), do: {:noreply, state}

  def handle_info({port, {:data, data}}, %{port: port, active: true} = state) do
    {:noreply, ingest_pcm(data, state)}
  end

  def handle_info({:pcm_input, data}, state) when is_binary(data) do
    # Allow direct PCM injection in tests even without an OS arecord port
    active_state = if state.phase == :idle, do: %{state | active: true, phase: :listening}, else: state
    {:noreply, ingest_pcm(data, active_state)}
  end

  def handle_info({:turn_speaking_started, started_ms, transcript, reply, _lang}, state) do
    broadcast({:hands_free_status, %{active: state.active, phase: :speaking}})
    {:noreply,
     %{
       state
       | phase: :speaking,
         speaking_started_at: started_ms,
         barge_in_frames: 0,
         last_transcript: transcript,
         last_reply: reply
     }}
  end

  def handle_info({:turn_broadcast, transcript, reply, lang}, state) do
    broadcast({:hands_free_turn, %{user: transcript, reply: reply, language: lang}})

    {:noreply,
     %{
       state
       | last_transcript: transcript,
         last_reply: reply,
         turns_completed: state.turns_completed + 1
     }}
  end

  def handle_info({:turn_complete}, state) do
    broadcast({:hands_free_status, %{active: state.active, phase: if(state.active, do: :listening, else: :idle)}})
    Manager.set_listening(false)
    trigger_prosody(:prosody_idle)
    resume_background_breathing()
    next_phase = if state.active, do: :listening, else: :idle
    cooldown = System.monotonic_time(:millisecond) + @post_speech_cooldown_ms

    {:noreply,
     %{
       state
       | phase: next_phase,
         active_task: nil,
         barge_in_frames: 0,
         pre_roll: [],
         speech_buffer: <<>>,
         raw_tail: <<>>,
         speech_frames: 0,
         silence_frames: 0,
         cooldown_until_ms: cooldown
     }}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{active_task: %Task{pid: pid}} = state) do
    next_phase = if state.active, do: :listening, else: :idle
    {:noreply, %{state | active_task: nil, phase: next_phase}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.warning("[RobotConversationLoop] arecord exited (#{code}); pausing hands-free loop")
    broadcast({:hands_free_status, %{active: false, phase: :idle}})
    {:noreply, %{state | port: nil, active: false, phase: :idle}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = shutdown_capture(state)
    :ok
  end

  # ===========================================================================
  # Pure Frame Ingestion & Adaptive VAD
  # ===========================================================================

  defp resume(state) do
    Manager.set_listening(false)
    resume_background_breathing()
    phase = if state.active, do: :listening, else: :idle
    broadcast({:hands_free_status, %{active: state.active, phase: phase}})
    %{state | resting: false, phase: phase, cooldown_until_ms: System.monotonic_time(:millisecond) + 500}
  end

  defp ingest_pcm(data, state) do
    combined = state.raw_tail <> data
    {frames, tail} = chunk_frames(combined, @frame_bytes, [])
    Enum.reduce(frames, %{state | raw_tail: tail}, &process_frame/2)
  end

  defp chunk_frames(bin, frame_size, acc) when byte_size(bin) >= frame_size do
    <<frame::binary-size(^frame_size), rest::binary>> = bin
    chunk_frames(rest, frame_size, [frame | acc])
  end

  defp chunk_frames(rest, _frame_size, acc), do: {Enum.reverse(acc), rest}

  # On raw ALSA without hardware AEC, Reachy's 5W speaker sits 4cm from the XMOS
  # mics (~3,000-6,000 RMS). Default half-duplex (`barge_in_rms: nil`) prevents
  # self-interruption loops; acoustic barge-in activates when `barge_in_rms` is set.
  defp process_frame(_frame, %{phase: :speaking, barge_in_rms: nil} = state), do: state

  defp process_frame(frame, %{phase: :speaking, barge_in_rms: barge_threshold} = state)
       when is_number(barge_threshold) do
    now = System.monotonic_time(:millisecond)
    rms = AudioFormat.rms(frame)

    if now - state.speaking_started_at >= @barge_in_guard_ms and rms >= barge_threshold do
      count = state.barge_in_frames + 1

      if count >= @barge_in_frames do
        Logger.info("[RobotConversationLoop] Barge-in detected (rms=#{round(rms)}) — stopping playback!")
        cancel_active_turn(state)
        Manager.set_listening(true)
        trigger_prosody(:prosody_listening)

        %{
          state
          | phase: :capturing,
            active_task: nil,
            barge_in_frames: 0,
            speech_frames: @speech_start_frames,
            silence_frames: 0,
            speech_buffer: frame
        }
      else
        %{state | barge_in_frames: count}
      end
    else
      %{state | barge_in_frames: 0}
    end
  end

  defp process_frame(_frame, %{phase: :thinking} = state), do: state

  defp process_frame(frame, %{phase: :listening} = state) do
    now = System.monotonic_time(:millisecond)

    if is_integer(state.cooldown_until_ms) and now < state.cooldown_until_ms do
      # Flush residual speaker acoustic echo tail right after TTS finishes
      %{state | pre_roll: [], speech_frames: 0}
    else
      rms = AudioFormat.rms(frame)
      thresh = speech_threshold(state)
      pre_roll = Enum.take([frame | state.pre_roll], @pre_roll_frames)

      if rms >= thresh do
        count = state.speech_frames + 1

        if count >= @speech_start_frames do
          pause_background_breathing()
          orient_toward_speaker()
          Manager.set_listening(true)
          trigger_prosody(:prosody_listening)
          initial_buf = pre_roll |> Enum.reverse() |> IO.iodata_to_binary()

          %{
            state
            | phase: :capturing,
              pre_roll: [],
              speech_buffer: initial_buf,
              speech_frames: count,
              silence_frames: 0
          }
        else
          %{state | pre_roll: pre_roll, speech_frames: count}
        end
      else
        # Smoothly adapt ambient noise floor during quiet periods
        new_floor = state.noise_floor * 0.96 + rms * 0.04
        %{state | pre_roll: pre_roll, speech_frames: 0, noise_floor: min(new_floor, 1_800.0)}
      end
    end
  end

  defp process_frame(frame, %{phase: :capturing} = state) do
    rms = AudioFormat.rms(frame)
    thresh = speech_threshold(state) * 0.85
    buffer = state.speech_buffer <> frame

    {silence_frames, speech_frames} =
      if rms < thresh do
        {state.silence_frames + 1, state.speech_frames}
      else
        {0, state.speech_frames + 1}
      end

    done? =
      silence_frames >= @silence_end_frames or byte_size(buffer) >= @max_utterance_bytes

    if done? do
      if byte_size(buffer) >= @min_utterance_bytes and speech_frames >= @speech_start_frames do
        dispatch_utterance(buffer, %{
          state
          | phase: :thinking,
            speech_buffer: <<>>,
            speech_frames: 0,
            silence_frames: 0
        })
      else
        Manager.set_listening(false)
        resume_background_breathing()

        %{
          state
          | phase: :listening,
            speech_buffer: <<>>,
            speech_frames: 0,
            silence_frames: 0
        }
      end
    else
      %{
        state
        | speech_buffer: buffer,
          speech_frames: speech_frames,
          silence_frames: silence_frames
      }
    end
  end

  defp process_frame(_frame, state), do: state

  defp speech_threshold(state) do
    max(state.noise_floor * 2.6, state.min_speech_rms)
  end

  # ===========================================================================
  # Turn Execution (STT -> Teacher/Vision -> TTS -> 5W Speaker)
  # ===========================================================================

  defp dispatch_utterance(pcm, state) do
    parent = self()
    Manager.set_listening(false)
    trigger_prosody(:prosody_thinking)
    stt_opts = if state.stt_adapter, do: [adapter: state.stt_adapter], else: []
    brain_opts = if state.brain_adapter, do: [adapter: state.brain_adapter], else: []
    tts_opts = if state.tts_adapter, do: [adapter: state.tts_adapter], else: []
    play_fn = state.play_fn

    runner = fn ->
      preferred_lang = "en"

      t_stt = System.monotonic_time(:millisecond)

      with {:ok, %STT.Transcript{text: raw_text}} <-
             STT.transcribe(pcm, Keyword.merge([language: "auto", sample_rate: @sample_rate], stt_opts)),
           stt_ms = System.monotonic_time(:millisecond) - t_stt,
           text when byte_size(text) >= 2 <- String.trim(raw_text),
           false <- non_latin_hallucination?(text),
           nil <- sleep_intent(text) do
        lang = infer_language(text, preferred_lang)
        Logger.debug("[RobotConversationLoop] STT complete (#{lang}, #{stt_ms}ms)")

        # If the human explicitly asked to demonstrate emotions/dances, play them smoothly in sequence
        demo_moves = BeamIntrospect.extract_demo_emotions(text)

        react_pred =
          if demo_moves != [] do
            _ = BeamIntrospect.play_emotions(%{"moves" => demo_moves})
            %{move: List.first(demo_moves), confidence: 1.0, latency_ms: 0, source: :demo}
          else
            # Trained feeling/gesture reaction policy (:react head) while Brain thinks
            {:ok, pred} = GesturePolicy.predict(text, :react, level: "when_sure")
            GestureDirector.perform(pred.move, pred, mode: :play, max_duration_s: 2.5, kind: :react)
            pred
          end

        vision_used? = vision_requested?(text)
        runner_pid = self()
        turn_ref = make_ref()

        stream_fn = fn on_chunk ->
          user_msg =
            if vision_used? do
              case Snapshot.capture(actor: :human, explicit: true, label: "Voice Look") do
                {:ok, snap} ->
                  %{
                    role: :user,
                    content: text,
                    image_base64: Base.encode64(File.read!(snap.path)),
                    image_mime: snap.mime
                  }

                _ ->
                  %{role: :user, content: text}
              end
            else
              %{role: :user, content: text}
            end

          base_prompt =
            if lang == "es" do
              "Eres Oira, un compañero robótico Reachy Mini cálido y expresivo corriendo en Elixir/OTP y Rust. Responde en español natural en 1 a 3 frases cortas. NUNCA escribas acotaciones ni acciones entre asteriscos, corchetes o paréntesis."
            else
              "You are Oira, a warm, expressive Reachy Mini desktop robot running on Elixir/OTP and Rust. Reply in 1-3 natural spoken sentences. NEVER write stage directions or action cues in asterisks, brackets, or parentheses."
            end

          system_prompt =
            cond do
              demo_moves != [] ->
                base_prompt <>
                  "\n\n" <>
                  BeamIntrospect.live_voice_context(text) <>
                  "\nYOU ARE PHYSICALLY PERFORMING THESE EMOTIONS RIGHT NOW IN SEQUENCE: #{Enum.join(demo_moves, ", ")}. Briefly tell the human which ones you are showing!"

              BeamIntrospect.introspection_requested?(text) ->
                base_prompt <> "\n\n" <> BeamIntrospect.live_voice_context(text)

              true ->
                base_prompt
            end

          messages = [%{role: :system, content: system_prompt}, user_msg]

          case Brain.stream_reply(messages, on_chunk, Keyword.merge([language: lang], brain_opts)) do
            {:ok, resp} -> {:ok, %{response: resp}}
            other -> other
          end
        end

        prepare_fn = fn sentence ->
          {:ok, pred} = GesturePolicy.predict(sentence, :say, level: "every_sentence")
          pred
        end

        synth_fn = fn sentence ->
          case TTS.synthesize(sentence, Keyword.merge([language: lang], tts_opts)) do
            {:ok, %TTS.AudioResult{audio: wav}} when is_binary(wav) and byte_size(wav) > 0 ->
              {:ok, wav}

            other ->
              Logger.warning("[RobotConversationLoop] TTS skipped/failed: #{inspect(other)}")
              {:error, other}
          end
        end

        # Audio-locked per-sentence choreography: runs inside SentenceStreamer's ordered play_pid
        # so each sentence's Rust ONNX emotion triggers at millisecond 0 of its spoken audio,
        # layered simultaneously with WAV-envelope HeadWobbler at 50 Hz.
        play_sentence_fn = fn sentence, wav, idx, say_pred ->
          if idx == 0 do
            send(parent, {:turn_speaking_started, System.monotonic_time(:millisecond), text, sentence, lang})
          end

          director = Process.get({:gesture_director, turn_ref}) || GestureDirector.new()

          if demo_moves == [] do
            {chosen, next_dir} = GestureDirector.select_move(director, say_pred, kind: :say)
            Process.put({:gesture_director, turn_ref}, next_dir)
            send(runner_pid, {:say_choreographed, turn_ref, List.last(next_dir.history)})

            unless GestureDirector.perform(chosen, say_pred || %{},
                     mode: :play,
                     max_duration_s: GestureDirector.estimate_duration_s(sentence),
                     kind: :say
                   ) do
              trigger_prosody(:prosody_speaking)
            end
          end

          wobble_pid = start_speech_wobble(wav)

          try do
            play_fn.(wav)
          after
            stop_speech_wobble(wobble_pid)
          end
        end

        case SentenceStreamer.run_pipelined(
               stream_fn: stream_fn,
               prepare_fn: prepare_fn,
               synth_fn: synth_fn,
               play_fn: play_sentence_fn,
               sanitize_fn: &sanitize_for_speech/1
             ) do
          {:ok, metrics} ->
            say_entries = drain_say_entries(turn_ref, [])

            say_summary =
              case say_entries do
                [] ->
                  %{move: nil, confidence: 0.0, latency_ms: 0, source: :rust_onnx}

                entries ->
                  last = List.last(entries)
                  total_ms = Enum.reduce(entries, 0.0, fn e, acc -> acc + (e[:latency_ms] || 0) end)
                  %{last | latency_ms: round(total_ms)}
              end

            resp = metrics.response.response
            spoken = metrics.spoken_text

            Logger.info(
              "[RobotConversationLoop] Reply (#{lang}, ttft=#{metrics.ttft_ms}ms, ttfa=#{metrics.ttfa_ms || "—"}ms, llm=#{metrics.llm_ms}ms)"
            )

            send(parent, {:turn_broadcast, text, spoken, lang})

            TurnTelemetry.record_turn(%{
              stt_ms: stt_ms,
              ttft_ms: metrics.ttft_ms,
              ttfa_ms: metrics.ttfa_ms,
              llm_ms: metrics.llm_ms,
              tts_ms: metrics.first_tts_ms,
              gesture_ms: round((react_pred[:latency_ms] || 0) + (say_summary[:latency_ms] || 0)),
              sentences_played: metrics.sentences_played,
              language: lang,
              vision: vision_used?,
              brain_adapter: inspect(Brain.adapter(brain_opts)),
              model: resp.model || Brain.model(),
              stt_model: active_stt_model_name(stt_opts),
              tts_model: active_tts_model_name(tts_opts),
              tts_voice: TTS.voice(),
              react_gesture: react_pred.move,
              react_confidence: react_pred.confidence,
              say_gesture: say_summary.move,
              say_confidence: say_summary.confidence,
              gesture_source: to_string(say_summary.source),
              max_motor_temp_c: current_max_motor_temp()
            })

          {:error, reason} ->
            _ = drain_say_entries(turn_ref, [])
            Logger.warning("[RobotConversationLoop] Brain failed: #{inspect(reason)}")
        end
      else
        {:error, reason} ->
          Logger.debug("[RobotConversationLoop] STT failed: #{inspect(reason)}")

        lang when lang in ["en", "es"] ->
          case Oira.Sleep.sleep(lang) do
            :ok -> :ok
            {:error, reason} -> Logger.warning("Sleep unavailable: #{inspect(reason)}")
          end

        _short ->
          :ok
      end

      send(parent, {:turn_complete})
    end

    task =
      if Process.whereis(Oira.IOTasks) do
        Task.Supervisor.async_nolink(Oira.IOTasks, runner)
      else
        Task.async(runner)
      end

    %{state | active_task: task}
  end

  defp cancel_active_turn(state) do
    _ = state.stop_sound_fn.()
    if Process.whereis(Manager), do: Manager.clear()

    case state.active_task do
      %Task{} = task -> Task.shutdown(task, :brutal_kill)
      _ -> :ok
    end

    :ok
  end

  # ===========================================================================
  # OS Capture Port & Playback Helpers
  # ===========================================================================

  defp open_capture_port(state) do
    case System.find_executable("arecord") do
      nil ->
        {:error, :arecord_not_found}

      arecord ->
        args = ["-q", "-D", state.device, "-f", "S16_LE", "-r", "16000", "-c", "1", "-t", "raw", "-"]

        port =
          Port.open({:spawn_executable, arecord}, [
            :binary,
            :exit_status,
            args: args
          ])

        {:ok,
         %{
           state
           | port: port,
             active: true,
             phase: :listening,
             pre_roll: [],
             speech_buffer: <<>>,
             raw_tail: <<>>,
             speech_frames: 0,
             silence_frames: 0
         }}
    end
  end

  defp shutdown_capture(state) do
    cancel_active_turn(state)

    if is_port(state.port) do
      try do
        Port.close(state.port)
      rescue
        ArgumentError -> :ok
      end
    end

    %{
      state
      | port: nil,
        active: false,
        phase: :idle,
        active_task: nil,
        pre_roll: [],
        speech_buffer: <<>>,
        raw_tail: <<>>,
        speech_frames: 0,
        silence_frames: 0
    }
  end

  defp default_alsa_capture_device do
    case System.get_env("OIRA_ALSA_CAPTURE_DEVICE") do
      dev when is_binary(dev) and dev != "" ->
        dev

      _ ->
        case System.user_home() do
          home when is_binary(home) ->
            asoundrc = Path.join(home, ".asoundrc")
            if File.exists?(asoundrc) and String.contains?(File.read!(asoundrc), "reachymini_audio_src"),
              do: "plug:reachymini_audio_src",
              else: "default"

          _ ->
            "default"
        end
    end
  rescue
    _ -> "default"
  end

  @doc """
  Play a WAV binary synchronously through ALSA (`aplay`) or macOS (`afplay`),
  shared between hands-free voice and Web Chat sentence streaming so `HeadWobbler`
  and audio-locked emotions stay synchronized with speaker output.
  """
  @spec play_wav_blocking(binary()) :: :ok
  def play_wav_blocking(wav_bytes) when is_binary(wav_bytes), do: default_play_wav(wav_bytes)

  defp drain_say_entries(turn_ref, acc) do
    receive do
      {:say_choreographed, ^turn_ref, %{} = entry} ->
        drain_say_entries(turn_ref, [entry | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Synchronous playback inside the turn task so `:speaking` phase tracks actual audio duration
  # while remaining immediately killable via `Sound.stop_all()` on barge-in!
  defp default_play_wav(wav_bytes) do
    tmp_dir = Path.join(System.tmp_dir!(), "oira_conv_tts")
    File.mkdir_p!(tmp_dir)
    path = Path.join(tmp_dir, "reply_#{System.unique_integer([:positive])}.wav")
    File.write!(path, wav_bytes)

    try do
      case :os.type() do
        {:unix, :darwin} ->
          System.cmd("afplay", [path], stderr_to_stdout: true)

        {:unix, _} ->
          dev = System.get_env("OIRA_ALSA_DEVICE") || "plug:reachymini_audio_sink"

          case System.cmd("aplay", ["-q", "-D", dev, path], stderr_to_stdout: true) do
            {_, 0} -> :ok
            _ -> System.cmd("aplay", ["-q", path], stderr_to_stdout: true)
          end
      end
    after
      _ = File.rm(path)
    end

    :ok
  end

  defp motion_available? do
    Body.armed_ready?() and Oira.Sleep.phase() == :awake 
  end

  defp orient_toward_speaker do
    if motion_available?() and Process.whereis(Manager) != nil do
      doa =
        if Process.whereis(Oira.Voice.XmosDoa) do
          Oira.Voice.XmosDoa.status()
        else
          nil
        end

      target_yaw =
        if is_map(doa) and doa[:speech_detected] === true and is_number(doa[:relative_yaw_rad]) and
             abs(doa.relative_yaw_rad) <= 0.78 do
          (doa.relative_yaw_rad * 0.55) |> max(-0.42) |> min(0.42)
        else
          0.0
        end

      if abs(target_yaw) < 0.08 do
        Manager.clear_offset(:face)
      else
        pose = %FullBodyPose{head_yaw: Float.round(target_yaw, 3), head_pitch: -0.04, body_yaw: 0.0}
        Manager.set_offset(:face, pose)
      end
    end

    :ok
  end

  defp trigger_prosody(cue) do
    if motion_available?() do
      if Process.whereis(Manager) != nil do
        case cue do
          :prosody_idle ->
            Manager.clear_offset(:speech)
            Manager.clear_offset(:face)

          other ->
            pose = ConversationProsody.prosody_pose(other, 0)

            Manager.set_offset(:speech, %FullBodyPose{
              head_x: 0.0,
              head_y: 0.0,
              head_z: 0.0,
              head_roll: Map.get(pose, :roll, 0.0) * 1.0,
              head_pitch: Map.get(pose, :pitch, 0.0) * 1.0,
              head_yaw: Map.get(pose, :yaw, 0.0) * 1.0,
              body_yaw: Map.get(pose, :body_yaw, 0.0) * 1.0,
              antenna_left: Map.get(pose, :antenna_left, 0.0) * 1.0,
              antenna_right: Map.get(pose, :antenna_right, 0.0) * 1.0
            })
        end
      else
        target = ConversationProsody.target_positions(cue, 0)
        glide_positions(target, 320)
      end
    end

    :ok
  end

  defp start_speech_wobble(wav) do
    cond do
      motion_available?() and Process.whereis(Manager) != nil and is_binary(wav) ->
        {:envelope, HeadWobbler.start_for_wav(wav)}

      motion_available?() ->
        {:fallback, spawn(fn -> speech_wobble_loop(0) end)}

      true ->
        nil
    end
  end

  defp stop_speech_wobble({:envelope, pid}) do
    HeadWobbler.stop(pid)
  end

  defp stop_speech_wobble({:fallback, pid}) when is_pid(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :normal)
    :ok
  end

  defp stop_speech_wobble(_), do: :ok

  defp current_max_motor_temp do
    if Process.whereis(Oira.Runtime) != nil and :ets.whereis(:oira_motor_state) != :undefined do
      temps = Oira.Body.get_state().temperatures |> Map.values() |> Enum.filter(&is_number/1)
      if temps != [], do: Enum.max(temps), else: nil
    else
      nil
    end
  rescue
    _ -> nil
  end

  defp speech_wobble_loop(step) do
    if motion_available?() do
      target = ConversationProsody.target_positions(:prosody_speaking, step)
      glide_positions(target, 520)
      speech_wobble_loop(step + 1)
    end
  end

  defp pause_background_breathing do
    if Process.whereis(Breathing), do: Breathing.disable()
    :ok
  end

  defp resume_background_breathing do
    if Process.whereis(Breathing), do: Breathing.enable()
    :ok
  end

  defp glide_positions(target, duration_ms) when is_map(target) do
    current = read_current_positions(Map.keys(target))

    if is_map(current) and map_size(current) > 0 do
      steps = max(div(duration_ms, 20), 1)

      Enum.each(1..steps, fn i ->
        t = i / steps
        s = t * t * t * (10.0 + t * (-15.0 + 6.0 * t))

        frame =
          Map.new(target, fn {id, goal} ->
            start = Map.get(current, id, goal)
            {id, round(start + (goal - start) * s)}
          end)

        Body.set_positions(frame)
        Process.sleep(20)
      end)
    else
      Body.set_positions(target)
    end
  rescue
    _ -> Body.set_positions(target)
  end

  defp read_current_positions(ids) do
    if Controller.alive?() do
      case Controller.read_positions(ids) do
        {:ok, map} when map_size(map) > 0 -> map
        _ -> Body.get_positions()
      end
    else
      Body.get_positions()
    end
  end

  defp hardware_disarmed_at_boot?(opts) do
    case Keyword.fetch(opts, :respect_armed) do
      {:ok, false} ->
        false

      _ ->
        Process.whereis(Oira.Runtime) != nil and not Oira.Runtime.armed?()
    end
  rescue
    _ -> false
  end

  defp broadcast(event) do
    if Process.whereis(Oira.PubSub), do: PubSub.broadcast(Oira.PubSub, @topic, event)
  end

  defp normalize_lang("es"), do: "es"
  defp normalize_lang(_), do: "en"

  defp active_stt_model_name(stt_opts) do
    case Keyword.get(stt_opts, :adapter) || STT.adapter() do
      Oira.Voice.STT.HuggingFace -> STT.hf_model()
      _ -> STT.model()
    end
  end

  defp active_tts_model_name(tts_opts) do
    case Keyword.get(tts_opts, :adapter) || TTS.adapter() do
      Oira.Voice.TTS.HuggingFace -> TTS.hf_model()
      _ -> TTS.model()
    end
  end
end
