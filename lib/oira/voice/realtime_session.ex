defmodule Oira.Voice.RealtimeSession do
  @moduledoc """
  Ultra-efficient, zero-Python **OpenAI-Realtime / Hugging Face Speech-to-Speech**
  streaming WebSocket engine for Reachy Mini Wireless.

  Runs inside a single lightweight OTP GenServer using `Mint.WebSocket`:
  - Streams `40 ms` raw PCM16 chunks directly from ALSA `arecord` (no WAV/ffmpeg overhead)
    over `ws://` or `wss://` (`input_audio_buffer.append`).
  - Streams incoming `response.output_audio.delta` PCM directly into a **single persistent
    `aplay` Port** (zero per-sentence spawn overhead, `<20 ms` barge-in flush).
  - Drives real-time **50 Hz `Oira.Motion.Manager`** speech wobble from live PCM RMS,
    fires native **Rust ONNX `Oira.Voice.GesturePolicy`** (~40 ms on DirtyCPU) on user &
    assistant sentences, and handles `look_at_camera` + Pollen **MCP Tool Spaces**
    asynchronously inside `Oira.IOTasks` without ever stalling audio or motion.
  - Echo-safe on Reachy Mini hardware (gates mic upload during speaker playback + 380 ms
    acoustic tail cooldown so the 5W speaker 4 cm from the XMOS mics never self-triggers).
  """

  use GenServer
  require Logger

  alias Oira.Body
  alias Oira.MCP.ToolSpaces
  alias Oira.Motion.{FullBodyPose, Manager}
  alias Oira.Tools.BeamIntrospect
  alias Oira.Vision.Snapshot

  alias Oira.Voice.{
    AudioFormat,
    GestureDirector,
    GesturePolicy,
    RealtimeConfig,
    RealtimeProtocol,
    RobotConversationLoop,
    SentenceStreamer,
    TurnTelemetry,
    XmosDoa
  }

  alias Phoenix.PubSub

  @topic "voice:realtime"
  @chunk_ms 40
  @echo_tail_ms 380
  @ping_interval_ms 20_000
  @pong_timeout_ms 10_000
  @max_backoff_ms 8_000
  @default_mic_gain 6.0

  defstruct [
    :conn,
    :ws,
    :upgrade_ref,
    :config,
    :rec_port,
    :play_port,
    :play_timer_ref,
    :ping_timer_ref,
    :pong_timer_ref,
    :reconnect_timer_ref,
    :wobble_phase,
    status: :disconnected,
    phase: :idle,
    language: "en",
    last_error: nil,
    mcp_tool_map: %{},
    rec_tail: <<>>,
    speaking?: false,
    mic_streaming_logged?: false,
    playback_ends_at_ms: nil,
    echo_guard_until_ms: nil,
    t_speech_stopped_ms: nil,
    t_first_audio_ms: nil,
    last_ttfa_ms: nil,
    current_user_text: nil,
    assistant_buf: "",
    transcript_splitter: %SentenceStreamer{},
    gesture_director: %GestureDirector{},
    turn_id: 0,
    say_sentence_idx: 0,
    explicit_demo_until_ms: nil,
    last_react_pred: nil,
    last_say_pred: nil,
    turns_completed: 0,
    wobble_ema: 0.0,
    reconnect_attempt: 0,
    auto_reconnect?: false,
    upgrade_status: nil,
    upgrade_headers: []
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

  @doc "Return live status snapshot safe for LiveView & HUD."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil ->
        %{status: :disconnected, phase: :idle, connected?: false, last_ttfa_ms: nil, last_error: nil}

      pid ->
        GenServer.call(pid, :status)
    end
  end

  @doc "Connect to the configured Realtime WebSocket endpoint and begin full-duplex voice."
  @spec connect(keyword(), GenServer.server()) :: :ok | {:error, term()}
  def connect(opts \\ [], server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> {:error, :realtime_not_running}
      pid -> GenServer.call(pid, {:connect, opts}, 20_000)
    end
  end

  @doc "Disconnect cleanly, closing WebSocket, mic capture, and speaker playback."
  @spec disconnect(GenServer.server()) :: :ok
  def disconnect(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.call(pid, :disconnect)
    end
  end

  @doc "Send a text prompt into the active Realtime WebSocket session."
  @spec send_text(String.t(), GenServer.server()) :: :ok | {:error, term()}
  def send_text(text, server \\ __MODULE__) when is_binary(text) do
    case GenServer.whereis(server) do
      nil -> {:error, :realtime_not_running}
      pid -> GenServer.call(pid, {:send_text, text})
    end
  end

  @doc "Temporarily mute outbound mic streaming (e.g. while speaking a private in-room pairing PIN)."
  @spec mute_mic_for(pos_integer(), GenServer.server()) :: :ok
  def mute_mic_for(duration_ms, server \\ __MODULE__) when is_integer(duration_ms) and duration_ms > 0 do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:mute_mic_for, duration_ms})
    end
  end

  @doc "Send a camera image + prompt into the active Realtime WebSocket session."
  @spec send_image_turn(String.t(), String.t(), String.t(), GenServer.server()) :: :ok | {:error, term()}
  def send_image_turn(prompt, image_base64, mime \\ "image/jpeg", server \\ __MODULE__)
      when is_binary(prompt) and is_binary(image_base64) do
    case GenServer.whereis(server) do
      nil -> {:error, :realtime_not_running}
      pid -> GenServer.call(pid, {:send_image_turn, prompt, image_base64, mime})
    end
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(_opts) do
    if Process.whereis(Oira.PubSub) do
      PubSub.subscribe(Oira.PubSub, "body:state")
    end

    {:ok, %__MODULE__{wobble_phase: 0.0}, :hibernate}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, public_status(state), state}
  end

  def handle_call({:connect, opts}, _from, state) do
    state = teardown_session(state, auto_reconnect?: false)
    lang = Keyword.get(opts, :language, state.language || "en")

    case RealtimeConfig.resolve_connection(opts) do
      {:ok, conn_cfg} ->
        # Pause the REST conversation loop so ALSA mic is never contended
        _ = safe_stop_rest_loop()

        case establish_ws(conn_cfg) do
          {:ok, mint_conn, ref, resolved_cfg} ->
            new_state = %{
              state
              | conn: mint_conn,
                ws: nil,
                upgrade_ref: ref,
                upgrade_status: nil,
                upgrade_headers: [],
                config: resolved_cfg,
                language: lang,
                status: :connecting,
                phase: :connecting,
                last_error: nil,
                auto_reconnect?: true,
                reconnect_attempt: 0
            }

            broadcast_status(new_state)
            {:reply, :ok, new_state}

          {:error, reason} ->
            err = format_error(reason)
            new_state = %{state | status: :error, phase: :idle, last_error: err, auto_reconnect?: false}
            broadcast_status(new_state)
            {:reply, {:error, reason}, new_state}
        end

      {:error, reason} ->
        err = format_error(reason)
        new_state = %{state | status: :error, phase: :idle, last_error: err, auto_reconnect?: false}
        broadcast_status(new_state)
        {:reply, {:error, reason}, new_state}
    end
  end

  def handle_call(:disconnect, _from, state) do
    new_state = teardown_session(state, auto_reconnect?: false)
    broadcast_status(new_state)
    {:reply, :ok, new_state, :hibernate}
  end

  def handle_call({:send_text, text}, _from, %{status: :connected, ws: ws} = state) when not is_nil(ws) do
    frames = RealtimeProtocol.encode_text_turn(text)
    state = send_text_frames(state, frames)
    state = %{state | current_user_text: text, t_speech_stopped_ms: now_ms(), t_first_audio_ms: nil}
    fire_react_gesture(text, self())
    {:reply, :ok, state}
  end

  def handle_call({:send_text, _text}, _from, state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call({:send_image_turn, prompt, b64, mime}, _from, %{status: :connected, ws: ws} = state)
      when not is_nil(ws) do
    frames = RealtimeProtocol.encode_image_turn(prompt, b64, mime)
    state = send_text_frames(state, frames)
    state = %{state | current_user_text: prompt, t_speech_stopped_ms: now_ms(), t_first_audio_ms: nil}
    {:reply, :ok, state}
  end

  def handle_call({:send_image_turn, _, _, _}, _from, state) do
    {:reply, {:error, :not_connected}, state}
  end

  # ===========================================================================
  # Inbound Mic Audio (ALSA arecord Port -> WS input_audio_buffer.append)
  # ===========================================================================

  @impl true
  def handle_cast({:mute_mic_for, duration_ms}, state) do
    target = now_ms() + duration_ms

    guard_until =
      if is_integer(state.echo_guard_until_ms),
        do: max(state.echo_guard_until_ms, target),
        else: target

    {:noreply, %{state | echo_guard_until_ms: guard_until, rec_tail: <<>>}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{rec_port: port, status: :connected, ws: ws} = state)
      when not is_nil(ws) and is_binary(data) do
    now = now_ms()

    if echo_guarded?(state.speaking?, state.echo_guard_until_ms, now) do
      # Drop speaker echo frames to guarantee zero self-interruption loops on CM4
      {:noreply, %{state | rec_tail: <<>>}}
    else
      chunk_bytes = chunk_byte_size(state.config.sample_rate)
      {chunks, tail} = split_chunks(state.rec_tail <> data, chunk_bytes, [])
      gain = mic_gain()

      state =
        if chunks != [] and not state.mic_streaming_logged? do
          Logger.info(
            "[RealtimeSession] Streaming live mic PCM (#{state.config.sample_rate}Hz, gain=#{gain}x, chunk=#{chunk_bytes}B)"
          )

          %{state | mic_streaming_logged?: true}
        else
          state
        end

      state =
        Enum.reduce(chunks, %{state | rec_tail: tail}, fn pcm, acc ->
          boosted = apply_pcm_gain(pcm, gain)
          send_text_frame(acc, RealtimeProtocol.encode_audio_append(boosted))
        end)

      {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, code}}, %{rec_port: port} = state) do
    Logger.warning("[RealtimeSession] arecord exited (#{code})")
    {:noreply, %{state | rec_port: nil}}
  end

  def handle_info({port, {:exit_status, _code}}, %{play_port: port} = state) do
    {:noreply, %{state | play_port: nil}}
  end

  # ===========================================================================
  # Playback Tail & Async Tool / Gesture Callbacks
  # ===========================================================================

  def handle_info(:playback_finished, state) do
    clear_motion_offsets()

    new_state = %{
      state
      | speaking?: false,
        play_timer_ref: nil,
        playback_ends_at_ms: nil,
        echo_guard_until_ms: nil,
        phase: if(state.status == :connected, do: :listening, else: :idle)
    }

    broadcast_status(new_state)
    {:noreply, new_state}
  end

  def handle_info({:gesture_pred, :react, pred}, state) do
    {:noreply, %{state | last_react_pred: pred}}
  end

  def handle_info({:say_gesture_ready, turn_id, idx, sentence, pred}, %{turn_id: turn_id} = state) do
    if in_explicit_demo?(state.explicit_demo_until_ms, now_ms()) do
      {:noreply, state}
    else
      {chosen, next_dir} = GestureDirector.select_move(state.gesture_director, pred, kind: :say)

      GestureDirector.perform(chosen, pred,
        mode: if(idx == 0, do: :play, else: :queue),
        max_duration_s: GestureDirector.estimate_duration_s(sentence),
        kind: :say
      )

      final_pred = Map.put(pred, :move, chosen)
      {:noreply, %{state | gesture_director: next_dir, last_say_pred: final_pred}}
    end
  end

  def handle_info({:say_gesture_ready, _stale_turn, _idx, _sentence, _pred}, state) do
    {:noreply, state}
  end

  def handle_info({:tool_result, call_id, output_json, opts}, %{status: :connected, ws: ws} = state)
      when not is_nil(ws) do
    frames = RealtimeProtocol.encode_tool_output(call_id, output_json, opts)
    {:noreply, send_text_frames(state, frames)}
  end

  def handle_info({:tool_result, _call_id, _output_json, _opts}, state) do
    {:noreply, state}
  end

  # ===========================================================================
  # Robot Sleep / Disarm Safety Coupling
  # ===========================================================================

  def handle_info({:sleep_phase, phase, _lang}, state)
      when phase in [:falling_asleep, :sleeping, :waking] do
    if state.status in [:connected, :connecting] do
      Logger.info("[RealtimeSession] Pausing Realtime WebSocket for robot sleep (#{phase})")
      new_state = teardown_session(state, auto_reconnect?: false)
      broadcast_status(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:body, :disarmed}, state) do
    if state.status in [:connected, :connecting] do
      new_state = teardown_session(state, auto_reconnect?: false)
      broadcast_status(new_state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:sleep_phase, _, _}, state), do: {:noreply, state}
  def handle_info({:body, _}, state), do: {:noreply, state}
  def handle_info({:body, _, _}, state), do: {:noreply, state}
  def handle_info({:drive_fault, _}, state), do: {:noreply, teardown_session(state, auto_reconnect?: false)}

  # ===========================================================================
  # Auto-Reconnect Timer
  # ===========================================================================

  def handle_info(:send_ping, %{status: :connected, ws: ws} = state) when not is_nil(ws) do
    state = send_raw_frame(state, {:ping, "oira"})
    if state.pong_timer_ref, do: Process.cancel_timer(state.pong_timer_ref)
    pong_ref = Process.send_after(self(), :pong_timeout, @pong_timeout_ms)
    ping_ref = Process.send_after(self(), :send_ping, @ping_interval_ms)
    {:noreply, %{state | ping_timer_ref: ping_ref, pong_timer_ref: pong_ref}}
  end

  def handle_info(:send_ping, state), do: {:noreply, %{state | ping_timer_ref: nil}}

  def handle_info(:pong_timeout, %{status: :connected} = state) do
    Logger.warning("[RealtimeSession] Keepalive pong timeout — reconnecting WebSocket")
    state = teardown_session(state, auto_reconnect?: state.auto_reconnect?)
    state = %{state | last_error: "Connection timed out (keepalive)"}
    state = if state.auto_reconnect?, do: schedule_reconnect(state), else: state
    broadcast_status(state)
    {:noreply, state}
  end

  def handle_info(:pong_timeout, state), do: {:noreply, %{state | pong_timer_ref: nil}}

  def handle_info(:reconnect, %{auto_reconnect?: true, config: cfg} = state) when is_map(cfg) do
    case establish_ws(cfg) do
      {:ok, mint_conn, ref, resolved_cfg} ->
        new_state = %{
          state
          | conn: mint_conn,
            ws: nil,
            upgrade_ref: ref,
            upgrade_status: nil,
            upgrade_headers: [],
            config: resolved_cfg,
            status: :connecting,
            phase: :connecting,
            reconnect_timer_ref: nil
        }

        broadcast_status(new_state)
        {:noreply, new_state}

      {:error, reason} ->
        {:noreply, schedule_reconnect(%{state | last_error: format_error(reason), reconnect_timer_ref: nil})}
    end
  end

  def handle_info(:reconnect, state), do: {:noreply, %{state | reconnect_timer_ref: nil}}

  # ===========================================================================
  # Mint HTTP / WebSocket Socket Messages
  # ===========================================================================

  def handle_info(message, %{conn: conn} = state) when not is_nil(conn) do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, new_conn, responses} ->
        state = %{state | conn: new_conn}
        state = Enum.reduce(responses, state, &handle_mint_response/2)
        {:noreply, state}

      {:error, new_conn, reason, _responses} ->
        Logger.warning("[RealtimeSession] WebSocket stream error: #{inspect(reason)}")
        state = teardown_session(%{state | conn: new_conn}, auto_reconnect?: state.auto_reconnect?)
        state = %{state | last_error: format_error(reason)}
        state = if state.auto_reconnect?, do: schedule_reconnect(state), else: state
        broadcast_status(state)
        {:noreply, state}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = teardown_session(state, auto_reconnect?: false)
    :ok
  end

  # ===========================================================================
  # Mint Upgrade & Frame Handling
  # ===========================================================================

  defp handle_mint_response({:status, ref, status}, %{upgrade_ref: ref} = state) do
    %{state | upgrade_status: status}
  end

  defp handle_mint_response({:headers, ref, headers}, %{upgrade_ref: ref} = state) do
    %{state | upgrade_headers: state.upgrade_headers ++ headers}
  end

  defp handle_mint_response({:done, ref}, %{upgrade_ref: ref, conn: conn} = state) do
    case Mint.WebSocket.new(conn, ref, state.upgrade_status, state.upgrade_headers) do
      {:ok, new_conn, ws} ->
        Logger.info("[RealtimeSession] Connected to #{state.config.mode} (#{state.config.model_label})")
        :telemetry.execute([:oira, :voice, :realtime, :connected], %{count: 1}, %{mode: state.config.mode})
        ping_ref = Process.send_after(self(), :send_ping, @ping_interval_ms)

        state = %{
          state
          | conn: new_conn,
            ws: ws,
            status: :connected,
            phase: :listening,
            reconnect_attempt: 0,
            ping_timer_ref: ping_ref
        }

        state = send_session_update(state)
        state = start_mic_capture(state)
        broadcast_status(state)
        state

      {:error, new_conn, reason} ->
        Logger.warning("[RealtimeSession] WebSocket upgrade rejected (HTTP #{inspect(state.upgrade_status)}): #{inspect(reason)}")
        err = "WebSocket upgrade rejected (HTTP #{inspect(state.upgrade_status)})"
        state = teardown_session(%{state | conn: new_conn}, auto_reconnect?: false)
        state = %{state | status: :error, last_error: err}
        broadcast_status(state)
        state
    end
  end

  defp handle_mint_response({:data, ref, data}, %{upgrade_ref: ref, ws: ws} = state) when not is_nil(ws) do
    case Mint.WebSocket.decode(ws, data) do
      {:ok, new_ws, frames} ->
        Enum.reduce(frames, %{state | ws: new_ws}, &handle_ws_frame/2)

      {:error, new_ws, reason} ->
        Logger.warning("[RealtimeSession] Frame decode error: #{inspect(reason)}")
        %{state | ws: new_ws}
    end
  end

  defp handle_mint_response(_other, state), do: state

  defp handle_ws_frame({:text, payload}, state) do
    payload
    |> RealtimeProtocol.decode_event()
    |> handle_realtime_event(state)
  end

  defp handle_ws_frame({:ping, data}, state), do: send_raw_frame(state, {:pong, data})

  defp handle_ws_frame({:pong, _data}, state) do
    if state.pong_timer_ref, do: Process.cancel_timer(state.pong_timer_ref)
    %{state | pong_timer_ref: nil}
  end

  defp handle_ws_frame({:close, code, reason}, state) do
    Logger.info("[RealtimeSession] Server closed WebSocket (#{inspect(code)}: #{inspect(reason)})")
    state = teardown_session(state, auto_reconnect?: state.auto_reconnect?)
    state = if state.auto_reconnect?, do: schedule_reconnect(state), else: state
    broadcast_status(state)
    state
  end

  defp handle_ws_frame(_frame, state), do: state

  # ===========================================================================
  # Realtime Event Processing (Audio + Motion + Gestures + MCP Tools)
  # ===========================================================================

  defp handle_realtime_event(:session_created, state), do: state

  defp handle_realtime_event(:session_updated, state) do
    Logger.info(
      "[RealtimeSession] Session configured (voice=#{state.config.voice}, rate=#{state.config.sample_rate}Hz, vad=server_vad)"
    )

    state
  end

  defp handle_realtime_event(:speech_started, state) do
    Logger.info("[RealtimeSession] Speech detected (server VAD)")
    # Instant barge-in: flush speaker playback immediately & freeze antennas quietly near mics
    state = stop_speaker_playback(state)
    Manager.set_listening(true)
    orient_toward_speaker()

    new_state = %{
      state
      | phase: :capturing,
        speaking?: false,
        assistant_buf: "",
        transcript_splitter: SentenceStreamer.new(),
        gesture_director: GestureDirector.new(),
        turn_id: state.turn_id + 1,
        say_sentence_idx: 0,
        explicit_demo_until_ms: nil
    }

    broadcast_status(new_state)
    new_state
  end

  defp handle_realtime_event(:speech_stopped, state) do
    Logger.info("[RealtimeSession] Speech ended — waiting for Realtime S2S audio")
    Manager.set_listening(false)

    new_state = %{
      state
      | phase: :thinking,
        t_speech_stopped_ms: now_ms(),
        t_first_audio_ms: nil,
        last_react_pred: nil,
        last_say_pred: nil
    }

    broadcast_status(new_state)
    new_state
  end

  defp handle_realtime_event({:user_transcript, text}, state) do
    fire_react_gesture(text, self())
    %{state | current_user_text: text}
  end

  defp handle_realtime_event(:response_created, state) do
    %{
      state
      | assistant_buf: "",
        transcript_splitter: SentenceStreamer.new(),
        gesture_director: GestureDirector.new(),
        turn_id: state.turn_id + 1,
        say_sentence_idx: 0,
        t_first_audio_ms: nil,
        wobble_phase: 0.0
    }
  end

  defp handle_realtime_event({:audio_delta, pcm}, state) do
    now = now_ms()
    first_chunk? = is_nil(state.t_first_audio_ms)

    {t_first, ttfa} =
      if first_chunk? do
        ttfa_val =
          if is_integer(state.t_speech_stopped_ms),
            do: max(now - state.t_speech_stopped_ms, 0),
            else: nil

        {now, ttfa_val}
      else
        {state.t_first_audio_ms, state.last_ttfa_ms}
      end

    state = ensure_speaker_port(state)
    if is_port(state.play_port), do: Port.command(state.play_port, pcm)

    chunk_dur_ms = max(div(byte_size(pcm) * 1_000, state.config.sample_rate * 2), 10)
    ends_at = next_playback_end_ms(state.playback_ends_at_ms, now, chunk_dur_ms)

    # Live 50 Hz audio-envelope speech wobble from PCM chunk RMS (<0.05 ms CPU)
    {new_ema, new_phase} = drive_live_wobble(pcm, state.wobble_ema, state.wobble_phase, chunk_dur_ms / 1000.0)

    new_state = %{
      state
      | speaking?: true,
        phase: :speaking,
        t_first_audio_ms: t_first,
        last_ttfa_ms: ttfa || state.last_ttfa_ms,
        playback_ends_at_ms: ends_at,
        echo_guard_until_ms: ends_at + @echo_tail_ms,
        wobble_ema: new_ema,
        wobble_phase: new_phase
    }

    if first_chunk? do
      Logger.info("[RealtimeSession] First audio chunk (ttfa=#{inspect(ttfa || state.last_ttfa_ms)}ms)")
      broadcast_status(new_state)
    end
    new_state
  end

  defp handle_realtime_event(:audio_done, state) do
    if state.play_timer_ref, do: Process.cancel_timer(state.play_timer_ref)
    remaining = remaining_playback_ms(state.playback_ends_at_ms, now_ms(), @echo_tail_ms)
    ref = Process.send_after(self(), :playback_finished, remaining)
    %{state | play_timer_ref: ref}
  end

  defp handle_realtime_event({:assistant_transcript_delta, delta}, state) do
    buf = state.assistant_buf <> delta
    {ready_sentences, next_splitter} = SentenceStreamer.feed(state.transcript_splitter, delta)

    next_idx =
      dispatch_say_gestures(
        ready_sentences,
        state.turn_id,
        state.say_sentence_idx,
        in_explicit_demo?(state.explicit_demo_until_ms, now_ms())
      )

    %{
      state
      | assistant_buf: buf,
        transcript_splitter: next_splitter,
        say_sentence_idx: next_idx
    }
  end

  defp handle_realtime_event({:assistant_transcript_done, full_text}, state) do
    text = if full_text != "", do: full_text, else: String.trim(state.assistant_buf)
    {tail_sentences, next_splitter} = SentenceStreamer.flush(state.transcript_splitter)

    final_sentences =
      cond do
        tail_sentences != [] -> tail_sentences
        state.say_sentence_idx == 0 and text != "" -> [text]
        true -> []
      end

    next_idx =
      dispatch_say_gestures(
        final_sentences,
        state.turn_id,
        state.say_sentence_idx,
        in_explicit_demo?(state.explicit_demo_until_ms, now_ms())
      )

    if text != "" do
      user_text = state.current_user_text || "(voice)"
      broadcast_turn(user_text, text, state.language)
    end

    %{
      state
      | assistant_buf: text,
        transcript_splitter: next_splitter,
        say_sentence_idx: next_idx
    }
  end

  defp handle_realtime_event({:function_call, call_id, name, args_json}, state) do
    parent = self()
    tool_map = state.mcp_tool_map

    spawn_io(fn ->
      {output_json, opts} = execute_realtime_tool(name, args_json, tool_map)
      send(parent, {:tool_result, call_id, output_json, opts})
    end)

    if name == "play_emotion" do
      %{state | explicit_demo_until_ms: now_ms() + 10_000}
    else
      state
    end
  end

  defp handle_realtime_event({:response_done, meta}, state) do
    if is_integer(state.last_ttfa_ms) do
      record_realtime_telemetry(state, meta)
    end

    %{state | turns_completed: state.turns_completed + 1, current_user_text: nil}
  end

  defp handle_realtime_event({:error, code, msg}, state) do
    if code not in ["conversation_already_has_active_response", "input_audio_buffer_commit_empty"] do
      Logger.warning("[RealtimeSession] Server error (#{code}): #{msg}")
      new_state = %{state | last_error: "#{code}: #{msg}"}
      broadcast_status(new_state)
      new_state
    else
      state
    end
  end

  defp handle_realtime_event(_other, state), do: state

  # ===========================================================================
  # Connection & Session Allocator Helpers
  # ===========================================================================

  defp establish_ws(conn_cfg) do
    with {:ok, ws_url, resolved_cfg} <- maybe_allocate_session(conn_cfg),
         {:ok, target} <- RealtimeProtocol.parse_ws_target(ws_url) do
      headers = build_upgrade_headers(resolved_cfg)

      # TCP_NODELAY disables Nagle's algorithm for low-latency 40ms PCM audio streaming;
      # keepalive + send_timeout catch dead Wi-Fi sockets cleanly (Network Programming in Elixir & Erlang).
      tcp_opts = [
        nodelay: true,
        keepalive: true,
        send_timeout: 5_000,
        send_timeout_close: true,
        timeout: 8_000
      ]

      transport_opts =
        if target.http_scheme == :https do
          tcp_opts ++ [verify: :verify_peer, cacerts: :public_key.cacerts_get()]
        else
          tcp_opts
        end

      with {:ok, conn} <-
             Mint.HTTP.connect(target.http_scheme, target.host, target.port,
               protocols: [:http1],
               mode: :active,
               transport_opts: transport_opts
             ),
           {:ok, conn, ref} <- Mint.WebSocket.upgrade(target.ws_scheme, conn, target.path, headers) do
        {:ok, conn, ref, resolved_cfg}
      end
    end
  end

  # Supports optional HTTP(S) session allocator URLs returning `{"connect_url": "wss://..."}`
  defp maybe_allocate_session(%{url: "http" <> _ = url} = cfg) do
    headers =
      [{"accept", "application/json"}]
      |> then(fn h ->
        if is_binary(cfg.token) and cfg.token != "",
          do: [{"authorization", "Bearer #{cfg.token}"} | h],
          else: h
      end)

    case Req.post(url: url, headers: headers, json: %{}, receive_timeout: 10_000, retry: false) do
      {:ok, %Req.Response{status: s, body: %{"connect_url" => connect_url}}}
      when s in 200..299 and is_binary(connect_url) and connect_url != "" ->
        {:ok, connect_url, cfg}

      {:ok, %Req.Response{status: s, body: body}} ->
        {:error, {:allocator_http_error, s, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_allocate_session(%{url: ws_url} = cfg), do: {:ok, ws_url, cfg}

  defp build_upgrade_headers(%{token: token}) when is_binary(token) and token != "" do
    [{"authorization", "Bearer #{token}"}]
  end

  defp build_upgrade_headers(_), do: []

  defp send_session_update(state) do
    {mcp_tools, mcp_tool_map} = safe_mcp_tools()

    payload =
      RealtimeProtocol.encode_session_update(
        mode: state.config.mode,
        language: state.language,
        voice: state.config.voice,
        sample_rate: state.config.sample_rate,
        native_rate: state.config.native_rate,
        transcription_model: state.config.transcription_model,
        mcp_tools: mcp_tools
      )

    send_text_frame(%{state | mcp_tool_map: mcp_tool_map}, payload)
  end

  defp send_text_frames(state, frames) do
    Enum.reduce(frames, state, &send_text_frame(&2, &1))
  end

  defp send_text_frame(state, text) when is_binary(text) do
    send_raw_frame(state, {:text, text})
  end

  defp send_raw_frame(%{conn: conn, ws: ws, upgrade_ref: ref} = state, frame)
       when not is_nil(conn) and not is_nil(ws) do
    with {:ok, new_ws, data} <- Mint.WebSocket.encode(ws, frame),
         {:ok, new_conn} <- Mint.WebSocket.stream_request_body(conn, ref, data) do
      %{state | conn: new_conn, ws: new_ws}
    else
      {:error, _conn_or_ws, reason} ->
        Logger.warning("[RealtimeSession] Send frame failed: #{inspect(reason)}")
        state
    end
  end

  defp send_raw_frame(state, _frame), do: state

  # ===========================================================================
  # Streaming ALSA Mic & Speaker Ports
  # ===========================================================================

  defp start_mic_capture(state) do
    case System.find_executable("arecord") do
      nil ->
        Logger.warning("[RealtimeSession] arecord not found; text/vision Realtime mode active")
        state

      arecord ->
        device = Application.get_env(:oira, :voice_mic_device) || System.get_env("OIRA_MIC_DEVICE") || "plug:reachymini_audio_src"
        rate = Integer.to_string(state.config.sample_rate)

        args = ["-q", "-D", device, "-t", "raw", "-f", "S16_LE", "-c", "1", "-r", rate]

        port =
          Port.open({:spawn_executable, arecord}, [
            :binary,
            :exit_status,
            :use_stdio,
            {:args, args}
          ])

        %{state | rec_port: port, rec_tail: <<>>}
    end
  end

  defp ensure_speaker_port(%{play_port: port} = state) when is_port(port), do: state

  defp ensure_speaker_port(state) do
    case System.find_executable("aplay") do
      nil ->
        state

      aplay ->
        sink = Application.get_env(:oira, :voice_speaker_device) || System.get_env("OIRA_SPEAKER_DEVICE") || "plug:reachymini_audio_sink"
        rate = Integer.to_string(state.config.sample_rate)

        args = ["-q", "-D", sink, "-t", "raw", "-f", "S16_LE", "-c", "1", "-r", rate, "--buffer-time=80000"]

        port =
          Port.open({:spawn_executable, aplay}, [
            :binary,
            :exit_status,
            :use_stdio,
            {:args, args}
          ])

        %{state | play_port: port}
    end
  end

  defp stop_speaker_playback(state) do
    if state.play_timer_ref, do: Process.cancel_timer(state.play_timer_ref)
    safe_close_port(state.play_port)
    clear_motion_offsets()

    %{
      state
      | play_port: nil,
        play_timer_ref: nil,
        speaking?: false,
        playback_ends_at_ms: nil,
        echo_guard_until_ms: nil
    }
  end

  defp teardown_session(state, opts) do
    auto_rec = Keyword.get(opts, :auto_reconnect?, false)
    if state.reconnect_timer_ref, do: Process.cancel_timer(state.reconnect_timer_ref)
    if state.play_timer_ref, do: Process.cancel_timer(state.play_timer_ref)
    if state.ping_timer_ref, do: Process.cancel_timer(state.ping_timer_ref)
    if state.pong_timer_ref, do: Process.cancel_timer(state.pong_timer_ref)
    safe_close_port(state.rec_port)
    safe_close_port(state.play_port)

    # RFC 6455 graceful close frame so OpenAI / HF release the server GPU session immediately
    state =
      if not is_nil(state.conn) and not is_nil(state.ws) do
        send_raw_frame(state, :close)
      else
        state
      end

    if state.conn, do: _ = Mint.HTTP.close(state.conn)
    Manager.set_listening(false)
    clear_motion_offsets()

    %{
      state
      | conn: nil,
        ws: nil,
        upgrade_ref: nil,
        rec_port: nil,
        play_port: nil,
        play_timer_ref: nil,
        ping_timer_ref: nil,
        pong_timer_ref: nil,
        reconnect_timer_ref: nil,
        rec_tail: <<>>,
        speaking?: false,
        mic_streaming_logged?: false,
        playback_ends_at_ms: nil,
        echo_guard_until_ms: nil,
        status: :disconnected,
        phase: :idle,
        auto_reconnect?: auto_rec
    }
  end

  # Jittered exponential backoff to prevent reconnection storms (Network Programming in Elixir & Erlang, Ch. 5)
  defp schedule_reconnect(state) do
    attempt = state.reconnect_attempt + 1
    base = min(1_000 * trunc(:math.pow(2, min(attempt - 1, 3))), @max_backoff_ms)
    half = max(div(base, 2), 1)
    jitter = Enum.random(-half..half)
    delay = max(base + jitter, 250)
    ref = Process.send_after(self(), :reconnect, delay)
    %{state | reconnect_attempt: attempt, reconnect_timer_ref: ref, status: :reconnecting}
  end

  # ===========================================================================
  # Embodied Motion, Rust ONNX Gestures & MCP Tool Execution
  # ===========================================================================

  defp drive_live_wobble(pcm, prev_ema, time_s, dt_s) do
    rms = AudioFormat.rms(pcm)
    norm = min(max(rms - 250.0, 0.0) / 4_000.0, 1.0)
    ema = prev_ema * 0.55 + norm * 0.45
    next_time_s = (time_s || 0.0) + dt_s

    if Body.armed_ready?() and Process.whereis(Manager) != nil do
      pose = GestureDirector.speech_wobble_pose(next_time_s, ema)
      Manager.set_offset(:speech, pose)
    end

    {ema, next_time_s}
  end

  defp dispatch_say_gestures([], _turn_id, idx, _demo?), do: idx
  defp dispatch_say_gestures(_sentences, _turn_id, idx, true), do: idx

  defp dispatch_say_gestures(sentences, turn_id, start_idx, false) do
    parent = self()

    Enum.reduce(sentences, start_idx, fn raw, idx ->
      clean = String.trim(raw)

      if clean != "" do
        spawn_io(fn ->
          case GesturePolicy.predict(clean, :say, level: "every_sentence") do
            {:ok, pred} ->
              send(parent, {:say_gesture_ready, turn_id, idx, clean, pred})

            _ ->
              :ok
          end
        end)

        idx + 1
      else
        idx
      end
    end)
  end

  defp fire_react_gesture(text, parent) do
    spawn_io(fn ->
      case GesturePolicy.predict(text, :react, level: "when_sure") do
        {:ok, pred} ->
          send(parent, {:gesture_pred, :react, pred})
          GestureDirector.perform(pred.move, pred, mode: :play, max_duration_s: 2.5, kind: :react)

        _ ->
          :ok
      end
    end)
  end

  defp orient_toward_speaker do
    if Body.armed_ready?() and Process.whereis(Manager) != nil and Process.whereis(XmosDoa) != nil do
      doa = XmosDoa.status()

      if is_map(doa) and doa[:speech_detected] === true and is_number(doa[:relative_yaw_rad]) and
           abs(doa.relative_yaw_rad) <= 0.78 do
        yaw = (doa.relative_yaw_rad * 0.55) |> max(-0.42) |> min(0.42)

        if abs(yaw) >= 0.08 do
          Manager.set_offset(:face, %FullBodyPose{head_yaw: Float.round(yaw, 3), head_pitch: -0.04})
        end
      end
    end
  end

  defp clear_motion_offsets do
    if Process.whereis(Manager) != nil do
      Manager.clear_offset(:speech)
      Manager.clear_offset(:face)
    end
  end

  defp execute_realtime_tool("look_at_camera", _args_json, _tool_map) do
    case Snapshot.capture(actor: :human, explicit: true, label: "Realtime Look") do
      {:ok, snap} ->
        b64 = snap[:image_base64] || Base.encode64(File.read!(snap.path))
        {Jason.encode!(%{ok: true, note: "Live camera frame attached below."}),
         [image_base64: b64, image_mime: snap[:mime] || "image/jpeg"]}

      {:error, reason} ->
        {Jason.encode!(%{ok: false, error: inspect(reason)}), []}
    end
  end

  defp execute_realtime_tool("inspect_beam_runtime", args_json, _tool_map) do
    {:ok, data} = BeamIntrospect.execute(args_json)
    {Jason.encode!(%{ok: true, data: data}), []}
  end

  defp execute_realtime_tool("play_emotion", args_json, _tool_map) do
    {:ok, data} = BeamIntrospect.play_emotions(args_json)
    {Jason.encode!(data), []}
  end

  defp execute_realtime_tool(name, args_json, tool_map) do
    case ToolSpaces.execute_openai_tool_call(name, args_json, tool_map) do
      {:ok, result} -> {Jason.encode!(%{ok: true, result: result}), []}
      {:error, reason} -> {Jason.encode!(%{ok: false, error: inspect(reason)}), []}
    end
  end

  defp record_realtime_telemetry(state, meta) do
    cfg = state.config || %{}

    TurnTelemetry.record_turn(%{
      language: state.language,
      voice_mode: Atom.to_string(Map.get(cfg, :mode, :openai_realtime)),
      brain_adapter: "Oira.Voice.RealtimeSession",
      model: Map.get(cfg, :model_label, "realtime-s2s"),
      stt_model: "realtime-ws",
      tts_model: "realtime-ws",
      tts_voice: Map.get(cfg, :voice, "marin"),
      stt_ms: 0,
      ttft_ms: state.last_ttfa_ms,
      ttfa_ms: state.last_ttfa_ms,
      llm_ms: state.last_ttfa_ms,
      tts_ms: 0,
      gesture_ms:
        (state.last_react_pred && state.last_react_pred[:latency_ms]) ||
          (state.last_say_pred && state.last_say_pred[:latency_ms]) || 0,
      gesture_source:
        (state.last_react_pred && state.last_react_pred[:source]) ||
          (state.last_say_pred && state.last_say_pred[:source]) || :rust_onnx,
      react_gesture: state.last_react_pred && state.last_react_pred[:move],
      react_confidence: state.last_react_pred && state.last_react_pred[:confidence],
      say_gesture: state.last_say_pred && state.last_say_pred[:move],
      say_confidence: state.last_say_pred && state.last_say_pred[:confidence],
      sentences_played: 1,
      vision: false,
      s2s_turn_latency: meta[:turn_latency]
    })
  end

  defp public_status(state) do
    %{
      status: state.status,
      phase: state.phase,
      connected?: state.status == :connected,
      mode: state.config && state.config.mode,
      model_label: state.config && state.config.model_label,
      voice: state.config && state.config.voice,
      sample_rate: state.config && state.config.sample_rate,
      last_ttfa_ms: state.last_ttfa_ms,
      turns_completed: state.turns_completed,
      last_error: state.last_error
    }
  end

  defp broadcast_status(state) do
    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(Oira.PubSub, @topic, {:realtime_status, public_status(state)})
      PubSub.broadcast(
        Oira.PubSub,
        RobotConversationLoop.topic(),
        {:hands_free_status, %{active: state.status == :connected, phase: state.phase}}
      )
    end
  end

  defp broadcast_turn(user_text, reply_text, lang) do
    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(
        Oira.PubSub,
        RobotConversationLoop.topic(),
        {:hands_free_turn, %{user: user_text, reply: reply_text, language: lang}}
      )
    end
  end

  defp safe_mcp_tools do
    if Process.whereis(ToolSpaces), do: ToolSpaces.openai_tools(auto_discover: false), else: {[], %{}}
  rescue
    _ -> {[], %{}}
  end

  defp safe_stop_rest_loop do
    if Process.whereis(RobotConversationLoop), do: RobotConversationLoop.stop_listening(), else: :ok
  rescue
    _ -> :ok
  end

  defp spawn_io(fun) do
    if Process.whereis(Oira.IOTasks) do
      Task.Supervisor.start_child(Oira.IOTasks, fun)
    else
      Task.start(fun)
    end
  end

  defp safe_close_port(port) when is_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

  defp safe_close_port(_), do: :ok

  defp in_explicit_demo?(until_ms, now) when is_integer(until_ms), do: now < until_ms
  defp in_explicit_demo?(_, _), do: false

  defp chunk_byte_size(rate), do: div(rate * 2 * @chunk_ms, 1_000)

  @doc false
  @spec echo_guarded?(boolean(), integer() | nil, integer()) :: boolean()
  def echo_guarded?(true, _guard_until_ms, _now_ms), do: true
  def echo_guarded?(false, guard_until_ms, now_ms) when is_integer(guard_until_ms), do: now_ms < guard_until_ms
  def echo_guarded?(false, nil, _now_ms), do: false

  @doc false
  @spec next_playback_end_ms(integer() | nil, integer(), pos_integer()) :: integer()
  def next_playback_end_ms(prev_end_ms, now_ms, chunk_dur_ms) when is_integer(prev_end_ms) do
    max(prev_end_ms, now_ms) + chunk_dur_ms
  end

  def next_playback_end_ms(nil, now_ms, chunk_dur_ms), do: now_ms + chunk_dur_ms

  @doc false
  @spec remaining_playback_ms(integer() | nil, integer(), pos_integer()) :: pos_integer()
  def remaining_playback_ms(ends_at_ms, now_ms, echo_tail_ms) when is_integer(ends_at_ms) do
    max(ends_at_ms - now_ms + echo_tail_ms, echo_tail_ms)
  end

  def remaining_playback_ms(nil, _now_ms, echo_tail_ms), do: echo_tail_ms

  @doc false
  @spec apply_pcm_gain(binary(), number()) :: binary()
  def apply_pcm_gain(pcm, gain) when is_binary(pcm) and gain == 1.0, do: pcm

  def apply_pcm_gain(pcm, gain) when is_binary(pcm) and is_number(gain) and gain > 0 do
    for <<sample::little-signed-16 <- pcm>>, into: <<>> do
      scaled = round(sample * gain)
      clamped = scaled |> max(-32_768) |> min(32_767)
      <<clamped::little-signed-16>>
    end
  end

  defp mic_gain do
    case System.get_env("OIRA_REALTIME_MIC_GAIN") do
      nil ->
        @default_mic_gain

      raw ->
        case Float.parse(String.trim(raw)) do
          {v, _} when v > 0.1 and v <= 20.0 -> v
          _ -> @default_mic_gain
        end
    end
  end

  defp split_chunks(bin, size, acc) when byte_size(bin) >= size do
    <<chunk::binary-size(^size), rest::binary>> = bin
    split_chunks(rest, size, [chunk | acc])
  end

  defp split_chunks(rest, _size, acc), do: {Enum.reverse(acc), rest}

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp format_error(:openai_api_key_required), do: "Enter your OpenAI API key to connect OpenAI Realtime."
  defp format_error(:invalid_realtime_url), do: "Realtime URL must start with ws://, wss://, or https://."
  defp format_error({:allocator_http_error, status, _}), do: "Session allocator returned HTTP #{status}."
  defp format_error(reason), do: inspect(reason)
end
