defmodule OiraWeb.ShowcaseLive do
  @moduledoc """
  **Oira Live Showcase** — focused 1-screen BEAM + Rust alternative Reachy Mini
  Conversation App.

  Designed for zero-clutter onboarding and live proof of non-blocking BEAM
  concurrency on Raspberry Pi CM4:
  - 1-click **Sign in with Hugging Face** (PKCE OAuth / RFC 8628 Device Flow → auto-activates
    **Qwen3-ASR + Gemma 4 Vision + Qwen3-TTS** / Kokoro-82M) or pluggable
    **OpenAI / Custom Realtime WebSocket S2S**
  - Compatible with Pollen Robotics' **Hugging Face MCP Tool Spaces**
    (`reachy-mini-search-tool`, `reachy-mini-weather-tool`, and custom Spaces)
  - Simultaneous **30 fps Live Eyes WebRTC**, **50 Hz Stewart IK motion**,
    **Rust ONNX gestures**, and hands-free / text voice chat with **zero Python**
  - Live **BEAM Non-Blocking Concurrency** telemetry proof strip
  - 1-click **Return to Stock Reachy Mini OS** (100% non-destructive coexistence)
  """

  use OiraWeb, :live_view

  alias Membrane.WebRTC.Live.Player
  alias Oira.Access.Grant
  alias Oira.Body
  alias Oira.Brain
  alias Oira.Brain.HuggingFace, as: HFBrain
  alias Oira.Companion.{Coexistence, HFAuth, HFStack}
  alias Oira.Edition
  alias Oira.MCP.ToolSpaces
  alias Oira.Media.VideoPipeline
  alias Oira.Motion.{EmotionCatalog, Manager}
  alias Oira.Sleep
  alias Oira.Sound
  alias Oira.Telemetry.ConcurrencyProbe
  alias Oira.Vision.Snapshot
  alias Oira.Voice.{
    GesturePolicy,
    RealtimeConfig,
    RealtimeSession,
    RobotConversationLoop,
    STT,
    TTS,
    TurnTelemetry
  }
  alias Oira.Voice.TTS.HuggingFace, as: HFTTS
  alias Phoenix.PubSub

  @probe_interval_ms 2_000
  @max_messages 14

  @impl true
  def mount(_params, _session, socket) do
    locale = "en"
    Gettext.put_locale(OiraWeb.Gettext, locale)

    if connected?(socket) do
      if Process.whereis(Oira.PubSub) do
        PubSub.subscribe(Oira.PubSub, "body:state")
        PubSub.subscribe(Oira.PubSub, HFAuth.topic())
        PubSub.subscribe(Oira.PubSub, ToolSpaces.topic())
        PubSub.subscribe(Oira.PubSub, RobotConversationLoop.topic())
        PubSub.subscribe(Oira.PubSub, RealtimeSession.topic())
        PubSub.subscribe(Oira.PubSub, TurnTelemetry.topic())
      end

      Process.send_after(self(), :refresh_probe, @probe_interval_ms)
    end

    hf_auth = HFAuth.status()
    hf_stack = HFStack.status()
    voice_loop = safe_voice_loop_status()
    rt_config = RealtimeConfig.public_status()
    rt_status = RealtimeSession.status()

    {:ok,
     socket
     |> assign(:page_title, "Oira Live — Reachy Mini BEAM OS")
     |> assign(:locale, locale)
     |> assign(:edition, Edition.current())
     |> assign(:armed, safe_armed?())
     |> assign(:sleep_phase, safe_sleep_phase())
     |> assign(:hf_auth, hf_auth)
     |> assign(:hf_stack, hf_stack)
     |> assign(:rt_config, rt_config)
     |> assign(:rt_status, rt_status)
     |> assign(:tool_spaces, ToolSpaces.list_spaces())
     |> assign(:mcp_drawer_open, false)
     |> assign(:new_space_id, "")
     |> assign(:stream_status, :disconnected)
     |> assign(:pipeline, nil)
     |> assign(:stream_error, nil)
     |> assign(:voice_active, voice_loop.active or rt_status.connected?)
     |> assign(:voice_phase, if(rt_status.connected?, do: rt_status.phase, else: voice_loop.phase))
     |> assign(:messages, [])
     |> assign(:chat_input, "")
     |> assign(:thinking, false)
     |> assign(:head_yaw_deg, 0.0)
     |> assign(:head_pitch_deg, 0.0)
     |> assign(:probe, ConcurrencyProbe.snapshot())
     |> assign(:last_turn, List.first(TurnTelemetry.recent(1)))
     |> assign(:fullscreen_hud, false)
     |> assign(:confirm_stock_return, false)
     |> assign(:current_uri, "/showcase")
     |> assign(:current_host, nil)
     |> assign(:notice, nil)
     |> assign(:error, nil)}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    parsed = URI.parse(uri)

    {:noreply,
     socket
     |> assign(:current_uri, uri)
     |> assign(:current_host, parsed.host)}
  end

  @impl true
  def terminate(_reason, socket) do
    stop_video_pipeline(socket.assigns[:pipeline])
    :ok
  end

  # ===========================================================================
  # Locale, Wake/Sleep, and Stock Coexistence Events
  # ===========================================================================

  @impl true
  def handle_event("set_locale", %{"locale" => lang}, socket) when lang in ["en", "es"] do
    Gettext.put_locale(OiraWeb.Gettext, lang)
    {:noreply, assign(socket, :locale, lang)}
  end

  def handle_event("toggle_fullscreen_hud", _params, socket) do
    {:noreply, assign(socket, :fullscreen_hud, !socket.assigns.fullscreen_hud)}
  end

  def handle_event("toggle_wake_sleep", _params, socket) do
    if grant_allows?(socket, :admin) do
      if socket.assigns.armed do
        case Sleep.sleep(socket.assigns.locale) do
          :ok ->
            {:noreply,
             socket
             |> assign(:sleep_phase, :falling_asleep)
             |> assign(:error, nil)
             |> assign(:notice, gettext("Putting Oira smoothly to sleep…"))}

          {:error, :unsupported_backend} ->
            _ = Body.disable()
            {:noreply, assign(socket, armed: safe_armed?(), sleep_phase: :awake, notice: gettext("Oira disarmed."))}

          {:error, reason} ->
            {:noreply, assign(socket, :error, "#{gettext("Sleep failed:")} #{inspect(reason)}")}
        end
      else
        case Sleep.wake_up() do
          :ok ->
            {:noreply,
             socket
             |> assign(:armed, safe_armed?())
             |> assign(:sleep_phase, :waking)
             |> assign(:error, nil)
             |> assign(:notice, gettext("Waking Oira smoothly — lifting to neutral, then 50 Hz breathing…"))}

          {:error, :unsupported_backend} ->
            _ = Body.enable()
            {:noreply,
             socket
             |> assign(:armed, safe_armed?())
             |> assign(:sleep_phase, :awake)
             |> assign(:error, nil)
             |> assign(:notice, gettext("Oira armed and ready."))}

          {:error, :already_armed} ->
            {:noreply, assign(socket, armed: true, sleep_phase: safe_sleep_phase(), error: nil)}

          {:error, reason} ->
            {:noreply,
             socket
             |> assign(:armed, safe_armed?())
             |> assign(:sleep_phase, safe_sleep_phase())
             |> assign(:error, "#{gettext("Wake failed:")} #{inspect(reason)}")}
        end
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to wake or sleep Oira."))}
    end
  end

  def handle_event("arm_return_stock", _params, socket) do
    if grant_allows?(socket, :admin) do
      {:noreply, assign(socket, :confirm_stock_return, true)}
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to switch OS."))}
    end
  end

  def handle_event("cancel_return_stock", _params, socket) do
    {:noreply, assign(socket, :confirm_stock_return, false)}
  end

  def handle_event("confirm_return_stock", _params, socket) do
    if grant_allows?(socket, :admin) do
      case Coexistence.switch_to_stock_async(confirm: true) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:confirm_stock_return, false)
           |> assign(:notice, gettext("Handing serial bus & camera back to Stock Reachy Mini OS…"))}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:confirm_stock_return, false)
           |> assign(:error, "#{gettext("Could not switch to stock OS:")} #{inspect(reason)}")}
      end
    else
      {:noreply, socket}
    end
  end

  # ===========================================================================
  # Hugging Face 1-Click Sign-In & Voice Selection
  # ===========================================================================

  def handle_event("start_hf_oauth", _params, socket) do
    if grant_allows?(socket, :admin) do
      redirect_uri = HFAuth.default_redirect_uri(socket.assigns[:current_host])
      return_url = socket.assigns[:current_uri] || "/showcase"

      case HFAuth.create_oauth_session(redirect_uri, return_url: return_url) do
        {:ok, %{authorize_url: authorize_url}} ->
          {:noreply, redirect(socket, external: authorize_url)}

        {:error, _reason} ->
          handle_event("start_hf_device_login", %{}, socket)
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to sign in to Hugging Face."))}
    end
  end

  def handle_event("start_hf_device_login", _params, socket) do
    if grant_allows?(socket, :admin) do
      case HFAuth.start_device_login() do
        {:ok, info} ->
          {:noreply,
           socket
           |> assign(:hf_auth, HFAuth.status())
           |> assign(:error, nil)
           |> assign(
             :notice,
             gettext("Enter code %{code} on Hugging Face to connect %{stt} + %{brain} + %{tts}.",
               code: info.user_code,
               stt: short_model(socket.assigns.hf_stack.stt_model),
               brain: short_model(socket.assigns.hf_stack.brain_model),
               tts: short_model(socket.assigns.hf_stack.tts_model)
             )
           )}

        {:error, reason} ->
          {:noreply, assign(socket, :error, "#{gettext("Hugging Face sign-in unavailable:")} #{inspect(reason)}")}
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to sign in to Hugging Face."))}
    end
  end

  def handle_event("cancel_hf_device_login", _params, socket) do
    if grant_allows?(socket, :admin) do
      HFAuth.cancel_device_login()
      {:noreply, assign(socket, :hf_auth, HFAuth.status())}
    else
      {:noreply, socket}
    end
  end

  def handle_event("sign_out_hf", _params, socket) do
    if grant_allows?(socket, :admin) do
      HFAuth.sign_out()
      {:noreply,
       socket
       |> assign(:hf_auth, HFAuth.status())
       |> assign(:hf_stack, HFStack.status())
       |> assign(:notice, gettext("Signed out of Hugging Face."))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("activate_hf_cloud", _params, socket) do
    if grant_allows?(socket, :admin) do
      {:ok, st} = HFStack.activate_full_hf_cloud()

      {:noreply,
       socket
       |> assign(:hf_stack, st)
       |> assign(
         :notice,
         gettext("Hugging Face Cloud active (%{stt} + %{brain} + %{tts}).",
           stt: short_model(st.stt_model),
           brain: short_model(st.brain_model),
           tts: short_model(st.tts_model)
         )
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_voice_preset", %{"preset" => preset}, socket) do
    if grant_allows?(socket, :admin) do
      case preset do
        "qwen3_serena" ->
          {:ok, st} =
            HFStack.activate_full_hf_cloud(
              tts_model: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
              tts_voice: "Serena"
            )

          {:noreply, assign(socket, hf_stack: st, notice: gettext("Voice set to Qwen3-TTS Serena."))}

        "qwen3_aiden" ->
          {:ok, st} =
            HFStack.activate_full_hf_cloud(
              tts_model: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
              tts_voice: "Aiden"
            )

          {:noreply, assign(socket, hf_stack: st, notice: gettext("Voice set to Qwen3-TTS Aiden."))}

        "kokoro_fast" ->
          voice = if socket.assigns.locale == "es", do: "ef_dora", else: "af_heart"

          {:ok, st} =
            HFStack.activate_full_hf_cloud(
              tts_model: "hexgrad/Kokoro-82M",
              tts_voice: voice
            )

          {:noreply, assign(socket, hf_stack: st, notice: gettext("Voice set to Kokoro-82M Fast (~700 ms)."))}

        _ ->
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_stt_model", %{"stt_model" => model}, socket) do
    if grant_allows?(socket, :admin) and is_binary(model) and model != "" do
      :ok = STT.set_adapter(Oira.Voice.STT.HuggingFace)
      :ok = STT.set_hf_model(model)
      {:noreply, assign(socket, hf_stack: HFStack.status(), notice: gettext("STT set to %{model}.", model: model))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("test_voice", _params, socket) do
    if grant_allows?(socket, :controller) do
      lang = socket.assigns.locale

      prompt =
        if lang == "es",
          do: "Saluda brevemente con entusiasmo en español como Oira corriendo en BEAM y Rust sobre Reachy Mini. Sin acotaciones ni asteriscos.",
          else: "Greet warmly in one short sentence as Oira running live on BEAM and Rust on Reachy Mini. Speak pure dialogue only, no asterisks or stage directions."

      if socket.assigns.rt_status.connected? do
        _ = RealtimeSession.send_text(prompt)

        {:noreply,
         socket
         |> assign(:error, nil)
         |> assign(
           :notice,
           gettext("Speaking live via Realtime WebSocket (%{model} · %{voice})…",
             model: socket.assigns.rt_status.model_label || socket.assigns.rt_config.active_model_label,
             voice: socket.assigns.rt_status.voice || socket.assigns.rt_config.active_voice
           )
         )}
      else
        parent = self()
        hf_stack = socket.assigns.hf_stack

        spawn_io(fn ->
          res =
            with {:ok, resp} <-
                   HFBrain.reply(
                     [%{role: :user, content: prompt}],
                     model: hf_stack.brain_model,
                     language: lang,
                     max_tokens: 60,
                     timeout_ms: 25_000,
                     use_mcp_tools: false
                   ),
                 clean_text = RobotConversationLoop.sanitize_for_speech(resp.text),
                 {:ok, say_pred} = GesturePolicy.predict(clean_text, :say),
                 _ = play_trained_emotion(say_pred.move, 3.0),
                 {:ok, audio} <-
                   HFTTS.synthesize(clean_text,
                     model: hf_stack.tts_model,
                     voice: hf_stack.tts_voice,
                     language: lang,
                     timeout_ms: 30_000
                   ) do
              _ = Sound.play_wav_binary(audio.audio)

              TurnTelemetry.record_turn(%{
                voice_mode: "hf_router",
                stt_ms: nil,
                ttft_ms: resp.latency_ms,
                ttfa_ms: resp.latency_ms + audio.duration_ms,
                llm_ms: resp.latency_ms,
                tts_ms: audio.duration_ms,
                gesture_ms: round(say_pred[:latency_ms] || 0),
                language: lang,
                vision: false,
                brain_adapter: "Oira.Brain.HuggingFace",
                model: resp.model,
                stt_model: hf_stack.stt_model,
                tts_model: hf_stack.tts_model,
                tts_voice: audio.voice,
                say_gesture: say_pred.move,
                say_confidence: say_pred.confidence,
                gesture_source: Atom.to_string(say_pred.source)
              })

              {:ok, clean_text, resp.latency_ms, audio.duration_ms, audio.voice}
            end

          send(parent, {:showcase_voice_test_done, res})
        end)

        {:noreply,
         assign(socket,
           thinking: true,
           error: nil,
           notice:
             gettext("Speaking live via %{brain} + %{tts} (%{voice})…",
               brain: short_model(hf_stack.brain_model),
               tts: short_model(hf_stack.tts_model),
               voice: hf_stack.tts_voice
             )
         )}
      end
    else
      {:noreply, socket}
    end
  end

  # ===========================================================================
  # MCP Tool Spaces Drawer (Pollen & Community Hugging Face Spaces)
  # ===========================================================================

  def handle_event("toggle_mcp_drawer", _params, socket) do
    {:noreply, assign(socket, :mcp_drawer_open, !socket.assigns.mcp_drawer_open)}
  end

  def handle_event("toggle_tool_space", %{"id" => space_id, "enabled" => enabled_str}, socket) do
    if grant_allows?(socket, :admin) do
      enabled? = enabled_str == "true"

      case ToolSpaces.set_enabled(space_id, enabled?) do
        {:ok, _} ->
          if enabled? do
            parent = self()
            spawn_io(fn -> send(parent, {:tool_space_discovered, space_id, ToolSpaces.discover_tools(space_id)}) end)
          end

          {:noreply,
           socket
           |> assign(:tool_spaces, ToolSpaces.list_spaces())
           |> assign(:notice, if(enabled?, do: gettext("Enabled MCP Space %{id}.", id: space_id), else: gettext("Disabled MCP Space %{id}.", id: space_id)))}

        {:error, reason} ->
          {:noreply, assign(socket, :error, inspect(reason))}
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to configure MCP Tool Spaces."))}
    end
  end

  def handle_event("add_tool_space", %{"space_id" => raw_id}, socket) do
    if grant_allows?(socket, :admin) do
      case ToolSpaces.add_space(raw_id) do
        {:ok, space} ->
          {:noreply,
           socket
           |> assign(:tool_spaces, ToolSpaces.list_spaces())
           |> assign(:new_space_id, "")
           |> assign(:notice, gettext("Added MCP Space %{id} (toggle ON to allow Gemma 4 to call it).", id: space.id))}

        {:error, :invalid_space_id} ->
          {:noreply, assign(socket, :error, gettext("Use owner/space-name format (e.g. pollen-robotics/reachy-mini-weather-tool)."))}

        {:error, reason} ->
          {:noreply, assign(socket, :error, inspect(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("remove_tool_space", %{"id" => space_id}, socket) do
    if grant_allows?(socket, :admin) do
      _ = ToolSpaces.remove_space(space_id)
      {:noreply, assign(socket, :tool_spaces, ToolSpaces.list_spaces())}
    else
      {:noreply, socket}
    end
  end

  # ===========================================================================
  # 30 fps Live Eyes WebRTC Camera
  # ===========================================================================

  def handle_event("start_stream", _params, %{assigns: %{pipeline: pid}} = socket) when is_pid(pid) do
    {:noreply, socket}
  end

  def handle_event("start_stream", _params, socket) do
    if grant_allows?(socket, :viewer) do
      signaling = Membrane.WebRTC.Signaling.new()

      opts = %{
        webrtc_signaling: signaling,
        pubsub_topic: "video:showcase:#{socket.id}"
      }

      case VideoPipeline.start_exclusive(opts) do
        {:ok, _sup, pipeline} ->
          Process.monitor(pipeline)

          {:noreply,
           socket
           |> assign(:stream_status, :streaming)
           |> assign(:pipeline, pipeline)
           |> assign(:stream_error, nil)
           |> Player.attach(id: "showcase-eyes-player", signaling: signaling)}

        {:error, reason} ->
          {:noreply, assign(socket, :stream_error, "Camera unavailable: #{inspect(reason)}")}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("stop_stream", _params, socket) do
    stop_video_pipeline(socket.assigns[:pipeline])
    {:noreply, assign(socket, stream_status: :disconnected, pipeline: nil, stream_error: nil)}
  end

  # ===========================================================================
  # Hands-Free Mic, Text Chat & Vision "Look & Describe"
  # ===========================================================================

  def handle_event("toggle_hands_free", _params, socket) do
    if grant_allows?(socket, :controller) do
      if socket.assigns.rt_config.realtime_mode? do
        if socket.assigns.rt_status.connected? do
          _ = RealtimeSession.disconnect()

          {:noreply,
           socket
           |> assign(:rt_status, RealtimeSession.status())
           |> assign(:voice_active, false)
           |> assign(:voice_phase, :idle)
           |> assign(:notice, gettext("Realtime WebSocket disconnected."))}
        else
          case RealtimeSession.connect(language: socket.assigns.locale) do
            :ok ->
              {:noreply,
               socket
               |> assign(:rt_status, RealtimeSession.status())
               |> assign(:voice_active, true)
               |> assign(:voice_phase, :connecting)
               |> assign(:error, nil)
               |> assign(:notice, gettext("Connecting full-duplex Realtime WebSocket…"))}

            {:error, reason} ->
              {:noreply,
               socket
               |> assign(:rt_status, RealtimeSession.status())
               |> assign(:error, "#{gettext("Realtime connect failed:")} #{inspect(reason)}")}
          end
        end
      else
        if socket.assigns.voice_active do
          _ = RobotConversationLoop.stop_listening()
          {:noreply, assign(socket, voice_active: false, voice_phase: :idle)}
        else
          if socket.assigns.rt_status.connected?, do: _ = RealtimeSession.disconnect()

          case RobotConversationLoop.start_listening() do
            :ok ->
              {:noreply,
               socket
               |> assign(:rt_status, RealtimeSession.status())
               |> assign(:voice_active, true)
               |> assign(:voice_phase, :listening)}

            {:error, reason} ->
              {:noreply, assign(socket, :error, "#{gettext("Mic unavailable:")} #{inspect(reason)}")}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_voice_mode", %{"mode" => mode}, socket) do
    if grant_allows?(socket, :admin) do
      case RealtimeConfig.save(%{"mode" => mode}) do
        {:ok, rt_cfg} ->
          cond do
            rt_cfg.mode == :hf_router and socket.assigns.rt_status.connected? ->
              _ = RealtimeSession.disconnect()

            rt_cfg.realtime_mode? and safe_voice_loop_status().active ->
              _ = RobotConversationLoop.stop_listening()

            true ->
              :ok
          end

          rt_status = RealtimeSession.status()
          voice_loop = safe_voice_loop_status()

          {:noreply,
           socket
           |> assign(:rt_config, rt_cfg)
           |> assign(:rt_status, rt_status)
           |> assign(:voice_active, rt_status.connected? or voice_loop.active)
           |> assign(:voice_phase, if(rt_status.connected?, do: rt_status.phase, else: voice_loop.phase))
           |> assign(:error, nil)
           |> assign(:notice, gettext("Voice engine switched to %{mode}.", mode: voice_mode_label(rt_cfg.mode)))}

        {:error, reason} ->
          {:noreply, assign(socket, :error, "#{gettext("Could not save voice mode:")} #{inspect(reason)}")}
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to change voice backend."))}
    end
  end

  def handle_event("save_realtime_config", params, socket) do
    if grant_allows?(socket, :admin) do
      connect_after? = params["connect"] in ["true", "1"]

      case RealtimeConfig.save(params) do
        {:ok, rt_cfg} ->
          if connect_after? and rt_cfg.realtime_mode? do
            case RealtimeSession.connect(language: socket.assigns.locale) do
              :ok ->
                {:noreply,
                 socket
                 |> assign(:rt_config, rt_cfg)
                 |> assign(:rt_status, RealtimeSession.status())
                 |> assign(:voice_active, true)
                 |> assign(:voice_phase, :connecting)
                 |> assign(:error, nil)
                 |> assign(:notice, gettext("Saved & connecting Realtime WebSocket…"))}

              {:error, reason} ->
                {:noreply,
                 socket
                 |> assign(:rt_config, rt_cfg)
                 |> assign(:rt_status, RealtimeSession.status())
                 |> assign(:error, "#{gettext("Saved, but Realtime connect failed:")} #{inspect(reason)}")}
            end
          else
            {:noreply,
             socket
             |> assign(:rt_config, rt_cfg)
             |> assign(:error, nil)
             |> assign(:notice, gettext("Realtime settings saved (0600)."))}
          end

        {:error, reason} ->
          {:noreply, assign(socket, :error, "#{gettext("Invalid Realtime settings:")} #{inspect(reason)}")}
      end
    else
      {:noreply, assign(socket, :error, gettext("Admin access required to save Realtime credentials."))}
    end
  end

  def handle_event("disconnect_realtime", _params, socket) do
    if grant_allows?(socket, :controller) do
      _ = RealtimeSession.disconnect()

      {:noreply,
       socket
       |> assign(:rt_status, RealtimeSession.status())
       |> assign(:voice_active, false)
       |> assign(:voice_phase, :idle)
       |> assign(:notice, gettext("Realtime WebSocket disconnected."))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("send_chat", %{"text" => raw}, socket) do
    text = String.trim(raw || "")

    cond do
      text == "" or not grant_allows?(socket, :controller) or socket.assigns.thinking ->
        {:noreply, socket}

      (sleep_lang = RobotConversationLoop.sleep_intent(text)) != nil ->
        _ = Sleep.sleep(sleep_lang)

        {:noreply,
         socket
         |> assign(:chat_input, "")
         |> assign(:sleep_phase, :falling_asleep)
         |> assign(:notice, gettext("Putting Oira smoothly to sleep…"))}

      socket.assigns.rt_status.connected? ->
        _ = RealtimeSession.send_text(text)

        {:noreply,
         socket
         |> assign(:chat_input, "")
         |> assign(:error, nil)}

      true ->
        user_msg = %{id: System.unique_integer([:positive]), role: :user, text: text, snapshot_url: nil, tools: []}
        parent = self()
        lang = socket.assigns.locale
        hf_stack = socket.assigns.hf_stack

        spawn_io(fn ->
          res = run_showcase_turn(text, nil, lang, hf_stack)
          send(parent, {:showcase_turn_done, res})
        end)

        {:noreply,
         socket
         |> assign(:messages, append_msg(socket.assigns.messages, user_msg))
         |> assign(:chat_input, "")
         |> assign(:thinking, true)
         |> assign(:error, nil)}
    end
  end

  def handle_event("look_and_describe", _params, socket) do
    if grant_allows?(socket, :controller) and not socket.assigns.thinking do
      parent = self()
      lang = socket.assigns.locale
      hf_stack = socket.assigns.hf_stack

      prompt =
        if lang == "es",
          do: "Mira por tu cámara y describe con calidez en 2 frases cortas lo que ves delante de ti.",
          else: "Look through your camera and warmly describe in 2 short sentences what you see right in front of you."

      user_msg = %{
        id: System.unique_integer([:positive]),
        role: :user,
        text: if(lang == "es", do: "📸 Mira y describe lo que ves", else: "📸 Look & describe what you see"),
        snapshot_url: nil,
        tools: []
      }

      spawn_io(fn ->
        case Snapshot.capture(explicit: true, actor: :human, label: "Showcase Look") do
          {:ok, snap} ->
            if socket.assigns.rt_status.connected? do
              b64 = snap[:image_base64] || Base.encode64(File.read!(snap.path))
              _ = RealtimeSession.send_image_turn(prompt, b64, snap[:mime] || "image/jpeg")
              send(parent, {:showcase_turn_done, {:ok, "(speaking via Realtime WebSocket…)", snap[:url], [], "Realtime S2S Vision"}})
            else
              res = run_showcase_turn(prompt, snap, lang, hf_stack)
              send(parent, {:showcase_turn_done, res})
            end

          {:error, reason} ->
            send(parent, {:showcase_turn_done, {:error, {:snapshot_failed, reason}}})
        end
      end)

      {:noreply,
       socket
       |> assign(:messages, append_msg(socket.assigns.messages, user_msg))
       |> assign(:thinking, true)
       |> assign(:error, nil)
       |> assign(:notice, gettext("Capturing live camera frame for Gemma 4 Vision…"))}
    else
      {:noreply, socket}
    end
  end

  # ===========================================================================
  # Simple Interactive World & Motion Controls (50 Hz Stewart IK)
  # ===========================================================================

  def handle_event("look_direction", %{"yaw" => yaw_s, "pitch" => pitch_s}, socket) do
    if grant_allows?(socket, :controller) do
      yaw_deg = parse_float(yaw_s, 0.0)
      pitch_deg = parse_float(pitch_s, 0.0)
      yaw_rad = yaw_deg * :math.pi() / 180.0
      pitch_rad = pitch_deg * :math.pi() / 180.0

      spawn_io(fn ->
        if yaw_deg == 0.0 and pitch_deg == 0.0 do
          _ = Oira.center_head(duration: 0.45)
        else
          _ = Oira.look_at_angles(yaw_rad, pitch_rad, duration: 0.45)
        end
      end)

      {:noreply, assign(socket, head_yaw_deg: yaw_deg, head_pitch_deg: pitch_deg)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("play_reaction", %{"name" => name}, socket) do
    if grant_allows?(socket, :controller) do
      spawn_io(fn ->
        case name do
          "wiggle" -> _ = Oira.wiggle_antennas()
          "center" -> _ = Oira.center_head(duration: 0.45)
          anim when anim in ["happy", "curious", "nod", "excited"] -> _ = Oira.play_animation(anim)
          _ -> :ok
        end
      end)

      {:noreply, assign(socket, :notice, gettext("Playing reaction: %{name}", name: name))}
    else
      {:noreply, socket}
    end
  end

  # ===========================================================================
  # PubSub & Async Info Handlers
  # ===========================================================================

  @impl true
  def handle_info(:refresh_probe, socket) do
    Process.send_after(self(), :refresh_probe, @probe_interval_ms)

    {:noreply,
     socket
     |> assign(:probe, ConcurrencyProbe.snapshot())
     |> assign(:armed, safe_armed?())
     |> assign(:sleep_phase, safe_sleep_phase())}
  end

  def handle_info({:hf_auth_updated, status}, socket) do
    socket =
      if status.authenticated and not socket.assigns.hf_auth.authenticated do
        {:ok, hf_st} = HFStack.activate_full_hf_cloud()

        socket
        |> assign(:hf_stack, hf_st)
        |> assign(
          :notice,
          gettext("Signed in as @%{user} — %{stt} + %{brain} + %{tts} active!",
            user: status.username,
            stt: short_model(hf_st.stt_model),
            brain: short_model(hf_st.brain_model),
            tts: short_model(hf_st.tts_model)
          )
        )
      else
        socket
      end

    {:noreply, assign(socket, :hf_auth, status)}
  end

  def handle_info({:mcp_tool_spaces_updated, spaces}, socket) do
    {:noreply, assign(socket, :tool_spaces, spaces)}
  end

  def handle_info({:tool_space_discovered, space_id, res}, socket) do
    notice =
      case res do
        {:ok, tools} -> gettext("Discovered %{count} MCP tool(s) from %{id}.", count: length(tools), id: space_id)
        {:error, _} -> gettext("Enabled %{id} (tools will auto-discover when the Space wakes).", id: space_id)
      end

    {:noreply, assign(socket, tool_spaces: ToolSpaces.list_spaces(), notice: notice)}
  end

  def handle_info({:hands_free_status, %{active: active, phase: phase}}, socket) do
    {:noreply, assign(socket, voice_active: active, voice_phase: phase)}
  end

  def handle_info({:realtime_status, rt_status}, socket) when is_map(rt_status) do
    {:noreply,
     socket
     |> assign(:rt_status, rt_status)
     |> assign(:voice_active, rt_status.connected? or safe_voice_loop_status().active)
     |> assign(:voice_phase, if(rt_status.connected?, do: rt_status.phase, else: socket.assigns.voice_phase))}
  end

  def handle_info({:turn_telemetry, entry}, socket) when is_map(entry) do
    {:noreply, assign(socket, :last_turn, entry)}
  end

  def handle_info({:hands_free_turn, %{user: u, reply: r}}, socket) do
    u_msg = %{id: System.unique_integer([:positive]), role: :user, text: u, snapshot_url: nil, tools: []}
    a_msg = %{id: System.unique_integer([:positive]), role: :assistant, text: r, snapshot_url: nil, tools: []}

    messages =
      socket.assigns.messages
      |> append_msg(u_msg)
      |> append_msg(a_msg)

    {:noreply, assign(socket, :messages, messages)}
  end

  def handle_info({:body, :armed}, socket), do: {:noreply, assign(socket, armed: true, sleep_phase: safe_sleep_phase())}
  def handle_info({:body, :disarmed}, socket), do: {:noreply, assign(socket, armed: false, sleep_phase: safe_sleep_phase())}

  def handle_info({:sleep_phase, phase, _lang}, socket) do
    socket =
      socket
      |> assign(:sleep_phase, phase)
      |> assign(:armed, safe_armed?())

    socket =
      case phase do
        :awake ->
          if socket.assigns.armed,
            do: assign(socket, :notice, gettext("Oira awake — 50 Hz breathing active.")),
            else: socket

        :sleeping ->
          assign(socket, :notice, gettext("Oira is sleeping — touch antennas or click Wake Oira anytime."))

        :failed ->
          assign(socket, :error, gettext("Wake/sleep motion interrupted — motors safely disarmed."))

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_info({:drive_fault, reason}, socket) do
    {:noreply,
     socket
     |> assign(:armed, false)
     |> assign(:sleep_phase, safe_sleep_phase())
     |> assign(:error, "#{gettext("Motor safety disarm:")} #{inspect(reason)}")}
  end

  def handle_info({:showcase_voice_test_done, {:ok, text, llm_ms, tts_ms, voice}}, socket) do
    msg = %{
      id: System.unique_integer([:positive]),
      role: :assistant,
      text: text,
      snapshot_url: nil,
      tools: [],
      meta: "Gemma 4 #{llm_ms} ms · #{voice} #{tts_ms} ms"
    }

    {:noreply,
     socket
     |> assign(:thinking, false)
     |> assign(:messages, append_msg(socket.assigns.messages, msg))
     |> assign(:notice, gettext("Spoke live on robot speaker (LLM %{llm} ms · TTS %{tts} ms).", llm: llm_ms, tts: tts_ms))}
  end

  def handle_info({:showcase_voice_test_done, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:thinking, false)
     |> assign(:error, format_hf_error(reason))}
  end

  def handle_info({:showcase_turn_done, {:ok, reply_text, snap_url, tools_used, meta}}, socket) do
    msg = %{
      id: System.unique_integer([:positive]),
      role: :assistant,
      text: reply_text,
      snapshot_url: snap_url,
      tools: tools_used,
      meta: meta
    }

    {:noreply,
     socket
     |> assign(:thinking, false)
     |> assign(:messages, append_msg(socket.assigns.messages, msg))
     |> assign(:notice, nil)}
  end

  def handle_info({:showcase_turn_done, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:thinking, false)
     |> assign(:error, format_hf_error(reason))}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{assigns: %{pipeline: pid}} = socket) do
    {:noreply, assign(socket, stream_status: :disconnected, pipeline: nil)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  # ===========================================================================
  # Render
  # ===========================================================================

  @impl true
  def render(assigns) do
    enabled_tools_count = Enum.count(assigns.tool_spaces, & &1.enabled)
    hud = pipeline_hud(assigns.rt_config, assigns.rt_status, assigns.hf_stack, assigns.last_turn)
    assigns = assigns |> assign(:enabled_tools_count, enabled_tools_count) |> assign(:hud, hud)

    ~H"""
    <div id="oira-showcase" class="min-h-screen bg-slate-950 text-slate-100 flex flex-col">
      <%!-- Clean Top Header Bar --%>
      <header class="border-b border-slate-800/90 bg-slate-900/80 backdrop-blur px-4 sm:px-6 py-3">
        <div class="max-w-7xl mx-auto flex flex-wrap items-center justify-between gap-3">
          <div class="flex items-center gap-3 min-w-0">
            <span class="inline-flex h-9 w-9 items-center justify-center rounded-2xl bg-gradient-to-br from-emerald-500 to-sky-500 text-slate-950 font-black text-lg shadow-lg shadow-emerald-950/50">
              O
            </span>
            <div class="min-w-0">
              <div class="flex items-center gap-2">
                <h1 class="text-base sm:text-lg font-extrabold tracking-tight text-white truncate">
                  Oira Live
                </h1>
                <span class={[
                  "inline-flex items-center justify-center min-w-[84px] px-2 py-0.5 rounded-full text-[11px] font-bold border",
                  cond do
                    @sleep_phase in [:waking, :falling_asleep] ->
                      "bg-amber-950/90 text-amber-200 border-amber-600/80"

                    @armed ->
                      "bg-emerald-950/90 text-emerald-300 border-emerald-700/80"

                    true ->
                      "bg-slate-900 text-slate-400 border-slate-700"
                  end
                ]}>
                  <%= cond do %>
                    <% @sleep_phase == :waking -> %>☀️ <%= gettext("Waking…") %>
                    <% @sleep_phase == :falling_asleep -> %>🌙 <%= gettext("Sleeping…") %>
                    <% @armed -> %><%= gettext("Awake") %>
                    <% true -> %><%= gettext("Resting") %>
                  <% end %>
                </span>
              </div>
              <p class="text-[11px] text-slate-400 truncate">
                <%= gettext("Real-time BEAM + Rust Reachy Mini Conversation App · Zero Python on CM4") %>
              </p>
            </div>
          </div>

          <div class="flex flex-wrap items-center gap-2 text-xs">
            <%!-- EN / ES Toggle --%>
            <div class="inline-flex rounded-xl bg-slate-950 border border-slate-800 p-0.5 font-semibold">
              <button type="button" phx-click="set_locale" phx-value-locale="en"
                class={["px-2 py-1 rounded-lg transition", if(@locale == "en", do: "bg-slate-800 text-white", else: "text-slate-400 hover:text-white")]}>
                EN
              </button>
              <button type="button" phx-click="set_locale" phx-value-locale="es"
                class={["px-2 py-1 rounded-lg transition", if(@locale == "es", do: "bg-slate-800 text-white", else: "text-slate-400 hover:text-white")]}>
                ES
              </button>
            </div>

            <%!-- Wake / Sleep Toggle --%>
            <button
              id="showcase-wake-sleep-btn"
              type="button"
              phx-click="toggle_wake_sleep"
              class={[
                "px-3 py-1.5 rounded-xl font-bold transition border",
                if(@armed,
                  do: "bg-amber-950/70 hover:bg-amber-900/70 text-amber-200 border-amber-700/70",
                  else: "bg-emerald-600 hover:bg-emerald-500 text-white border-emerald-500")
              ]}
            >
              <%= if @armed, do: "🌙 " <> gettext("Sleep"), else: "☀️ " <> gettext("Wake Oira") %>
            </button>

            <%!-- Fullscreen Demo HUD Toggle --%>
            <button
              id="showcase-fullscreen-btn"
              type="button"
              phx-click="toggle_fullscreen_hud"
              class="px-3 py-1.5 rounded-xl bg-indigo-950/80 hover:bg-indigo-900/80 text-indigo-200 border border-indigo-700/80 font-bold transition"
            >
              ⛶ <%= gettext("Fullscreen HUD") %>
            </button>

            <%!-- MCP Tool Spaces Toggle --%>
            <button
              id="showcase-mcp-toggle-btn"
              type="button"
              phx-click="toggle_mcp_drawer"
              class={[
                "px-3 py-1.5 rounded-xl font-semibold transition border",
                if(@mcp_drawer_open or @enabled_tools_count > 0,
                  do: "bg-sky-950/80 text-sky-200 border-sky-700",
                  else: "bg-slate-900 text-slate-300 border-slate-700 hover:border-slate-500")
              ]}
            >
              🔌 MCP Tools (<%= @enabled_tools_count %>)
            </button>

            <%!-- Return to Stock Reachy Mini OS --%>
            <%= if @confirm_stock_return do %>
              <div class="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-xl bg-rose-950 border border-rose-700">
                <span class="text-rose-200 font-semibold"><%= gettext("Switch to Stock?") %></span>
                <button type="button" phx-click="confirm_return_stock" class="px-2 py-0.5 rounded-lg bg-rose-600 hover:bg-rose-500 text-white font-bold">
                  <%= gettext("Yes") %>
                </button>
                <button type="button" phx-click="cancel_return_stock" class="px-2 py-0.5 rounded-lg bg-slate-800 text-slate-300">
                  <%= gettext("No") %>
                </button>
              </div>
            <% else %>
              <button
                id="showcase-return-stock-btn"
                type="button"
                phx-click="arm_return_stock"
                class="px-3 py-1.5 rounded-xl bg-slate-900 hover:bg-rose-950/60 text-slate-300 hover:text-rose-200 border border-slate-700 hover:border-rose-700/70 font-semibold transition"
              >
                ↩ <%= gettext("Stock Reachy OS") %>
              </button>
            <% end %>
          </div>
        </div>
      </header>

      <main class="flex-1 max-w-7xl w-full mx-auto px-4 sm:px-6 py-4 space-y-4">
        <%!-- Active Voice Stack & Hugging Face Sign-In Strip --%>
        <section id="showcase-hf-bar" class="rounded-2xl bg-slate-900/90 border border-slate-800 px-4 py-3">
          <%= if @hud.realtime? do %>
            <div class="flex flex-wrap items-center justify-between gap-3">
              <div class="flex flex-wrap items-center gap-2.5 text-xs">
                <span class={[
                  "inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full font-bold border",
                  realtime_status_badge_class(@rt_status)
                ]}>
                  <%= @hud.badge %> · <%= @hud.status_label %>
                </span>
                <span class="text-slate-300 font-mono text-[11px]">
                  <%= @hud.model %> · <%= @hud.voice %> · PCM16 <%= @hud.sample_rate_khz %> kHz
                  <%= if @hud.ttfa_ms, do: " · TTFA #{fmt_ms(@hud.ttfa_ms)}", else: "" %>
                </span>
              </div>
              <div class="flex flex-wrap items-center gap-1.5 text-xs">
                <button
                  type="button"
                  phx-click="toggle_hands_free"
                  class={[
                    "px-2.5 py-1 rounded-lg font-bold transition",
                    if(@rt_status.connected?,
                      do: "bg-rose-950 hover:bg-rose-900 text-rose-200 border border-rose-700/70",
                      else: "bg-sky-500 hover:bg-sky-400 text-slate-950")
                  ]}
                >
                  <%= if @rt_status.connected?, do: "⏹ Disconnect WS", else: "⚡ Connect WS" %>
                </button>
                <button
                  id="showcase-test-voice-btn"
                  type="button"
                  phx-click="test_voice"
                  disabled={@thinking}
                  class="px-2.5 py-1 rounded-lg bg-emerald-600 hover:bg-emerald-500 disabled:opacity-50 text-white font-bold transition"
                >
                  🔊 <%= gettext("Test Voice") %>
                </button>
              </div>
            </div>
          <% else %>
            <%= if @hf_auth.authenticated do %>
              <div class="flex flex-wrap items-center justify-between gap-3">
                <div class="flex flex-wrap items-center gap-2.5 text-xs">
                  <span class="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full bg-emerald-950 text-emerald-300 border border-emerald-700/70 font-bold">
                    🤗 @<%= @hf_auth.username %>
                  </span>
                  <span class="text-slate-400 font-mono text-[11px]">
                    <%= short_model(@hud.stt_model) %> · <%= short_model(@hud.brain_model) %> · <%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)
                  </span>
                  <button
                    :if={not @hf_stack.active}
                    type="button"
                    phx-click="activate_hf_cloud"
                    class="px-2.5 py-1 rounded-lg bg-amber-500 hover:bg-amber-400 text-slate-950 font-bold"
                  >
                    <%= gettext("Activate Full HF Cloud") %>
                  </button>
                </div>

                <div class="flex flex-wrap items-center gap-1.5 text-xs">
                  <button type="button" phx-click="select_voice_preset" phx-value-preset="qwen3_aiden"
                    class={["px-2.5 py-1 rounded-lg font-semibold border transition",
                      if(String.contains?(@hf_stack.tts_model, "Qwen3") and String.downcase(@hf_stack.tts_voice) == "aiden",
                        do: "bg-sky-950 text-sky-200 border-sky-600",
                        else: "bg-slate-950 text-slate-400 border-slate-800 hover:text-white")]}>
                    Qwen3 Aiden
                  </button>
                  <button type="button" phx-click="select_voice_preset" phx-value-preset="qwen3_serena"
                    class={["px-2.5 py-1 rounded-lg font-semibold border transition",
                      if(String.contains?(@hf_stack.tts_model, "Qwen3") and String.downcase(@hf_stack.tts_voice) == "serena",
                        do: "bg-sky-950 text-sky-200 border-sky-600",
                        else: "bg-slate-950 text-slate-400 border-slate-800 hover:text-white")]}>
                    Qwen3 Serena
                  </button>
                  <button type="button" phx-click="select_voice_preset" phx-value-preset="kokoro_fast"
                    class={["px-2.5 py-1 rounded-lg font-semibold border transition",
                      if(String.contains?(String.downcase(@hf_stack.tts_model), "kokoro"),
                        do: "bg-emerald-950 text-emerald-200 border-emerald-600",
                        else: "bg-slate-950 text-slate-400 border-slate-800 hover:text-white")]}>
                    ⚡ Kokoro Fast
                  </button>
                  <button
                    id="showcase-test-voice-btn"
                    type="button"
                    phx-click="test_voice"
                    disabled={@thinking}
                    class="px-2.5 py-1 rounded-lg bg-emerald-600 hover:bg-emerald-500 disabled:opacity-50 text-white font-bold transition"
                  >
                    🔊 <%= gettext("Test Voice") %>
                  </button>
                  <button type="button" phx-click="sign_out_hf" class="px-2 py-1 text-slate-500 hover:text-rose-300 transition">
                    <%= gettext("Sign out") %>
                  </button>
                </div>
              </div>
            <% else %>
              <div class="flex flex-wrap items-center justify-between gap-3">
                <div>
                  <p class="text-sm font-bold text-white">
                    🤗 <%= gettext("Sign in with Hugging Face to start talking (Zero Mac Required)") %>
                  </p>
                  <p class="text-xs text-slate-400 mt-0.5">
                    <%= gettext("Runs %{stt} · %{brain} · %{tts} directly from your Reachy Mini.",
                      stt: short_model(@hud.stt_model),
                      brain: short_model(@hud.brain_model),
                      tts: short_model(@hud.tts_model)
                    ) %>
                  </p>
                </div>
              <%= if @hf_auth.device_login do %>
                <div class="w-full sm:w-auto space-y-2">
                  <div class="flex flex-wrap items-center gap-2">
                    <code
                      id="showcase-hf-code"
                      onclick="window.oiraCopyText && window.oiraCopyText(this.innerText.trim())"
                      title="Tap to copy code"
                      class="px-3.5 py-2 rounded-xl bg-slate-950 border-2 border-amber-400/80 text-amber-300 font-mono font-black tracking-widest text-base select-all cursor-pointer"
                    >
                      <%= @hf_auth.device_login.user_code %>
                    </code>
                    <button
                      id="showcase-hf-copy-btn"
                      type="button"
                      phx-hook="CopyToClipboard"
                      data-copy-target="#showcase-hf-code"
                      class="px-3 py-2 rounded-xl bg-slate-800 hover:bg-slate-700 border border-amber-500/50 text-amber-200 font-bold text-xs transition"
                    >
                      📋 <span data-copy-label><%= gettext("Copy Code") %></span>
                    </button>
                    <a
                      id="showcase-hf-open-link"
                      href={@hf_auth.device_login.verification_uri_complete || @hf_auth.device_login.verification_uri}
                      target="_blank"
                      rel="noopener noreferrer"
                      onclick={"window.oiraCopyText && window.oiraCopyText('#{@hf_auth.device_login.user_code}')"}
                      class="px-3.5 py-2 rounded-xl bg-amber-400 hover:bg-amber-300 text-slate-950 font-extrabold text-xs transition"
                    >
                      <%= gettext("Open Hugging Face") %> ↗
                    </a>
                    <button type="button" phx-click="cancel_hf_device_login" class="text-xs text-slate-400 hover:text-white px-1">
                      <%= gettext("Cancel") %>
                    </button>
                  </div>
                  <p class="text-[11px] text-amber-200/85">
                    <%= gettext("1. Copy code → 2. Authorize on Hugging Face → 3. Come back here (connects automatically).") %>
                    <span class="text-slate-400"> · <%= gettext("Return:") %> <code class="text-emerald-300">http://reachy-mini.local:6767</code></span>
                  </p>
                </div>
              <% else %>
                <div class="flex flex-wrap items-center gap-2">
                  <button
                    id="showcase-hf-signin-btn"
                    type="button"
                    phx-click="start_hf_oauth"
                    class="px-4 py-2 rounded-xl bg-amber-400 hover:bg-amber-300 text-slate-950 font-extrabold text-xs shadow-lg shadow-amber-950/40 transition"
                  >
                    🤗 <%= gettext("Sign in with Hugging Face") %>
                  </button>
                  <button
                    id="showcase-hf-device-fallback-btn"
                    type="button"
                    phx-click="start_hf_device_login"
                    title="Use 8-character code if reachy-mini.local is blocked on your network"
                    class="px-2.5 py-2 rounded-xl bg-slate-800 hover:bg-slate-700 text-slate-300 border border-slate-700 font-semibold text-[11px] transition"
                  >
                    <%= gettext("8-char code") %>
                  </button>
                </div>
              <% end %>
            </div>
          <% end %>
          <% end %>
        </section>

        <%!-- Optional Slide-Down MCP Tool Spaces Drawer --%>
        <section :if={@mcp_drawer_open} id="showcase-mcp-drawer" class="rounded-2xl bg-slate-900 border border-sky-800/70 p-4 space-y-3">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div>
              <h2 class="text-sm font-bold text-white">🔌 <%= gettext("Hugging Face MCP Tool Spaces") %></h2>
              <p class="text-xs text-slate-400">
                <%= gettext("Compatible with Pollen Robotics' official Reachy Mini MCP Spaces. Enabled tools are called live by Gemma 4 without blocking motion or video.") %>
              </p>
            </div>
            <button type="button" phx-click="toggle_mcp_drawer" class="text-xs text-slate-400 hover:text-white">
              ✕ <%= gettext("Close") %>
            </button>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-2 gap-2.5">
            <div :for={space <- @tool_spaces} class="rounded-xl bg-slate-950 border border-slate-800 p-3 flex items-center justify-between gap-3">
              <div class="min-w-0">
                <p class="text-xs font-bold text-white truncate"><%= space.label %></p>
                <p class="text-[11px] font-mono text-slate-400 truncate"><%= space.id %></p>
                <p :if={space.tool_count > 0} class="text-[10px] text-emerald-400 mt-0.5">
                  ✓ <%= space.tool_count %> <%= gettext("MCP tool(s) ready") %>
                </p>
              </div>
              <div class="flex items-center gap-1.5 shrink-0">
                <button
                  type="button"
                  phx-click="toggle_tool_space"
                  phx-value-id={space.id}
                  phx-value-enabled={to_string(!space.enabled)}
                  class={[
                    "px-2.5 py-1 rounded-lg text-xs font-bold border transition",
                    if(space.enabled,
                      do: "bg-emerald-600 text-white border-emerald-500",
                      else: "bg-slate-900 text-slate-300 border-slate-700 hover:border-slate-500")
                  ]}
                >
                  <%= if space.enabled, do: gettext("ON"), else: gettext("OFF") %>
                </button>
                <button
                  :if={not space.builtin}
                  type="button"
                  phx-click="remove_tool_space"
                  phx-value-id={space.id}
                  class="px-2 py-1 rounded-lg text-xs text-slate-500 hover:text-rose-400"
                >
                  ✕
                </button>
              </div>
            </div>
          </div>

          <form id="showcase-mcp-add-form" phx-submit="add_tool_space" class="flex flex-wrap gap-2 pt-1">
            <input
              type="text"
              name="space_id"
              value={@new_space_id}
              placeholder="owner/my-reachy-mcp-tool"
              class="flex-1 min-w-[220px] rounded-xl bg-slate-950 border border-slate-700 px-3 py-1.5 text-xs text-white placeholder-slate-500 focus:outline-none focus:border-sky-500"
            />
            <button type="submit" class="px-3.5 py-1.5 rounded-xl bg-sky-600 hover:bg-sky-500 text-white text-xs font-bold">
              + <%= gettext("Add HF MCP Space") %>
            </button>
          </form>
        </section>

        <%!-- Inline Notice / Error Banner --%>
        <div :if={@notice} class="rounded-xl bg-emerald-950/60 border border-emerald-800/70 px-3.5 py-2 text-xs text-emerald-200">
          <%= @notice %>
        </div>
        <div :if={@error} class="rounded-xl bg-rose-950/60 border border-rose-800/70 px-3.5 py-2 text-xs text-rose-200">
          <%= @error %>
        </div>

        <%!-- Center Stage: 30 fps Live Eyes + Conversation | Interactive Look & Motion --%>
        <div class="grid grid-cols-1 lg:grid-cols-12 gap-5 items-start">
          <%!-- LEFT (7 cols): Live 30 fps WebRTC Video + Live Chat --%>
          <div class="lg:col-span-7 space-y-4">
            <section
              id="showcase-camera-stage"
              class={[
                "overflow-hidden transition-all",
                if(@fullscreen_hud,
                  do: "fixed inset-0 z-50 bg-black flex flex-col",
                  else: "rounded-3xl bg-slate-900 border border-slate-800 shadow-xl shadow-black/25")
              ]}
            >
              <div
                :if={not @fullscreen_hud}
                class="px-4 py-2.5 border-b border-slate-800 flex items-center justify-between gap-2"
              >
                <div class="flex items-center gap-2 text-xs font-bold text-white">
                  <span>👁️ <%= gettext("Live Eyes") %></span>
                  <span class={[
                    "px-2 py-0.5 rounded-full text-[10px] font-mono",
                    if(@stream_status == :streaming,
                      do: "bg-emerald-950 text-emerald-300 border border-emerald-700/70",
                      else: "bg-slate-950 text-slate-400 border border-slate-800")
                  ]}>
                    <%= if @stream_status == :streaming, do: "30 fps WebRTC LIVE", else: "WebRTC Ready" %>
                  </span>
                </div>
                <div class="flex items-center gap-2 text-xs">
                  <button
                    type="button"
                    phx-click="toggle_fullscreen_hud"
                    class="px-2.5 py-1 rounded-xl bg-indigo-950/90 hover:bg-indigo-900 text-indigo-200 border border-indigo-700/70 font-semibold"
                  >
                    ⛶ HUD
                  </button>
                  <%= if @stream_status == :streaming do %>
                    <button id="showcase-stop-eyes-btn" type="button" phx-click="stop_stream" class="px-3 py-1 rounded-xl bg-rose-600 hover:bg-rose-500 text-white font-bold">
                      ⏹ <%= gettext("Stop Eyes") %>
                    </button>
                  <% else %>
                    <button id="showcase-start-eyes-btn" type="button" phx-click="start_stream" class="px-3.5 py-1 rounded-xl bg-emerald-600 hover:bg-emerald-500 text-white font-bold">
                      ▶ <%= gettext("Start Live Eyes") %>
                    </button>
                  <% end %>
                </div>
              </div>

              <div class={[
                "relative bg-black flex items-center justify-center overflow-hidden",
                if(@fullscreen_hud, do: "flex-1 w-full h-full", else: "h-[300px] sm:h-[360px]")
              ]}>
                <%= if @stream_status == :streaming do %>
                  <div class="w-full h-full flex items-center justify-center">
                    <Player.live_render
                      socket={@socket}
                      player_id="showcase-eyes-player"
                      class={if(@fullscreen_hud, do: "w-full h-full object-contain", else: "max-w-full max-h-full object-contain")}
                    />
                  </div>
                <% else %>
                  <div class="text-center px-6 space-y-3">
                    <p class="text-sm font-bold text-slate-200">
                      <%= gettext("30 fps Hardware WebRTC Video — Running Alongside 50 Hz Motion & Voice") %>
                    </p>
                    <p class="text-xs text-slate-400 max-w-md mx-auto">
                      <%= gettext("Click Start Live Eyes to stream Pi Cam v3 Wide directly from the BEAM while moving Oira and chatting.") %>
                    </p>
                    <p :if={@stream_error} class="text-xs text-rose-400"><%= @stream_error %></p>
                    <button type="button" phx-click="start_stream" class="px-4 py-2 rounded-xl bg-emerald-600 hover:bg-emerald-500 text-white text-xs font-bold">
                      ▶ <%= gettext("Start Live Eyes") %>
                    </button>
                  </div>
                <% end %>

                <%!-- FULLSCREEN DEMO HUD OVERLAYS (Zero Video Interruption) --%>
                <div :if={@fullscreen_hud} class="pointer-events-none absolute inset-0 flex flex-col justify-between p-4 sm:p-6">
                  <%!-- Top Row: Brand & Live Models + Per-Stage Latency HUD --%>
                  <div class="flex flex-wrap items-start justify-between gap-3">
                    <div class="pointer-events-auto flex flex-wrap items-center gap-2 rounded-2xl bg-slate-950/75 backdrop-blur-md border border-white/15 px-3.5 py-2 shadow-2xl">
                      <span class="inline-flex h-6 w-6 items-center justify-center rounded-lg bg-gradient-to-br from-emerald-400 to-sky-400 text-slate-950 font-black text-xs">
                        O
                      </span>
                      <span class="text-xs font-extrabold text-white tracking-tight">Oira Live</span>
                      <span class={[
                        "px-2 py-0.5 rounded-full text-[10px] font-bold border",
                        if(@armed, do: "bg-emerald-950/90 text-emerald-300 border-emerald-600/70", else: "bg-slate-900 text-slate-400 border-slate-700")
                      ]}>
                        <%= if @armed, do: gettext("Awake"), else: gettext("Resting") %>
                      </span>
                      <span class="px-2 py-0.5 rounded-full text-[10px] font-mono bg-sky-950/80 text-sky-200 border border-sky-700/60">
                        <%= voice_phase_label(@voice_phase, @armed) %>
                      </span>
                      <span class="px-2 py-0.5 rounded-full text-[10px] font-mono bg-emerald-950/90 text-emerald-300 border border-emerald-700/60">
                        0 Python · 50 Hz IK <%= @probe.p50_tick_ms %>ms (p99 <%= @probe.p99_tick_ms %>ms)
                      </span>
                    </div>

                    <%!-- Top-Right: Active Models & Real Measured Latencies HUD --%>
                    <div
                      id="showcase-hud-telemetry"
                      class="pointer-events-auto rounded-2xl bg-slate-950/80 backdrop-blur-md border border-white/15 px-3.5 py-2.5 text-[11px] font-mono text-slate-200 space-y-1 shadow-2xl min-w-[290px]"
                    >
                      <div class="flex items-center justify-between gap-3 text-[10px] uppercase tracking-wider text-emerald-300 font-bold pb-1 border-b border-white/10">
                        <span>⚡ Live Inference Pipeline · <%= @hud.short_mode %></span>
                        <span>RunQ <%= @probe.scheduler_run_queue %></span>
                      </div>
                      <%= if @hud.realtime? do %>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">⚡ S2S</span>
                          <span class="truncate max-w-[165px] text-white"><%= @hud.model %></span>
                          <span class="text-sky-300 font-bold"><%= @hud.status_label %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🎙️ PCM</span>
                          <span class="truncate max-w-[165px] text-amber-200"><%= @hud.sample_rate_khz %> kHz · <%= @hud.host %></span>
                          <span class="text-amber-300 font-bold"><%= fmt_ms(@hud.ttfa_ms) %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🎭 ONNX</span>
                          <span class="truncate max-w-[165px] text-emerald-300"><%= @hud.gesture_label %></span>
                          <span class="text-emerald-300 font-bold"><%= fmt_ms(@hud.gesture_ms) %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🔊 Voice</span>
                          <span class="truncate max-w-[165px] text-white"><%= @hud.voice %></span>
                          <span class="text-purple-300 font-bold"><%= @hud.turns %> turns</span>
                        </div>
                      <% else %>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🎙️ STT</span>
                          <span class="truncate max-w-[165px] text-white"><%= short_model(@hud.stt_model) %></span>
                          <span class="text-amber-300 font-bold"><%= fmt_ms(@hud.stt_ms) %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🧠 LLM</span>
                          <span class="truncate max-w-[165px] text-white"><%= short_model(@hud.brain_model) %></span>
                          <span class="text-sky-300 font-bold"><%= fmt_ms(@hud.llm_ms) %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🎭 ONNX</span>
                          <span class="truncate max-w-[165px] text-emerald-300"><%= @hud.gesture_label %></span>
                          <span class="text-emerald-300 font-bold"><%= fmt_ms(@hud.gesture_ms) %></span>
                        </div>
                        <div class="flex items-center justify-between gap-3">
                          <span class="text-slate-400">🔊 TTS</span>
                          <span class="truncate max-w-[165px] text-white"><%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)</span>
                          <span class="text-purple-300 font-bold"><%= fmt_ms(@hud.tts_ms) %></span>
                        </div>
                      <% end %>
                    </div>
                  </div>

                  <%!-- Bottom Row: Floating Subtitles & Quick Controls --%>
                  <div class="space-y-2.5 max-w-4xl w-full mx-auto">
                    <div
                      :if={@messages != []}
                      class="rounded-2xl bg-slate-950/80 backdrop-blur-md border border-white/15 px-4 py-2.5 text-xs space-y-1 shadow-2xl"
                    >
                      <p :for={msg <- Enum.take(@messages, -2)} class={if(msg.role == :user, do: "text-sky-200", else: "text-white font-medium")}>
                        <span class="font-bold opacity-75"><%= if msg.role == :user, do: "You:", else: "Oira:" %></span>
                        <%= msg.text %>
                      </p>
                    </div>

                    <div class="pointer-events-auto flex flex-wrap items-center justify-center gap-2 text-xs">
                      <button type="button" phx-click="toggle_wake_sleep" class="px-3 py-1.5 rounded-xl bg-slate-950/85 hover:bg-slate-800 text-white border border-white/15 font-bold">
                        <%= if @armed, do: "🌙 " <> gettext("Sleep"), else: "☀️ " <> gettext("Wake Oira") %>
                      </button>
                      <button type="button" phx-click="look_and_describe" disabled={@thinking} class="px-3 py-1.5 rounded-xl bg-indigo-600/90 hover:bg-indigo-500 disabled:opacity-50 text-white font-bold">
                        📸 <%= gettext("Look") %>
                      </button>
                      <button type="button" phx-click="test_voice" disabled={@thinking} class="px-3 py-1.5 rounded-xl bg-emerald-600/90 hover:bg-emerald-500 disabled:opacity-50 text-white font-bold">
                        🔊 <%= gettext("Test Voice") %>
                      </button>
                      <button type="button" phx-click="play_reaction" phx-value-name="happy" class="px-3 py-1.5 rounded-xl bg-slate-950/85 hover:bg-slate-800 text-white border border-white/15 font-semibold">
                        😊 <%= gettext("Happy") %>
                      </button>
                      <button type="button" phx-click="play_reaction" phx-value-name="wiggle" class="px-3 py-1.5 rounded-xl bg-slate-950/85 hover:bg-slate-800 text-white border border-white/15 font-semibold">
                        📡 <%= gettext("Antennas") %>
                      </button>
                      <button
                        id="showcase-exit-fullscreen-btn"
                        type="button"
                        phx-click="toggle_fullscreen_hud"
                        class="px-3.5 py-1.5 rounded-xl bg-rose-600/90 hover:bg-rose-500 text-white font-bold"
                      >
                        ✕ <%= gettext("Exit HUD") %>
                      </button>
                    </div>
                  </div>
                </div>
              </div>

              <%!-- Compact Live Inference Latency Strip (Normal View — Exact Single Source of Truth) --%>
              <div
                :if={not @fullscreen_hud}
                id="showcase-latency-bar"
                class="px-4 py-2 border-t border-slate-800 bg-slate-950/90 flex flex-wrap items-center justify-between gap-2 text-[11px] font-mono text-slate-300"
              >
                <%= if @hud.realtime? do %>
                  <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                    <span class={["px-1.5 py-0.5 rounded font-bold text-[10px] border", realtime_status_badge_class(@rt_status)]}>
                      <%= @hud.badge %> · <%= @hud.status_label %>
                    </span>
                    <span>⚡ <strong class="text-sky-300"><%= @hud.model %></strong> TTFA <%= fmt_ms(@hud.ttfa_ms) %></span>
                    <span>🎙️ <strong class="text-amber-300"><%= @hud.sample_rate_khz %> kHz</strong></span>
                    <span>🎭 <strong class="text-emerald-300"><%= @hud.gesture_label %></strong> <%= fmt_ms(@hud.gesture_ms) %></span>
                    <span>🔊 <strong class="text-purple-300"><%= @hud.voice %></strong> (<%= @hud.turns %>t)</span>
                  </div>
                  <span class="text-[10px] text-slate-500">Mint.WebSocket + Rust ONNX</span>
                <% else %>
                  <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
                    <span class="px-1.5 py-0.5 rounded bg-emerald-950/80 text-emerald-300 border border-emerald-700/60 font-bold text-[10px]">
                      <%= @hud.badge %>
                    </span>
                    <span>🎙️ <strong class="text-amber-300"><%= short_model(@hud.stt_model) %></strong> <%= fmt_ms(@hud.stt_ms) %></span>
                    <span>🧠 <strong class="text-sky-300"><%= short_model(@hud.brain_model) %></strong> <%= fmt_ms(@hud.llm_ms) %></span>
                    <span>🎭 <strong class="text-emerald-300"><%= @hud.gesture_label %></strong> <%= fmt_ms(@hud.gesture_ms) %></span>
                    <span>🔊 <strong class="text-purple-300"><%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)</strong> <%= fmt_ms(@hud.tts_ms) %></span>
                  </div>
                  <span class="text-[10px] text-slate-500">Rust ONNX + BEAM</span>
                <% end %>
              </div>
            </section>

            <%!-- Live Voice & Text Chat Card --%>
            <section id="showcase-chat" class="rounded-3xl bg-slate-900 border border-slate-800 p-4 space-y-3">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <div class="flex items-center gap-2">
                  <h2 class="text-sm font-bold text-white">💬 <%= gettext("Conversation") %></h2>
                  <span class="inline-flex items-center justify-center min-w-[92px] px-2.5 py-0.5 rounded-full text-[11px] font-semibold bg-slate-950 border border-slate-800 text-sky-300">
                    <%= voice_phase_label(@voice_phase, @armed) %>
                  </span>
                </div>
                <button
                  id="showcase-mic-btn"
                  type="button"
                  phx-click="toggle_hands_free"
                  class={[
                    "px-3 py-1 rounded-xl text-xs font-bold border transition",
                    if(@voice_active,
                      do: "bg-emerald-950 text-emerald-300 border-emerald-700",
                      else: "bg-slate-950 text-slate-300 border-slate-700 hover:text-white")
                  ]}
                >
                  <%= if @rt_config.realtime_mode? do %>
                    <%= if @rt_status.connected?, do: "⚡ " <> gettext("Realtime WS LIVE"), else: "⚡ " <> gettext("Connect Realtime WS") %>
                  <% else %>
                    🎙️ <%= if @voice_active, do: gettext("Hands-Free ON"), else: gettext("Hands-Free OFF") %>
                  <% end %>
                </button>
              </div>

              <div class="space-y-2.5 max-h-[240px] overflow-y-auto pr-1">
                <div :if={@messages == []} class="rounded-2xl bg-slate-950/70 border border-dashed border-slate-800 p-4 text-center text-xs text-slate-400">
                  <%= gettext("Speak directly to Reachy Mini (when awake), type below, or click Look & Describe.") %>
                </div>

                <div
                  :for={msg <- @messages}
                  class={[
                    "rounded-2xl px-3.5 py-2.5 text-xs space-y-1.5",
                    if(msg.role == :user,
                      do: "bg-sky-950/60 border border-sky-800/50 ml-8 text-sky-100",
                      else: "bg-slate-950 border border-slate-800 mr-8 text-slate-100")
                  ]}
                >
                  <p class="leading-relaxed whitespace-pre-wrap"><%= msg.text %></p>
                  <img :if={msg.snapshot_url} src={msg.snapshot_url} alt="Camera view" class="rounded-xl max-h-40 border border-slate-800" />
                  <div :if={msg.tools != [] or Map.get(msg, :meta)} class="flex flex-wrap items-center gap-1.5 pt-0.5">
                    <span :for={t <- msg.tools} class="px-2 py-0.5 rounded-full bg-indigo-950 text-indigo-300 border border-indigo-800/70 font-mono text-[10px]">
                      🔌 <%= t %>
                    </span>
                    <span :if={Map.get(msg, :meta)} class="text-[10px] font-mono text-slate-500">
                      <%= msg.meta %>
                    </span>
                  </div>
                </div>
              </div>

              <form id="showcase-chat-form" phx-submit="send_chat" class="flex gap-2">
                <input
                  id="showcase-chat-input"
                  type="text"
                  name="text"
                  value={@chat_input}
                  placeholder={gettext("Ask Oira anything (or test an enabled MCP tool)…")}
                  class="flex-1 rounded-xl bg-slate-950 border border-slate-700 px-3.5 py-2 text-xs text-white placeholder-slate-500 focus:outline-none focus:border-emerald-500"
                />
                <button
                  type="button"
                  phx-click="look_and_describe"
                  disabled={@thinking}
                  title={gettext("Capture camera frame & describe with Gemma 4 Vision")}
                  class="px-3 py-2 rounded-xl bg-indigo-600 hover:bg-indigo-500 disabled:opacity-50 text-white text-xs font-bold shrink-0"
                >
                  📸 <%= gettext("Look") %>
                </button>
                <button
                  type="submit"
                  disabled={@thinking}
                  class="px-4 py-2 rounded-xl bg-emerald-600 hover:bg-emerald-500 disabled:opacity-50 text-white text-xs font-bold shrink-0"
                >
                  <%= if @thinking, do: "…", else: gettext("Send") %>
                </button>
              </form>
            </section>
          </div>

          <%!-- RIGHT (5 cols): Simple Interactive World & Motion Pad --%>
          <div class="lg:col-span-5 space-y-4">
            <section id="showcase-motion-pad" class="rounded-3xl bg-slate-900 border border-slate-800 p-4 space-y-4">
              <div class="flex items-center justify-between">
                <div>
                  <h2 class="text-sm font-bold text-white">🧭 <%= gettext("Look & Move Live") %></h2>
                  <p class="text-[11px] text-slate-400">
                    <%= gettext("Move Oira while video & voice run — zero jitter.") %>
                  </p>
                </div>
                <span class="font-mono text-[11px] text-slate-400">
                  yaw <%= @head_yaw_deg %>° · pitch <%= @head_pitch_deg %>°
                </span>
              </div>

              <div class="grid grid-cols-3 gap-2">
                <button type="button" phx-click="look_direction" phx-value-yaw="28" phx-value-pitch="-16" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↖ <%= gettext("Up-Left") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="0" phx-value-pitch="-18" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↑ <%= gettext("Up") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-28" phx-value-pitch="-16" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↗ <%= gettext("Up-Right") %></button>

                <button type="button" phx-click="look_direction" phx-value-yaw="32" phx-value-pitch="0" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">← <%= gettext("Left") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="0" phx-value-pitch="0" class="py-3 rounded-2xl bg-sky-950/70 hover:bg-sky-900/70 border border-sky-700/70 text-sky-200 text-xs font-bold">◎ <%= gettext("Center") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-32" phx-value-pitch="0" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold"><%= gettext("Right") %> →</button>

                <button type="button" phx-click="look_direction" phx-value-yaw="24" phx-value-pitch="18" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↙ <%= gettext("Down-Left") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="0" phx-value-pitch="20" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↓ <%= gettext("Down") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-24" phx-value-pitch="18" class="py-3 rounded-2xl bg-slate-950 hover:bg-slate-800 border border-slate-800 text-xs font-semibold">↘ <%= gettext("Down-Right") %></button>
              </div>

              <div class="pt-1 space-y-2">
                <p class="text-[11px] font-semibold uppercase tracking-wider text-slate-400">
                  <%= gettext("Expressive Reactions") %>
                </p>
                <div class="grid grid-cols-2 gap-2 text-xs">
                  <button type="button" phx-click="play_reaction" phx-value-name="happy" class="py-2.5 px-3 rounded-xl bg-slate-950 hover:bg-slate-800 border border-slate-800 font-semibold">😊 <%= gettext("Happy") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="curious" class="py-2.5 px-3 rounded-xl bg-slate-950 hover:bg-slate-800 border border-slate-800 font-semibold">🤔 <%= gettext("Curious") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="nod" class="py-2.5 px-3 rounded-xl bg-slate-950 hover:bg-slate-800 border border-slate-800 font-semibold">👍 <%= gettext("Nod") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="wiggle" class="py-2.5 px-3 rounded-xl bg-slate-950 hover:bg-slate-800 border border-slate-800 font-semibold">📡 <%= gettext("Antennas") %></button>
                </div>
              </div>

              <button
                id="showcase-look-describe-btn"
                type="button"
                phx-click="look_and_describe"
                disabled={@thinking}
                class="w-full py-2.5 rounded-2xl bg-indigo-600 hover:bg-indigo-500 disabled:opacity-50 text-white text-xs font-bold shadow-lg shadow-indigo-950/40 transition"
              >
                📸 <%= if @rt_status.connected?,
                  do: gettext("Look Through Eyes & Describe (Realtime Vision)"),
                  else: gettext("Look Through Eyes & Describe (%{model})", model: short_model(@hf_stack.brain_model)) %>
              </button>
            </section>

            <%!-- Multi-Mode Voice Stack Card (HF Cloud / OpenAI Realtime / Custom Realtime WS) --%>
            <section id="showcase-voice-stack-card" class="rounded-3xl bg-slate-900 border border-slate-800 p-4 space-y-3">
              <div class="flex items-center justify-between gap-2">
                <h3 class="text-xs font-bold text-white">🎙️ <%= gettext("Voice & Realtime Engine") %></h3>
                <span :if={@rt_status.connected?} class="px-2 py-0.5 rounded-full bg-emerald-950 text-emerald-300 border border-emerald-700/70 text-[10px] font-mono font-bold">
                  ⚡ WS LIVE<%= if @rt_status.last_ttfa_ms, do: " · #{@rt_status.last_ttfa_ms}ms", else: "" %>
                </span>
                <span :if={not @rt_status.connected?} class="text-[10px] font-mono text-slate-400">
                  <%= if @rt_config.mode == :hf_router, do: "router.huggingface.co", else: to_string(@rt_status.status) %>
                </span>
              </div>

              <%!-- 3-Mode Selector --%>
              <div class="grid grid-cols-3 gap-1 p-1 rounded-xl bg-slate-950 border border-slate-800 text-[11px] font-bold">
                <button
                  id="voice-mode-hf-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="hf_router"
                  class={["py-1.5 px-2 rounded-lg transition",
                    if(@rt_config.mode == :hf_router, do: "bg-emerald-600 text-white", else: "text-slate-400 hover:text-white")]}
                >
                  🤗 HF Free
                </button>
                <button
                  id="voice-mode-openai-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="openai_realtime"
                  class={["py-1.5 px-2 rounded-lg transition",
                    if(@rt_config.mode == :openai_realtime, do: "bg-sky-600 text-white", else: "text-slate-400 hover:text-white")]}
                >
                  ⚡ OpenAI WS
                </button>
                <button
                  id="voice-mode-custom-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="custom_realtime"
                  class={["py-1.5 px-2 rounded-lg transition",
                    if(@rt_config.mode == :custom_realtime, do: "bg-indigo-600 text-white", else: "text-slate-400 hover:text-white")]}
                >
                  🔌 Custom WS
                </button>
              </div>

              <%= case @rt_config.mode do %>
                <% :hf_router -> %>
                  <form id="showcase-stt-form" phx-change="select_stt_model" class="space-y-1.5">
                    <label class="text-[11px] text-slate-400 block"><%= gettext("Speech-to-Text (STT)") %></label>
                    <select name="stt_model" class="w-full rounded-xl bg-slate-950 border border-slate-700 px-3 py-1.5 text-xs text-white">
                      <option
                        :for={m <- Oira.Voice.STT.HuggingFace.recommended_models()}
                        value={m.id}
                        selected={@hf_stack.stt_model == m.id}
                      >
                        <%= m.label %>
                      </option>
                    </select>
                  </form>

                <% :openai_realtime -> %>
                  <form id="showcase-openai-rt-form" phx-submit="save_realtime_config" class="space-y-2 text-xs">
                    <input type="hidden" name="mode" value="openai_realtime" />
                    <input type="hidden" name="connect" value="true" />
                    <div>
                      <label class="text-[11px] text-slate-400 block mb-1">Realtime Endpoint URL</label>
                      <input type="text" name="openai_url" value={@rt_config.openai_url}
                        class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-[11px] font-mono text-slate-200" />
                    </div>
                    <div>
                      <label class="text-[11px] text-slate-400 block mb-1">
                        OpenAI API Key (0600 local)
                        <span :if={@rt_config.openai_key_configured} class="text-emerald-400 font-mono ml-1">
                          ✓ <%= @rt_config.openai_key_preview %>
                        </span>
                      </label>
                      <input type="password" name="openai_api_key" placeholder={if(@rt_config.openai_key_configured, do: "Leave blank to keep saved key", else: "sk-...")}
                        autocomplete="off"
                        class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-xs font-mono text-white" />
                    </div>
                    <div>
                      <label class="text-[11px] text-slate-400 block mb-1">Voice (24 kHz S2S)</label>
                      <select name="openai_voice" class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-xs text-white">
                        <option :for={v <- RealtimeConfig.voices_for_mode(:openai_realtime)} value={v} selected={@rt_config.openai_voice == v}>
                          <%= v %>
                        </option>
                      </select>
                    </div>
                    <div class="flex gap-2 pt-1">
                      <button type="submit" class="flex-1 py-2 px-3 rounded-xl bg-sky-500 hover:bg-sky-400 text-slate-950 font-extrabold text-xs transition">
                        <%= if @rt_status.connected?, do: "↻ Reconnect OpenAI WS", else: "⚡ Connect OpenAI Realtime" %>
                      </button>
                      <button :if={@rt_status.connected?} type="button" phx-click="disconnect_realtime"
                        class="py-2 px-3 rounded-xl bg-slate-800 hover:bg-rose-950 text-slate-300 hover:text-rose-200 border border-slate-700 font-bold text-xs">
                        Stop
                      </button>
                    </div>
                  </form>

                <% :custom_realtime -> %>
                  <form id="showcase-custom-rt-form" phx-submit="save_realtime_config" class="space-y-2 text-xs">
                    <input type="hidden" name="mode" value="custom_realtime" />
                    <input type="hidden" name="connect" value="true" />
                    <div>
                      <label class="text-[11px] text-slate-400 block mb-1">OpenAI-Compatible WS or Session URL</label>
                      <input type="text" name="custom_url" value={@rt_config.custom_url}
                        placeholder="ws://192.168.1.x:8765/v1/realtime or https://.../session"
                        class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-[11px] font-mono text-slate-200" />
                    </div>
                    <div class="grid grid-cols-2 gap-2">
                      <div>
                        <label class="text-[11px] text-slate-400 block mb-1">Sample Rate</label>
                        <select name="custom_sample_rate" class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2 py-1.5 text-xs text-white">
                          <option value="16000" selected={@rt_config.custom_sample_rate == 16_000}>16 kHz (HF Native)</option>
                          <option value="24000" selected={@rt_config.custom_sample_rate == 24_000}>24 kHz (OpenAI)</option>
                        </select>
                      </div>
                      <div>
                        <label class="text-[11px] text-slate-400 block mb-1">Voice</label>
                        <input type="text" name="custom_voice" value={@rt_config.custom_voice}
                          class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-xs text-white" />
                      </div>
                    </div>
                    <div>
                      <label class="text-[11px] text-slate-400 block mb-1">
                        Optional Bearer Token (blank = uses HF OAuth)
                        <span :if={@rt_config.custom_key_configured} class="text-emerald-400 font-mono ml-1">
                          ✓ <%= @rt_config.custom_key_preview %>
                        </span>
                      </label>
                      <input type="password" name="custom_api_key" placeholder="Optional API key" autocomplete="off"
                        class="w-full rounded-xl bg-slate-950 border border-slate-700 px-2.5 py-1.5 text-xs font-mono text-white" />
                    </div>
                    <div class="flex gap-2 pt-1">
                      <button type="submit" class="flex-1 py-2 px-3 rounded-xl bg-indigo-500 hover:bg-indigo-400 text-white font-extrabold text-xs transition">
                        <%= if @rt_status.connected?, do: "↻ Reconnect Custom WS", else: "🔌 Connect Custom Realtime" %>
                      </button>
                      <button :if={@rt_status.connected?} type="button" phx-click="disconnect_realtime"
                        class="py-2 px-3 rounded-xl bg-slate-800 hover:bg-rose-950 text-slate-300 hover:text-rose-200 border border-slate-700 font-bold text-xs">
                        Stop
                      </button>
                    </div>
                  </form>
              <% end %>

              <p :if={@rt_status.last_error} class="text-[11px] text-rose-300 font-mono break-all">
                <%= @rt_status.last_error %>
              </p>
              <p class="text-[11px] text-slate-500 leading-relaxed">
                <%= gettext("Touch Reachy's antennas to wake, say 'go to sleep' to rest, or switch back to Stock Reachy Mini OS anytime.") %>
              </p>
            </section>
          </div>
        </div>
      </main>

      <%!-- Bottom Real-Time BEAM Non-Blocking Concurrency Proof Strip --%>
      <footer id="showcase-beam-proof" class="border-t border-slate-800/90 bg-slate-900/90 px-4 sm:px-6 py-2.5">
        <div class="max-w-7xl mx-auto flex flex-wrap items-center justify-between gap-2 text-[11px] font-mono">
          <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-slate-300">
            <span class={[
              "px-2 py-0.5 rounded-full font-bold border",
              if(@probe.non_blocking_ok,
                do: "bg-emerald-950 text-emerald-300 border-emerald-700/70",
                else: "bg-amber-950 text-amber-300 border-amber-700/70")
            ]}>
              ⚡ BEAM <%= if @probe.non_blocking_ok, do: "NON-BLOCKING OK", else: "BUSY" %>
            </span>
            <span>50 Hz IK: <strong class="text-white"><%= @probe.p50_tick_ms %> ms</strong> (p99 <%= @probe.p99_tick_ms %> ms)</span>
            <span>Gestures: <strong class="text-sky-300"><%= @probe.gesture_engine %></strong></span>
            <span>Python on CM4: <strong class="text-emerald-300"><%= if @probe.zero_python_on_robot, do: "0", else: "1+" %></strong></span>
            <span>Run Queue: <strong class="text-white"><%= @probe.scheduler_run_queue %></strong> (<%= @probe.schedulers_online %> cores · <%= @probe.beam_processes %> procs)</span>
          </div>
          <span class="text-slate-500">Oira BEAM OS v0.2.0 · Apache-2.0</span>
        </div>
      </footer>
    </div>
    """
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  defp run_showcase_turn(prompt, snap, lang, hf_stack) do
    sys =
      if lang == "es" do
        "Eres Oira, un simpático robot compañero Reachy Mini corriendo en tiempo real sobre BEAM y Rust. Responde de forma cálida, natural y breve (1–3 frases) lista para leerse en voz alta. Nunca escribas acotaciones, asteriscos ni narración de acciones (*sonríe*, [feliz]); tu cuerpo físico expresa tus emociones automáticamente."
      else
        "You are Oira, a warm, curious Reachy Mini robot companion running real-time on BEAM and Rust. Reply naturally and concisely (1–3 short sentences) suitable for speaking aloud. Never output stage directions, asterisks, brackets, or action narration (*claps*, *smiles*); your physical robot body expresses your emotions automatically."
      end

    # Run Pollen's trained Rust ONNX reaction gesture policy immediately while Gemma 4 thinks
    {:ok, react_pred} = GesturePolicy.predict(prompt, :react)
    _ = play_trained_emotion(react_pred.move, 2.5)

    user_msg =
      case snap do
        %{image_base64: b64, mime: mime} when is_binary(b64) and b64 != "" ->
          %{role: :user, content: prompt, image_base64: b64, image_mime: mime}

        _ ->
          %{role: :user, content: prompt}
      end

    with {:ok, resp} <-
           Brain.reply(
             [%{role: :system, content: sys}, user_msg],
             adapter: HFBrain,
             model: hf_stack.brain_model,
             language: lang,
             max_tokens: 180,
             timeout_ms: 35_000
           ) do
      clean_text = RobotConversationLoop.sanitize_for_speech(resp.text)
      tools_used = Map.get(resp.usage || %{}, "tools_used", [])
      snap_url = snap && snap[:url]

      # Run Pollen's trained Rust ONNX speech emotion policy on Oira's reply
      {:ok, say_pred} = GesturePolicy.predict(clean_text, :say)
      _ = play_trained_emotion(say_pred.move, 3.0)
      gesture_ms = round((react_pred[:latency_ms] || 0) + (say_pred[:latency_ms] || 0))

      {tts_ms, used_voice} =
        case TTS.synthesize(clean_text,
               adapter: HFTTS,
               model: hf_stack.tts_model,
               voice: hf_stack.tts_voice,
               language: lang,
               timeout_ms: 30_000
             ) do
          {:ok, audio} ->
            _ = Sound.play_wav_binary(audio.audio)
            {audio.duration_ms, audio.voice}

          _ ->
            {nil, hf_stack.tts_voice}
        end

      TurnTelemetry.record_turn(%{
        stt_ms: nil,
        ttft_ms: resp.latency_ms,
        ttfa_ms: if(tts_ms, do: resp.latency_ms + tts_ms, else: resp.latency_ms),
        llm_ms: resp.latency_ms,
        tts_ms: tts_ms,
        gesture_ms: gesture_ms,
        language: lang,
        vision: not is_nil(snap),
        brain_adapter: "Oira.Brain.HuggingFace",
        model: resp.model || hf_stack.brain_model,
        stt_model: hf_stack.stt_model,
        tts_model: hf_stack.tts_model,
        tts_voice: used_voice,
        react_gesture: react_pred.move,
        react_confidence: react_pred.confidence,
        say_gesture: say_pred.move,
        say_confidence: say_pred.confidence,
        gesture_source: Atom.to_string(say_pred.source)
      })

      gesture_tag = if say_pred.move, do: " · 🎭 #{say_pred.move} (#{gesture_ms}ms)", else: ""

      meta =
        if tts_ms,
          do: "#{short_model(resp.model)} #{resp.latency_ms} ms#{gesture_tag} · #{used_voice} #{tts_ms} ms",
          else: "#{short_model(resp.model)} #{resp.latency_ms} ms#{gesture_tag}"

      {:ok, clean_text, snap_url, tools_used, meta}
    end
  end

  defp play_trained_emotion(name, max_dur_s) when is_binary(name) and name != "" do
    if safe_armed?() and Process.whereis(Manager) != nil do
      case EmotionCatalog.load_move(name, max_duration_s: max_dur_s) do
        {:ok, move} ->
          Manager.play_move(move)
          true

        _ ->
          false
      end
    else
      false
    end
  end

  defp play_trained_emotion(_, _), do: false

  @doc false
  def pipeline_hud(rt_config, rt_status, hf_stack, last_turn) do
    mode = Map.get(rt_config || %{}, :mode, :hf_router)
    rt_mode? = mode in [:openai_realtime, :custom_realtime]

    if rt_mode? do
      mode_str = Atom.to_string(mode)
      matching_turn =
        if is_map(last_turn) and
             last_turn["brain_adapter"] == "Oira.Voice.RealtimeSession" and
             (last_turn["voice_mode"] == mode_str or is_nil(last_turn["voice_mode"])) do
          last_turn
        else
          nil
        end

      status_label =
        cond do
          rt_status[:connected?] -> "LIVE"
          rt_status[:status] in [:connecting, :reconnecting] -> "CONNECTING…"
          is_binary(rt_status[:last_error]) and rt_status[:last_error] != "" -> "ERROR"
          true -> "STANDBY"
        end

      %{
        realtime?: true,
        mode: mode,
        short_mode: if(mode == :openai_realtime, do: "OpenAI WS", else: "Custom WS"),
        badge: if(mode == :openai_realtime, do: "⚡ OpenAI WS", else: "🔌 Custom WS"),
        status_label: status_label,
        model: rt_status[:model_label] || rt_config[:active_model_label] || "realtime-s2s",
        host: rt_config[:active_host] || "realtime",
        voice: rt_status[:voice] || rt_config[:active_voice] || "marin",
        sample_rate_khz: div(rt_status[:sample_rate] || rt_config[:active_sample_rate] || 24_000, 1000),
        ttfa_ms: rt_status[:last_ttfa_ms] || (matching_turn && (matching_turn["ttfa_ms"] || matching_turn["llm_ms"])),
        turns: rt_status[:turns_completed] || 0,
        gesture_label: hud_gesture_label(matching_turn),
        gesture_ms: matching_turn && matching_turn["gesture_ms"]
      }
    else
      hf_turn =
        if is_map(last_turn) and last_turn["brain_adapter"] != "Oira.Voice.RealtimeSession" do
          last_turn
        else
          nil
        end

      stt_model = hf_stack.stt_model
      brain_model = hf_stack.brain_model
      tts_model = hf_stack.tts_model
      tts_voice = hf_stack.tts_voice

      stt_ms =
        if hf_turn && hf_turn["stt_model"] == stt_model, do: hf_turn["stt_ms"], else: nil

      llm_ms =
        if hf_turn && hf_turn["model"] == brain_model, do: hf_turn["llm_ms"], else: nil

      tts_ms =
        if hf_turn && hf_turn["tts_model"] == tts_model &&
             String.downcase(to_string(hf_turn["tts_voice"] || "")) == String.downcase(to_string(tts_voice || "")) do
          hf_turn["tts_ms"]
        else
          nil
        end

      %{
        realtime?: false,
        mode: :hf_router,
        short_mode: "HF Free",
        badge: "🤗 HF Free",
        status_label: if(hf_stack.active, do: "ACTIVE", else: "READY"),
        stt_model: stt_model,
        stt_ms: stt_ms,
        brain_model: brain_model,
        llm_ms: llm_ms,
        tts_model: tts_model,
        tts_voice: tts_voice,
        tts_ms: tts_ms,
        gesture_label: hud_gesture_label(hf_turn),
        gesture_ms: hf_turn && hf_turn["gesture_ms"]
      }
    end
  end

  defp voice_mode_label(:openai_realtime), do: "OpenAI Realtime WS"
  defp voice_mode_label(:custom_realtime), do: "Custom Realtime WS"
  defp voice_mode_label(_), do: "Hugging Face Free"

  defp realtime_status_badge_class(%{connected?: true}),
    do: "bg-emerald-950 text-emerald-300 border-emerald-700/70"

  defp realtime_status_badge_class(%{status: s}) when s in [:connecting, :reconnecting],
    do: "bg-amber-950 text-amber-200 border-amber-700/70"

  defp realtime_status_badge_class(%{last_error: err}) when is_binary(err) and err != "",
    do: "bg-rose-950 text-rose-200 border-rose-700/70"

  defp realtime_status_badge_class(_),
    do: "bg-sky-950 text-sky-200 border-sky-700/70"

  defp hud_gesture_label(%{"say_gesture" => s, "react_gesture" => r}) when is_binary(s) and is_binary(r),
    do: "#{r}→#{s}"

  defp hud_gesture_label(%{"say_gesture" => s}) when is_binary(s), do: s
  defp hud_gesture_label(%{"react_gesture" => r}) when is_binary(r), do: r
  defp hud_gesture_label(_), do: "Rust ONNX"

  defp fmt_ms(ms) when is_number(ms) and ms >= 0, do: "#{round(ms)} ms"
  defp fmt_ms(_), do: "—"

  defp append_msg(list, msg), do: (list ++ [msg]) |> Enum.take(-@max_messages)

  defp voice_phase_label(:connecting, _), do: "🔄 Connecting…"
  defp voice_phase_label(:reconnecting, _), do: "🔄 Reconnecting…"
  defp voice_phase_label(_phase, false), do: "🌙 Resting"
  defp voice_phase_label(:listening, true), do: "🎙️ Listening"
  defp voice_phase_label(:thinking, true), do: "🧠 Thinking"
  defp voice_phase_label(:speaking, true), do: "🔊 Speaking"
  defp voice_phase_label(:sleeping, _), do: "🌙 Sleeping"
  defp voice_phase_label(_, true), do: "✨ Ready"

  defp short_model(nil), do: "-"

  defp short_model(id) when is_binary(id) do
    id |> String.split("/") |> List.last() |> to_string()
  end

  defp parse_float(str, default) when is_binary(str) do
    case Float.parse(str) do
      {val, _} -> val
      :error -> default
    end
  end

  defp parse_float(val, _default) when is_number(val), do: val * 1.0
  defp parse_float(_, default), do: default

  defp format_hf_error(:hf_auth_required),
    do: gettext("Sign in with Hugging Face above first to activate the HF Inference stack.")

  defp format_hf_error(reason), do: "#{gettext("Error:")} #{inspect(reason)}"

  defp grant_allows?(socket, required_role) do
    case socket.assigns[:access_grant] do
      %Grant{role: role} -> Grant.role_allows?(role, required_role)
      _ -> false
    end
  end

  defp safe_armed? do
    Body.armed?()
  catch
    _, _ -> false
  end

  defp safe_sleep_phase do
    Sleep.phase()
  catch
    _, _ -> :awake
  end

  defp safe_voice_loop_status do
    RobotConversationLoop.status()
  catch
    _, _ -> %{active: false, phase: :idle}
  end

  defp stop_video_pipeline(nil), do: :ok

  defp stop_video_pipeline(pid) when is_pid(pid) do
    VideoPipeline.terminate(pid)
  catch
    :exit, _ -> :ok
  end

  defp spawn_io(fun) do
    if Process.whereis(Oira.IOTasks) do
      Task.Supervisor.start_child(Oira.IOTasks, fun)
    else
      Task.start(fun)
    end
  end
end
