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
  alias Oira.Motion.{EmotionCatalog, FullBodyPose, HeadWobbler, Manager}
  alias Oira.Sleep
  alias Oira.Telemetry.ConcurrencyProbe
  alias Oira.Vision.Snapshot
  alias Oira.Voice.{
    GestureDirector,
    GesturePolicy,
    RealtimeConfig,
    RealtimeSession,
    RobotConversationLoop,
    SentenceStreamer,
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
        PubSub.subscribe(Oira.PubSub, GestureDirector.topic())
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
     |> assign(:head_roll_deg, 0.0)
     |> assign(:body_yaw_deg, 0.0)
     |> assign(:catalog_moves, EmotionCatalog.list_moves())
     |> assign(:selected_emotion, "cheerful1")
     |> assign(:probe, ConcurrencyProbe.snapshot())
     |> assign(:last_turn, List.first(TurnTelemetry.recent(1)))
     |> assign(:live_gesture, nil)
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
                 {:ok, say_pred} = GesturePolicy.predict(clean_text, :say, level: "every_sentence"),
                 {:ok, audio} <-
                   HFTTS.synthesize(clean_text,
                     model: hf_stack.tts_model,
                     voice: hf_stack.tts_voice,
                     language: lang,
                     timeout_ms: 30_000
                   ) do
              {chosen, _} = GestureDirector.select_move(GestureDirector.new(), say_pred, kind: :say)

              GestureDirector.perform(chosen, say_pred,
                mode: :play,
                max_duration_s: GestureDirector.estimate_duration_s(clean_text),
                kind: :say
              )

              play_wav_with_wobble(audio.audio)

              TurnTelemetry.record_turn(%{
                voice_mode: "hf_router",
                stt_ms: nil,
                ttft_ms: resp.latency_ms,
                ttfa_ms: resp.latency_ms + audio.duration_ms,
                llm_ms: resp.latency_ms,
                tts_ms: audio.duration_ms,
                gesture_ms: round(say_pred[:latency_ms] || 0),
                sentences_played: 1,
                language: lang,
                vision: false,
                brain_adapter: "Oira.Brain.HuggingFace",
                model: resp.model,
                stt_model: hf_stack.stt_model,
                tts_model: hf_stack.tts_model,
                tts_voice: audio.voice,
                say_gesture: chosen,
                say_confidence: say_pred.confidence,
                gesture_source: to_string(say_pred.source)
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
          {notice, err} =
            case rt_cfg.mode do
              :hf_router ->
                if socket.assigns.rt_status.connected? or socket.assigns.rt_status.status in [:connecting, :reconnecting] do
                  _ = RealtimeSession.disconnect()
                end

                # Seamless 1-click return to Free HF: resume hands-free loop automatically on robot
                if Process.whereis(RobotConversationLoop) != nil and System.find_executable("arecord") != nil do
                  _ = RobotConversationLoop.start_listening()
                end

                {gettext("Switched to Hugging Face Free — listening live."), nil}

              :openai_realtime ->
                if safe_voice_loop_status().active, do: _ = RobotConversationLoop.stop_listening()

                if rt_cfg.openai_key_configured and System.find_executable("arecord") != nil do
                  case RealtimeSession.connect(language: socket.assigns.locale) do
                    :ok ->
                      {gettext("Switched to OpenAI Realtime WebSocket — connecting…"), nil}

                    {:error, reason} ->
                      {nil, "#{gettext("OpenAI Realtime connect failed:")} #{inspect(reason)}"}
                  end
                else
                  {gettext("OpenAI Realtime selected — enter your key and press Connect."), nil}
                end

              :custom_realtime ->
                if safe_voice_loop_status().active, do: _ = RobotConversationLoop.stop_listening()

                if socket.assigns.rt_status.connected? do
                  _ = RealtimeSession.disconnect()
                end

                {gettext("Custom Realtime WebSocket selected — enter an endpoint and press Connect."), nil}
            end

          rt_status = RealtimeSession.status()
          voice_loop = safe_voice_loop_status()

          {:noreply,
           socket
           |> assign(:rt_config, rt_cfg)
           |> assign(:rt_status, rt_status)
           |> assign(:voice_active, rt_status.connected? or rt_status.status == :connecting or voice_loop.active)
           |> assign(
             :voice_phase,
             cond do
               rt_status.connected? -> rt_status.phase
               rt_status.status == :connecting -> :connecting
               true -> voice_loop.phase
             end
           )
           |> assign(:error, err)
           |> assign(:notice, notice)}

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
  # Smooth 50 Hz Motion Controls (Single Motion.Manager Authority — Zero Fighting)
  # ===========================================================================

  def handle_event("look_direction", %{"yaw" => yaw_s, "pitch" => pitch_s}, socket) do
    if grant_allows?(socket, :controller) do
      yaw_deg = parse_float(yaw_s, 0.0)
      pitch_deg = parse_float(pitch_s, 0.0)

      if not safe_armed?() do
        {:noreply, assign(socket, :notice, gettext("Wake Oira first to move its head."))}
      else
        apply_dpad_angles(yaw_deg, pitch_deg, 0.0, socket.assigns.body_yaw_deg)

        {:noreply,
         socket
         |> assign(head_yaw_deg: yaw_deg, head_pitch_deg: pitch_deg, head_roll_deg: 0.0)
         |> assign(:notice, if(yaw_deg == 0.0 and pitch_deg == 0.0, do: gettext("Centered smoothly."), else: nil))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("teleop_pose", %{"teleop" => params}, socket) do
    if grant_allows?(socket, :controller) do
      yaw_deg = parse_float(params["yaw"], socket.assigns.head_yaw_deg)
      pitch_deg = parse_float(params["pitch"], socket.assigns.head_pitch_deg)
      roll_deg = parse_float(params["roll"], socket.assigns.head_roll_deg)
      body_deg = parse_float(params["body_yaw"], socket.assigns.body_yaw_deg)

      if safe_armed?() do
        apply_dpad_angles(yaw_deg, pitch_deg, roll_deg, body_deg)
      end

      {:noreply,
       assign(socket,
         head_yaw_deg: yaw_deg,
         head_pitch_deg: pitch_deg,
         head_roll_deg: roll_deg,
         body_yaw_deg: body_deg,
         notice: if(safe_armed?(), do: nil, else: gettext("Wake Oira first to move."))
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("center_pose", _params, socket) do
    if grant_allows?(socket, :controller) do
      if Process.whereis(Manager), do: Manager.clear_offset(:dpad)

      {:noreply,
       assign(socket,
         head_yaw_deg: 0.0,
         head_pitch_deg: 0.0,
         head_roll_deg: 0.0,
         body_yaw_deg: 0.0,
         notice: gettext("Centered smoothly to neutral.")
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("play_reaction", %{"name" => name}, socket) do
    if grant_allows?(socket, :controller) do
      if not safe_armed?() do
        {:noreply, assign(socket, :notice, gettext("Wake Oira first to play a motion."))}
      else
        move_name = resolve_catalog_emotion(name, socket.assigns.catalog_moves)

        if play_trained_emotion(move_name, 3.5) do
          {:noreply,
           socket
           |> assign(:selected_emotion, move_name)
           |> assign(:notice, gettext("Playing Pollen emotion: %{name}", name: move_name))}
        else
          {:noreply,
           assign(socket, :error, gettext("Emotion %{name} is not cached on this robot yet.", name: move_name))}
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("play_catalog_emotion", %{"emotion" => name}, socket) do
    handle_event("play_reaction", %{"name" => name}, socket)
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

  def handle_info({:live_gesture, payload}, socket) when is_map(payload) do
    {:noreply, assign(socket, :live_gesture, payload)}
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
  # Render — Oira Brand System ("Fine ink on warm paper", Light & Dark)
  # ===========================================================================

  @impl true
  def render(assigns) do
    enabled_tools_count = Enum.count(assigns.tool_spaces, & &1.enabled)
    hud = pipeline_hud(assigns.rt_config, assigns.rt_status, assigns.hf_stack, assigns.last_turn, assigns.live_gesture)
    assigns = assigns |> assign(:enabled_tools_count, enabled_tools_count) |> assign(:hud, hud)

    ~H"""
    <div id="oira-showcase" class="min-h-screen oira-paper flex flex-col">
      <%!-- Top Bar: Five-lane Oira mark, live state, language, theme switch, and primary controls --%>
      <header class="border-b border-rule">
        <div class="max-w-[1360px] mx-auto px-5 sm:px-8 py-4 flex flex-wrap items-center justify-between gap-4">
          <div class="flex items-center gap-4 min-w-0">
            <a href="/showcase" class="inline-flex items-center gap-2.5 text-ink no-underline flex-none" aria-label="Oira Live">
              <svg class="oira-mark block" viewBox="0 0 120 120" width="32" height="32" aria-hidden="true">
                <rect class="hear" x="15" y="37" width="12" height="46" rx="6" />
                <rect class="see" x="34.5" y="19" width="12" height="82" rx="6" />
                <rect class="move" x="54" y="12" width="12" height="96" rx="6" />
                <rect class="think" x="73.5" y="19" width="12" height="82" rx="6" />
                <rect class="speak" x="93" y="37" width="12" height="46" rx="6" />
              </svg>
              <span class="font-serif font-medium text-[1.75rem] tracking-[-0.02em] leading-none">oira</span>
            </a>
            <div class="min-w-0 pl-3 border-l border-rule">
              <div class="flex flex-wrap items-center gap-2.5">
                <span class="sr-only">Oira Live</span>
                <span class={[
                  "pl-2.5 font-mono text-sm leading-none",
                  cond do
                    @sleep_phase in [:waking, :falling_asleep] -> "pen-you text-ink"
                    @armed -> "pen-move text-ink"
                    true -> "pen-off text-ink-2"
                  end
                ]}>
                  <%= cond do %>
                    <% @sleep_phase == :waking -> %><%= gettext("Waking…") %>
                    <% @sleep_phase == :falling_asleep -> %><%= gettext("Going to sleep…") %>
                    <% @armed -> %><%= gettext("Awake") %>
                    <% true -> %><%= gettext("Resting") %>
                  <% end %>
                </span>
                <span class="hidden md:inline font-mono text-xs text-ink-2">
                  Reachy Mini · BEAM + Rust · 0 Python
                </span>
              </div>
            </div>
          </div>

          <div class="flex flex-wrap items-center gap-2.5 text-base">
            <%!-- Primary human action: Wake it (vermilion) or Put it to sleep (vermilion outline) --%>
            <button
              id="showcase-wake-sleep-btn"
              type="button"
              phx-click="toggle_wake_sleep"
              class={if(@armed, do: "oira-btn-you", else: "oira-btn")}
            >
              <%= if @armed, do: gettext("Put it to sleep"), else: gettext("Wake it") %>
            </button>

            <button
              id="showcase-fullscreen-btn"
              type="button"
              phx-click="toggle_fullscreen_hud"
              class="oira-btn-quiet"
            >
              <%= gettext("Fullscreen HUD") %>
            </button>

            <button
              id="showcase-mcp-toggle-btn"
              type="button"
              phx-click="toggle_mcp_drawer"
              aria-pressed={to_string(@mcp_drawer_open)}
              class="oira-btn-quiet"
            >
              <span><%= gettext("MCP tools") %></span>
              <span class="font-mono text-xs">(<%= @enabled_tools_count %>)</span>
            </button>

            <%!-- Return to Stock Reachy Mini OS --%>
            <%= if @confirm_stock_return do %>
              <div class="inline-flex items-center gap-2 pl-3 pen-you">
                <span class="text-sm text-ink"><%= gettext("Switch to stock?") %></span>
                <button type="button" phx-click="confirm_return_stock" class="oira-btn !min-h-[36px] !py-1 !px-3 text-sm">
                  <%= gettext("Yes") %>
                </button>
                <button type="button" phx-click="cancel_return_stock" class="oira-btn-quiet !min-h-[36px] !py-1 !px-3 text-sm">
                  <%= gettext("No") %>
                </button>
              </div>
            <% else %>
              <button
                id="showcase-return-stock-btn"
                type="button"
                phx-click="arm_return_stock"
                class="oira-btn-quiet text-ink-2"
              >
                <%= gettext("Stock Reachy OS") %>
              </button>
            <% end %>

            <%!-- Two-way EN / ES mono switch (exact oira.cc pattern) --%>
            <div class="oira-switch" role="group" aria-label="Language">
              <button type="button" phx-click="set_locale" phx-value-locale="en" aria-pressed={to_string(@locale == "en")}>
                EN
              </button>
              <button type="button" phx-click="set_locale" phx-value-locale="es" aria-pressed={to_string(@locale == "es")}>
                ES
              </button>
            </div>

            <%!-- Light / Dark theme switch (rotating half-inked circle, persisted in oira-theme) --%>
            <button
              id="showcase-theme-btn"
              type="button"
              class="oira-theme-btn"
              data-theme-btn
              phx-update="ignore"
              onclick="window.oiraToggleTheme && window.oiraToggleTheme()"
              aria-pressed="false"
              aria-label="Dark theme"
              title="Light / Dark theme"
            >
              <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true">
                <circle cx="12" cy="12" r="8.25" fill="none" stroke="currentColor" stroke-width="1.5" />
                <path d="M12 3.75a8.25 8.25 0 0 1 0 16.5z" fill="currentColor" />
              </svg>
            </button>
          </div>
        </div>
      </header>

      <main class="flex-1 max-w-[1360px] w-full mx-auto px-5 sm:px-8 py-6 space-y-6">
        <%!-- Active Voice Engine & Hugging Face Sign-In Plate --%>
        <section id="showcase-hf-bar" class="border-b border-rule pb-5">
          <%= if @hud.realtime? do %>
            <div class="flex flex-wrap items-center justify-between gap-4">
              <div class={[
                "pl-3.5 space-y-1",
                if(@rt_status.connected?, do: "pen-hear", else: "pen-off")
              ]}>
                <div class="flex flex-wrap items-center gap-2.5">
                  <span class="font-medium text-lg text-ink"><%= @hud.badge %></span>
                  <span class="font-mono text-xs px-2 py-0.5 rounded-oira border border-rule text-ink-2">
                    <%= @hud.status_label %>
                  </span>
                </div>
                <p class="font-mono text-sm text-ink-2">
                  <%= @hud.model %> · <%= @hud.voice %> · PCM16 <%= @hud.sample_rate_khz %> kHz
                  <%= if @hud.ttfa_ms, do: " · TTFA #{fmt_ms(@hud.ttfa_ms)}", else: "" %>
                </p>
              </div>
              <div class="flex flex-wrap items-center gap-2.5">
                <button
                  type="button"
                  phx-click="toggle_hands_free"
                  class={if(@rt_status.connected?, do: "oira-btn-quiet", else: "oira-btn-you")}
                >
                  <%= if @rt_status.connected?, do: gettext("Disconnect WebSocket"), else: gettext("Connect WebSocket") %>
                </button>
                <button
                  id="showcase-test-voice-btn"
                  type="button"
                  phx-click="test_voice"
                  disabled={@thinking}
                  class="oira-btn-quiet"
                >
                  <%= gettext("Test voice") %>
                </button>
              </div>
            </div>
          <% else %>
            <%= if @hf_auth.authenticated do %>
              <div class="flex flex-wrap items-center justify-between gap-4">
                <div class="pen-think pl-3.5 space-y-1">
                  <div class="flex flex-wrap items-center gap-2.5">
                    <span class="font-medium text-lg text-ink">Hugging Face · @<%= @hf_auth.username %></span>
                    <button
                      :if={not @hf_stack.active}
                      type="button"
                      phx-click="activate_hf_cloud"
                      class="oira-btn-you !min-h-[34px] !py-1 !px-2.5 text-sm"
                    >
                      <%= gettext("Activate HF stack") %>
                    </button>
                  </div>
                  <p class="font-mono text-sm text-ink-2">
                    <%= short_model(@hud.stt_model) %> · <%= short_model(@hud.brain_model) %> · <%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)
                  </p>
                </div>

                <div class="flex flex-wrap items-center gap-2">
                  <div class="oira-switch" role="group" aria-label="Voice preset">
                    <button type="button" phx-click="select_voice_preset" phx-value-preset="qwen3_aiden"
                      aria-pressed={to_string(String.contains?(@hf_stack.tts_model, "Qwen3") and String.downcase(@hf_stack.tts_voice) == "aiden")}>
                      Aiden
                    </button>
                    <button type="button" phx-click="select_voice_preset" phx-value-preset="qwen3_serena"
                      aria-pressed={to_string(String.contains?(@hf_stack.tts_model, "Qwen3") and String.downcase(@hf_stack.tts_voice) == "serena")}>
                      Serena
                    </button>
                    <button type="button" phx-click="select_voice_preset" phx-value-preset="kokoro_fast"
                      aria-pressed={to_string(String.contains?(String.downcase(@hf_stack.tts_model), "kokoro"))}>
                      Kokoro
                    </button>
                  </div>
                  <button
                    id="showcase-test-voice-btn"
                    type="button"
                    phx-click="test_voice"
                    disabled={@thinking}
                    class="oira-btn-quiet"
                  >
                    <%= gettext("Test voice") %>
                  </button>
                  <button type="button" phx-click="sign_out_hf" class="text-sm text-ink-2 underline hover:text-ink px-2 py-1">
                    <%= gettext("Sign out") %>
                  </button>
                </div>
              </div>
            <% else %>
              <div class="flex flex-wrap items-center justify-between gap-4">
                <div class="pen-off pl-3.5 space-y-1">
                  <p class="text-lg font-medium text-ink">
                    <%= gettext("Sign in with Hugging Face to start talking.") %>
                  </p>
                  <p class="font-mono text-sm text-ink-2">
                    <%= gettext("Runs %{stt} · %{brain} · %{tts} directly on Reachy Mini.",
                      stt: short_model(@hud.stt_model),
                      brain: short_model(@hud.brain_model),
                      tts: short_model(@hud.tts_model)
                    ) %>
                  </p>
                </div>
                <%= if @hf_auth.device_login do %>
                  <div class="space-y-2">
                    <div class="flex flex-wrap items-center gap-2">
                      <code
                        id="showcase-hf-code"
                        onclick="window.oiraCopyText && window.oiraCopyText(this.innerText.trim())"
                        title="Tap to copy code"
                        class="px-3.5 py-2 rounded-oira border-2 border-ink bg-code text-ink font-mono font-semibold tracking-widest text-lg select-all cursor-pointer"
                      >
                        <%= @hf_auth.device_login.user_code %>
                      </code>
                      <button
                        id="showcase-hf-copy-btn"
                        type="button"
                        phx-hook="CopyToClipboard"
                        data-copy-target="#showcase-hf-code"
                        class="oira-btn-quiet"
                      >
                        <span data-copy-label><%= gettext("Copy code") %></span>
                      </button>
                      <a
                        id="showcase-hf-open-link"
                        href={@hf_auth.device_login.verification_uri_complete || @hf_auth.device_login.verification_uri}
                        target="_blank"
                        rel="noopener noreferrer"
                        onclick={"window.oiraCopyText && window.oiraCopyText('#{@hf_auth.device_login.user_code}')"}
                        class="oira-btn no-underline"
                      >
                        <%= gettext("Open Hugging Face") %> ↗
                      </a>
                      <button type="button" phx-click="cancel_hf_device_login" class="text-sm text-ink-2 underline px-1">
                        <%= gettext("Cancel") %>
                      </button>
                    </div>
                    <p class="font-mono text-xs text-ink-2">
                      <%= gettext("Copy the code, authorize on Hugging Face, then return to http://reachy-mini.local:6767.") %>
                    </p>
                  </div>
                <% else %>
                  <div class="flex flex-wrap items-center gap-2.5">
                    <button
                      id="showcase-hf-signin-btn"
                      type="button"
                      phx-click="start_hf_oauth"
                      class="oira-btn-you"
                    >
                      <%= gettext("Sign in with Hugging Face") %>
                    </button>
                    <button
                      id="showcase-hf-device-fallback-btn"
                      type="button"
                      phx-click="start_hf_device_login"
                      title="Use an 8-character code if reachy-mini.local is blocked on your network"
                      class="oira-btn-quiet text-sm"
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
        <section :if={@mcp_drawer_open} id="showcase-mcp-drawer" class="border-t-2 border-ink border-b border-rule py-5 space-y-4">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div class="pen-think pl-3.5 space-y-1">
              <h2 class="text-xl font-medium text-ink"><%= gettext("Hugging Face MCP tool spaces") %></h2>
              <p class="text-base italic text-ink-2">
                <%= gettext("Compatible with Pollen Robotics' official Reachy Mini MCP Spaces. Tool calls run in background BEAM tasks without stalling motion or video.") %>
              </p>
            </div>
            <button type="button" phx-click="toggle_mcp_drawer" class="oira-btn-quiet text-sm">
              <%= gettext("Close") %>
            </button>
          </div>

          <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-4">
            <div
              :for={sp <- @tool_spaces}
              class={[
                "border-t pt-3 flex items-start justify-between gap-3",
                if(sp.enabled, do: "border-ink", else: "border-dashed border-rule")
              ]}
            >
              <div class="min-w-0 space-y-1">
                <p class="text-base font-semibold text-ink truncate"><%= sp.label %></p>
                <p class="font-mono text-xs text-ink-2 truncate"><%= sp.id %></p>
                <p class="text-sm text-ink-2"><%= sp.description %></p>
                <p :if={sp.tools != []} class="font-mono text-xs text-ink">
                  <%= length(sp.tools) %> tool(s): <%= Enum.map_join(sp.tools, ", ", & &1["name"]) %>
                </p>
              </div>
              <button
                type="button"
                phx-click="toggle_tool_space"
                phx-value-id={sp.id}
                phx-value-enabled={to_string(!sp.enabled)}
                aria-pressed={to_string(sp.enabled)}
                class="oira-btn-quiet !min-h-[34px] !py-1 !px-3 font-mono text-xs flex-none"
              >
                <%= if sp.enabled, do: "ON", else: "OFF" %>
              </button>
            </div>
          </div>

          <form phx-submit="add_tool_space" class="flex flex-wrap gap-2.5 pt-2">
            <input
              type="text"
              name="space_id"
              value={@new_space_id}
              placeholder="owner/space-name (e.g. pollen-robotics/reachy-mini-search-tool)"
              class="oira-input oira-input-mono flex-1 min-w-[240px]"
            />
            <button type="submit" class="oira-btn-quiet">
              <%= gettext("Add MCP Space") %>
            </button>
          </form>
        </section>

        <%!-- Plain paper-and-ink Notice / Error States (Rules: solid ink/move for live, vermilion for person action) --%>
        <div :if={@notice} class="pen-move pl-4 py-2 text-base text-ink flex items-center justify-between gap-3">
          <span><%= @notice %></span>
          <button type="button" phx-click="dismiss_notice" class="font-mono text-xs text-ink-2 underline">dismiss</button>
        </div>
        <div :if={@error} class="pen-you pl-4 py-2 text-base text-ink flex items-center justify-between gap-3" role="alert">
          <span><%= @error %></span>
          <button type="button" phx-click="dismiss_error" class="font-mono text-xs text-ink-2 underline">dismiss</button>
        </div>

        <%!-- Main 2-Column Editorial Workspace --%>
        <div class="grid grid-cols-1 lg:grid-cols-12 gap-8 items-start">
          <%!-- LEFT (7 cols): Live Eyes Plate + Five-Pen Live Telemetry + Conversation --%>
          <div class="lg:col-span-7 space-y-8">
            <%!-- Live Eyes Video Plate (Supports Fullscreen Demo HUD Overlay) --%>
            <section
              id="showcase-camera-stage"
              class={
                if @fullscreen_hud do
                  "fixed inset-0 z-50 bg-ink flex flex-col"
                else
                  "border-t border-rule pt-4 space-y-3"
                end
              }
            >
              <div :if={not @fullscreen_hud} class="flex flex-wrap items-center justify-between gap-3">
                <div class={["pl-3 flex flex-wrap items-center gap-2.5", if(@stream_status == :streaming, do: "pen-see", else: "pen-off")]}>
                  <h2 class="text-xl font-medium text-ink"><%= gettext("See · live eyes") %></h2>
                  <span class="font-mono text-xs text-ink-2">
                    <%= if @stream_status == :streaming, do: gettext("30 fps WebRTC live"), else: gettext("Camera standby") %>
                  </span>
                </div>
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    phx-click="toggle_fullscreen_hud"
                    class="oira-btn-quiet !min-h-[36px] text-sm"
                  >
                    <%= gettext("HUD") %>
                  </button>
                  <%= if @stream_status == :streaming do %>
                    <button id="showcase-stop-eyes-btn" type="button" phx-click="stop_stream" class="oira-btn-you !min-h-[36px] text-sm">
                      <%= gettext("Stop eyes") %>
                    </button>
                  <% else %>
                    <button id="showcase-start-eyes-btn" type="button" phx-click="start_stream" class={if(@armed, do: "oira-btn !min-h-[36px] text-sm", else: "oira-btn-quiet !min-h-[36px] text-sm")}>
                      <%= gettext("Start live eyes") %>
                    </button>
                  <% end %>
                </div>
              </div>

              <div class={[
                "relative flex items-center justify-center overflow-hidden rounded-oira border border-rule",
                if(@fullscreen_hud, do: "flex-1 w-full h-full border-0 rounded-none bg-black", else: "h-[300px] sm:h-[360px] bg-wash")
              ]}>
                <%= if @stream_status == :streaming do %>
                  <div class="w-full h-full flex items-center justify-center bg-black">
                    <Player.live_render
                      socket={@socket}
                      player_id="showcase-eyes-player"
                      class={if(@fullscreen_hud, do: "w-full h-full object-contain", else: "max-w-full max-h-full object-contain")}
                    />
                  </div>
                <% else %>
                  <div class="text-center px-6 py-8 space-y-3 max-w-md">
                    <p class="text-lg font-medium text-ink">
                      <%= gettext("30 frames a second from Pi Cam v3 Wide.") %>
                    </p>
                    <p class="text-base italic text-ink-2">
                      <%= gettext("Streams over WebRTC directly from the BEAM while Oira moves, breathes and speaks.") %>
                    </p>
                    <p :if={@stream_error} class="font-mono text-xs text-you"><%= @stream_error %></p>
                    <button type="button" phx-click="start_stream" class="oira-btn-you">
                      <%= gettext("Start live eyes") %>
                    </button>
                  </div>
                <% end %>

                <%!-- FULLSCREEN DEMO HUD OVERLAY (Paper-and-Ink, Five-Pen Live Telemetry) --%>
                <div :if={@fullscreen_hud} class="pointer-events-none absolute inset-0 flex flex-col justify-between p-4 sm:p-6">
                  <div class="flex flex-wrap items-start justify-between gap-3">
                    <div class="pointer-events-auto oira-sheet border border-rule rounded-oira px-4 py-2.5 flex flex-wrap items-center gap-3">
                      <span class="inline-flex items-center gap-2">
                        <svg class="oira-mark block" viewBox="0 0 120 120" width="24" height="24" aria-hidden="true">
                          <rect class="hear" x="15" y="37" width="12" height="46" rx="6" />
                          <rect class="see" x="34.5" y="19" width="12" height="82" rx="6" />
                          <rect class="move" x="54" y="12" width="12" height="96" rx="6" />
                          <rect class="think" x="73.5" y="19" width="12" height="82" rx="6" />
                          <rect class="speak" x="93" y="37" width="12" height="46" rx="6" />
                        </svg>
                        <span class="font-serif font-medium text-lg tracking-[-0.02em] leading-none text-ink">oira</span>
                      </span>
                      <span class={["pl-2.5 font-mono text-xs", if(@armed, do: "pen-move text-ink", else: "pen-off text-ink-2")]}>
                        <%= if @armed, do: gettext("Awake"), else: gettext("Resting") %>
                      </span>
                      <span class="pl-2.5 pen-hear font-mono text-xs text-ink">
                        <%= voice_phase_label(@voice_phase, @armed) %>
                      </span>
                      <span class="font-mono text-xs text-ink-2">
                        0 Python · 50 Hz <%= @probe.p50_tick_ms %> ms (p99 <%= @probe.p99_tick_ms %> ms)
                      </span>
                    </div>

                    <%!-- Top-Right: Five-Pen Live Inference Pipeline Telemetry HUD --%>
                    <div
                      id="showcase-hud-telemetry"
                      class="pointer-events-auto oira-sheet border border-rule rounded-oira px-4 py-3 font-mono text-xs text-ink space-y-1.5 min-w-[300px]"
                    >
                      <div class="flex items-center justify-between gap-4 pb-1.5 border-b border-rule text-ink-2">
                        <span>Live Inference Pipeline · <%= @hud.short_mode %></span>
                        <span>RunQ <%= @probe.scheduler_run_queue %></span>
                      </div>
                      <%= if @hud.realtime? do %>
                        <div class="pen-hear pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Hear</span>
                          <span class="truncate max-w-[165px]"><%= @hud.sample_rate_khz %> kHz · <%= @hud.host %></span>
                          <span class="font-semibold"><%= @hud.status_label %></span>
                        </div>
                        <div class="pen-think pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Think</span>
                          <span class="truncate max-w-[165px]"><%= @hud.model %></span>
                          <span class="font-semibold"><%= fmt_ms(@hud.ttfa_ms) %></span>
                        </div>
                        <div class="pen-move pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Move</span>
                          <span class="truncate max-w-[165px]"><%= @hud.gesture_label %></span>
                          <span class="font-semibold"><%= fmt_ms(@hud.gesture_ms) %></span>
                        </div>
                        <div class="pen-speak pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Speak</span>
                          <span class="truncate max-w-[165px]"><%= @hud.voice %></span>
                          <span class="font-semibold"><%= @hud.turns %> turns</span>
                        </div>
                      <% else %>
                        <div class="pen-hear pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Hear</span>
                          <span class="truncate max-w-[165px]"><%= short_model(@hud.stt_model) %></span>
                          <span class="font-semibold"><%= fmt_ms(@hud.stt_ms) %></span>
                        </div>
                        <div class="pen-think pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Think</span>
                          <span class="truncate max-w-[165px]"><%= short_model(@hud.brain_model) %></span>
                          <span class="font-semibold"><%= fmt_ms(@hud.llm_ms) %></span>
                        </div>
                        <div class="pen-move pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Move</span>
                          <span class="truncate max-w-[165px]"><%= @hud.gesture_label %></span>
                          <span class="font-semibold"><%= fmt_ms(@hud.gesture_ms) %></span>
                        </div>
                        <div class="pen-speak pl-2.5 flex items-center justify-between gap-3">
                          <span class="text-ink-2">Speak</span>
                          <span class="truncate max-w-[165px]"><%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)</span>
                          <span class="font-semibold"><%= fmt_ms(@hud.tts_ms) %></span>
                        </div>
                      <% end %>
                    </div>
                  </div>

                  <%!-- Bottom Row: Floating Subtitles & Quick Controls --%>
                  <div class="space-y-3 max-w-4xl w-full mx-auto">
                    <div
                      :if={@messages != []}
                      class="oira-sheet border border-rule rounded-oira px-4 py-3 text-base space-y-1"
                    >
                      <p :for={msg <- Enum.take(@messages, -2)} class={if(msg.role == :user, do: "pen-you pl-3 text-ink", else: "pen-speak pl-3 text-ink")}>
                        <span class="font-mono text-xs text-ink-2 mr-1.5"><%= if msg.role == :user, do: "You", else: "Oira" %></span>
                        <%= msg.text %>
                      </p>
                    </div>

                    <div class="pointer-events-auto oira-sheet border border-rule rounded-oira p-2 flex flex-wrap items-center justify-center gap-2 text-sm">
                      <button type="button" phx-click="toggle_wake_sleep" class="oira-btn-you !min-h-[36px]">
                        <%= if @armed, do: gettext("Put it to sleep"), else: gettext("Wake it") %>
                      </button>
                      <button type="button" phx-click="look_and_describe" disabled={@thinking} class="oira-btn-quiet !min-h-[36px]">
                        <%= gettext("Look and describe") %>
                      </button>
                      <button type="button" phx-click="test_voice" disabled={@thinking} class="oira-btn-quiet !min-h-[36px]">
                        <%= gettext("Test voice") %>
                      </button>
                      <button type="button" phx-click="play_reaction" phx-value-name="cheerful1" class="oira-btn-quiet !min-h-[36px]">
                        <%= gettext("Cheerful") %>
                      </button>
                      <button type="button" phx-click="play_reaction" phx-value-name="curious1" class="oira-btn-quiet !min-h-[36px]">
                        <%= gettext("Curious") %>
                      </button>
                      <button
                        id="showcase-exit-fullscreen-btn"
                        type="button"
                        phx-click="toggle_fullscreen_hud"
                        class="oira-btn !min-h-[36px]"
                      >
                        <%= gettext("Exit HUD") %>
                      </button>
                    </div>
                  </div>
                </div>
              </div>

              <%!-- Under-Video Five-Pen Live Inference Strip (Exact Single Source of Truth) --%>
              <div
                :if={not @fullscreen_hud}
                id="showcase-latency-bar"
                class="pt-2 border-t border-hair flex flex-wrap items-center justify-between gap-x-5 gap-y-2 font-mono text-xs text-ink"
              >
                <%= if @hud.realtime? do %>
                  <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5">
                    <span class={[
                      "pl-2 font-semibold",
                      if(@rt_status.connected?, do: "pen-hear text-ink", else: "pen-off text-ink-2")
                    ]}>
                      <%= @hud.badge %> · <%= @hud.status_label %>
                    </span>
                    <span class="pen-think pl-2">Think <strong class="font-semibold"><%= @hud.model %></strong> <%= fmt_ms(@hud.ttfa_ms) %></span>
                    <span class="pen-hear pl-2">Hear <strong class="font-semibold"><%= @hud.sample_rate_khz %> kHz</strong></span>
                    <span class="pen-move pl-2">Move <strong class="font-semibold"><%= @hud.gesture_label %></strong> <%= fmt_ms(@hud.gesture_ms) %></span>
                    <span class="pen-speak pl-2">Speak <strong class="font-semibold"><%= @hud.voice %></strong> (<%= @hud.turns %>t)</span>
                  </div>
                  <span class="text-ink-2">Mint.WebSocket + Rust ONNX</span>
                <% else %>
                  <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5">
                    <span class="pen-think pl-2 font-semibold"><%= @hud.badge %></span>
                    <span class="pen-hear pl-2">Hear <strong class="font-semibold"><%= short_model(@hud.stt_model) %></strong> <%= fmt_ms(@hud.stt_ms) %></span>
                    <span class="pen-think pl-2">Think <strong class="font-semibold"><%= short_model(@hud.brain_model) %></strong> <%= fmt_ms(@hud.llm_ms) %></span>
                    <span class="pen-move pl-2">Move <strong class="font-semibold"><%= @hud.gesture_label %></strong> <%= fmt_ms(@hud.gesture_ms) %></span>
                    <span class="pen-speak pl-2">Speak <strong class="font-semibold"><%= short_model(@hud.tts_model) %> (<%= @hud.tts_voice %>)</strong> <%= fmt_ms(@hud.tts_ms) %></span>
                  </div>
                  <span class="text-ink-2">Rust ONNX + BEAM</span>
                <% end %>
              </div>
            </section>

            <%!-- Live Conversation Plate --%>
            <section id="showcase-chat" class="border-t border-rule pt-4 space-y-4">
              <div class="flex flex-wrap items-center justify-between gap-3">
                <div class="flex items-center gap-3">
                  <h2 class="text-xl font-medium text-ink"><%= gettext("Conversation") %></h2>
                  <span class={["pl-2.5 font-mono text-xs", if(@voice_active, do: "pen-hear text-ink", else: "pen-off text-ink-2")]}>
                    <%= voice_phase_label(@voice_phase, @armed) %>
                  </span>
                </div>
                <button
                  id="showcase-mic-btn"
                  type="button"
                  phx-click="toggle_hands_free"
                  aria-pressed={to_string(@voice_active)}
                  class="oira-btn-quiet !min-h-[36px] text-sm"
                >
                  <%= if @rt_config.realtime_mode? do %>
                    <%= if @rt_status.connected?, do: gettext("Realtime WebSocket live"), else: gettext("Connect Realtime WebSocket") %>
                  <% else %>
                    <%= if @voice_active, do: gettext("Hands-free on"), else: gettext("Hands-free off") %>
                  <% end %>
                </button>
              </div>

              <div class="space-y-3 max-h-[280px] overflow-y-auto pr-1">
                <p :if={@messages == []} class="pen-off pl-4 py-3 text-base italic text-ink-2">
                  <%= gettext("Speak directly to Reachy Mini when awake, write a message below, or press Look and describe.") %>
                </p>

                <div
                  :for={msg <- @messages}
                  class={[
                    "pl-4 py-2 space-y-1.5",
                    if(msg.role == :user, do: "pen-you", else: "pen-speak")
                  ]}
                >
                  <p class="font-mono text-xs text-ink-2">
                    <%= if msg.role == :user, do: gettext("You"), else: "Oira" %>
                  </p>
                  <p class="text-lg leading-relaxed text-ink whitespace-pre-wrap"><%= msg.text %></p>
                  <img :if={msg.snapshot_url} src={msg.snapshot_url} alt="Camera view" class="rounded-oira max-h-44 border border-rule" />
                  <div :if={msg.tools != [] or Map.get(msg, :meta)} class="flex flex-wrap items-center gap-2 pt-0.5 font-mono text-xs text-ink-2">
                    <span :for={t <- msg.tools} class="pen-think pl-2 text-ink">
                      <%= t %>
                    </span>
                    <span :if={Map.get(msg, :meta)}>
                      <%= msg.meta %>
                    </span>
                  </div>
                </div>
              </div>

              <form id="showcase-chat-form" phx-submit="send_chat" class="flex flex-wrap sm:flex-nowrap gap-2.5 pt-1">
                <input
                  id="showcase-chat-input"
                  type="text"
                  name="text"
                  value={@chat_input}
                  placeholder={gettext("Write to Oira or say 'go to sleep'…")}
                  autocomplete="off"
                  class="oira-input flex-1"
                />
                <button
                  type="button"
                  phx-click="look_and_describe"
                  disabled={@thinking}
                  class="oira-btn-quiet"
                  title={gettext("Capture camera frame and describe")}
                >
                  <%= gettext("Look") %>
                </button>
                <button
                  type="submit"
                  disabled={@thinking}
                  class="oira-btn-you"
                >
                  <%= if @thinking, do: "…", else: gettext("Send") %>
                </button>
              </form>
            </section>
          </div>

          <%!-- RIGHT (5 cols): Smooth 50 Hz Move & Real Pollen ONNX Emotions + Voice Engine --%>
          <div class="lg:col-span-5 space-y-8">
            <%!-- Move Plate: Smooth 50 Hz Motion.Manager (:dpad glide + Real Pollen Emotions) --%>
            <section id="showcase-motion-pad" class="border-t border-rule pt-4 space-y-5">
              <div class="flex items-center justify-between gap-2">
                <div class={["pl-3", if(@armed, do: "pen-move", else: "pen-off")]}>
                  <h2 class="text-xl font-medium text-ink"><%= gettext("Move · head and emotions") %></h2>
                  <p class="font-mono text-xs text-ink-2">
                    yaw <%= round(@head_yaw_deg) %>° · pitch <%= round(@head_pitch_deg) %>° · roll <%= round(@head_roll_deg) %>° · body <%= round(@body_yaw_deg) %>°
                  </p>
                </div>
                <button type="button" phx-click="center_pose" class="oira-btn-quiet !min-h-[34px] text-sm">
                  <%= gettext("Center") %>
                </button>
              </div>

              <%!-- 9-Direction Smooth Glide Pad (composes on top of 50 Hz breathing) --%>
              <div class="grid grid-cols-3 gap-2">
                <button type="button" phx-click="look_direction" phx-value-yaw="26" phx-value-pitch="-16"
                  aria-pressed={to_string(@head_yaw_deg == 26.0 and @head_pitch_deg == -16.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↖ <%= gettext("Up-left") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="0" phx-value-pitch="-18"
                  aria-pressed={to_string(@head_yaw_deg == 0.0 and @head_pitch_deg == -18.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↑ <%= gettext("Up") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-26" phx-value-pitch="-16"
                  aria-pressed={to_string(@head_yaw_deg == -26.0 and @head_pitch_deg == -16.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↗ <%= gettext("Up-right") %></button>

                <button type="button" phx-click="look_direction" phx-value-yaw="30" phx-value-pitch="0"
                  aria-pressed={to_string(@head_yaw_deg == 30.0 and @head_pitch_deg == 0.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">← <%= gettext("Left") %></button>
                <button type="button" phx-click="center_pose"
                  aria-pressed={to_string(@head_yaw_deg == 0.0 and @head_pitch_deg == 0.0 and @head_roll_deg == 0.0 and @body_yaw_deg == 0.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm font-semibold">• <%= gettext("Center") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-30" phx-value-pitch="0"
                  aria-pressed={to_string(@head_yaw_deg == -30.0 and @head_pitch_deg == 0.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm"><%= gettext("Right") %> →</button>

                <button type="button" phx-click="look_direction" phx-value-yaw="26" phx-value-pitch="16"
                  aria-pressed={to_string(@head_yaw_deg == 26.0 and @head_pitch_deg == 16.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↙ <%= gettext("Down-left") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="0" phx-value-pitch="18"
                  aria-pressed={to_string(@head_yaw_deg == 0.0 and @head_pitch_deg == 18.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↓ <%= gettext("Down") %></button>
                <button type="button" phx-click="look_direction" phx-value-yaw="-26" phx-value-pitch="16"
                  aria-pressed={to_string(@head_yaw_deg == -26.0 and @head_pitch_deg == 16.0)}
                  class="oira-btn-quiet !min-h-[42px] text-sm">↘ <%= gettext("Down-right") %></button>
              </div>

              <%!-- Live iseeyou-style 50 Hz Glide Sliders --%>
              <form id="showcase-teleop-form" phx-change="teleop_pose" class="grid grid-cols-2 gap-x-4 gap-y-2.5 pt-1 border-t border-hair">
                <label class="space-y-1">
                  <span class="flex justify-between font-mono text-xs text-ink-2">
                    <span><%= gettext("Head yaw") %></span><span><%= round(@head_yaw_deg) %>°</span>
                  </span>
                  <input type="range" name="teleop[yaw]" min="-38" max="38" step="2" value={round(@head_yaw_deg)} class="oira-range" />
                </label>
                <label class="space-y-1">
                  <span class="flex justify-between font-mono text-xs text-ink-2">
                    <span><%= gettext("Head pitch") %></span><span><%= round(@head_pitch_deg) %>°</span>
                  </span>
                  <input type="range" name="teleop[pitch]" min="-22" max="22" step="2" value={round(@head_pitch_deg)} class="oira-range" />
                </label>
                <label class="space-y-1">
                  <span class="flex justify-between font-mono text-xs text-ink-2">
                    <span><%= gettext("Head roll") %></span><span><%= round(@head_roll_deg) %>°</span>
                  </span>
                  <input type="range" name="teleop[roll]" min="-24" max="24" step="2" value={round(@head_roll_deg)} class="oira-range" />
                </label>
                <label class="space-y-1">
                  <span class="flex justify-between font-mono text-xs text-ink-2">
                    <span><%= gettext("Body turn") %></span><span><%= round(@body_yaw_deg) %>°</span>
                  </span>
                  <input type="range" name="teleop[body_yaw]" min="-60" max="60" step="3" value={round(@body_yaw_deg)} class="oira-range" />
                </label>
              </form>

              <%!-- Real Pollen 50 Hz Recorded Emotions (Triggered by ONNX & Human Controls — Zero Legacy Code) --%>
              <div class="pt-3 border-t border-hair space-y-2.5">
                <div class="flex items-baseline justify-between gap-2">
                  <p class="text-base font-medium text-ink">
                    <%= gettext("Pollen recorded emotions") %>
                  </p>
                  <span class="font-mono text-xs text-ink-2">
                    <%= length(@catalog_moves) %> cached · ONNX live
                  </span>
                </div>
                <div class="grid grid-cols-3 gap-2">
                  <button type="button" phx-click="play_reaction" phx-value-name="cheerful1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Cheerful") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="curious1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Curious") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="yes1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Nod") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="amazed1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Amazed") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="loving1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Warm") %></button>
                  <button type="button" phx-click="play_reaction" phx-value-name="dance1" class="oira-btn-quiet !min-h-[38px] text-sm"><%= gettext("Dance") %></button>
                </div>

                <form :if={@catalog_moves != []} id="showcase-emotion-picker" phx-submit="play_catalog_emotion" class="flex gap-2">
                  <select name="emotion" class="oira-input oira-input-mono flex-1 !min-h-[38px]">
                    <option :for={m <- @catalog_moves} value={m} selected={m == @selected_emotion}>
                      <%= m %>
                    </option>
                  </select>
                  <button type="submit" class="oira-btn-quiet !min-h-[38px] text-sm flex-none">
                    <%= gettext("Play") %>
                  </button>
                </form>
              </div>

              <button
                id="showcase-look-describe-btn"
                type="button"
                phx-click="look_and_describe"
                disabled={@thinking}
                class="oira-btn-you w-full"
              >
                <%= if @rt_status.connected?,
                  do: gettext("Look through eyes and describe (Realtime)"),
                  else: gettext("Look through eyes and describe (%{model})", model: short_model(@hf_stack.brain_model)) %>
              </button>
            </section>

            <%!-- Voice & Realtime Engine Plate (HF Free / OpenAI WS / Custom WS) --%>
            <section id="showcase-voice-stack-card" class="border-t border-rule pt-4 space-y-4">
              <div class="flex items-center justify-between gap-2">
                <div class={["pl-3", if(@rt_status.connected? or @voice_active, do: "pen-hear", else: "pen-off")]}>
                  <h2 class="text-xl font-medium text-ink"><%= gettext("Hear and speak · engine") %></h2>
                  <p class="font-mono text-xs text-ink-2">
                    <%= if @rt_status.connected? do %>
                      WS live<%= if @rt_status.last_ttfa_ms, do: " · #{@rt_status.last_ttfa_ms} ms TTFA", else: "" %>
                    <% else %>
                      <%= if @rt_config.mode == :hf_router, do: "router.huggingface.co", else: to_string(@rt_status.status) %>
                    <% end %>
                  </p>
                </div>
              </div>

              <%!-- 3-Mode Switch --%>
              <div class="oira-switch w-full grid grid-cols-3" role="group" aria-label="Voice engine mode">
                <button
                  id="voice-mode-hf-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="hf_router"
                  aria-pressed={to_string(@rt_config.mode == :hf_router)}
                >
                  HF Free
                </button>
                <button
                  id="voice-mode-openai-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="openai_realtime"
                  aria-pressed={to_string(@rt_config.mode == :openai_realtime)}
                >
                  OpenAI WS
                </button>
                <button
                  id="voice-mode-custom-btn"
                  type="button"
                  phx-click="select_voice_mode"
                  phx-value-mode="custom_realtime"
                  aria-pressed={to_string(@rt_config.mode == :custom_realtime)}
                >
                  Custom WS
                </button>
              </div>

              <%= case @rt_config.mode do %>
                <% :hf_router -> %>
                  <form id="showcase-stt-form" phx-change="select_stt_model" class="space-y-1.5">
                    <label class="font-mono text-xs text-ink-2 block"><%= gettext("Speech-to-text model") %></label>
                    <select name="stt_model" class="oira-input oira-input-mono">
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
                  <form id="showcase-openai-rt-form" phx-submit="save_realtime_config" class="space-y-3">
                    <input type="hidden" name="mode" value="openai_realtime" />
                    <input type="hidden" name="connect" value="true" />
                    <div>
                      <label class="font-mono text-xs text-ink-2 block mb-1">Realtime endpoint URL</label>
                      <input type="text" name="openai_url" value={@rt_config.openai_url} class="oira-input oira-input-mono" />
                    </div>
                    <div>
                      <label class="font-mono text-xs text-ink-2 block mb-1">
                        OpenAI API key (stored 0600 on robot)
                        <span :if={@rt_config.openai_key_configured} class="text-ink ml-1">
                          · saved (<%= @rt_config.openai_key_preview %>)
                        </span>
                      </label>
                      <input type="password" name="openai_api_key"
                        placeholder={if(@rt_config.openai_key_configured, do: "Leave blank to keep saved key", else: "sk-...")}
                        autocomplete="off"
                        class="oira-input oira-input-mono" />
                    </div>
                    <div>
                      <label class="font-mono text-xs text-ink-2 block mb-1">Voice (24 kHz PCM16)</label>
                      <select name="openai_voice" class="oira-input oira-input-mono">
                        <option :for={v <- RealtimeConfig.voices_for_mode(:openai_realtime)} value={v} selected={@rt_config.openai_voice == v}>
                          <%= v %>
                        </option>
                      </select>
                    </div>
                    <div class="flex gap-2 pt-1">
                      <button type="submit" class="oira-btn-you flex-1">
                        <%= if @rt_status.connected?, do: gettext("Reconnect OpenAI WS"), else: gettext("Connect OpenAI Realtime") %>
                      </button>
                      <button :if={@rt_status.connected?} type="button" phx-click="disconnect_realtime" class="oira-btn-quiet">
                        <%= gettext("Stop") %>
                      </button>
                    </div>
                  </form>

                <% :custom_realtime -> %>
                  <form id="showcase-custom-rt-form" phx-submit="save_realtime_config" class="space-y-3">
                    <input type="hidden" name="mode" value="custom_realtime" />
                    <input type="hidden" name="connect" value="true" />
                    <div>
                      <label class="font-mono text-xs text-ink-2 block mb-1">OpenAI-compatible WS or session URL</label>
                      <input type="text" name="custom_url" value={@rt_config.custom_url}
                        placeholder="ws://192.168.1.x:8765/v1/realtime or https://.../session"
                        class="oira-input oira-input-mono" />
                    </div>
                    <div class="grid grid-cols-2 gap-2.5">
                      <div>
                        <label class="font-mono text-xs text-ink-2 block mb-1">Sample rate</label>
                        <select name="custom_sample_rate" class="oira-input oira-input-mono">
                          <option value="16000" selected={@rt_config.custom_sample_rate == 16_000}>16 kHz (HF native)</option>
                          <option value="24000" selected={@rt_config.custom_sample_rate == 24_000}>24 kHz (OpenAI)</option>
                        </select>
                      </div>
                      <div>
                        <label class="font-mono text-xs text-ink-2 block mb-1">Voice</label>
                        <input type="text" name="custom_voice" value={@rt_config.custom_voice} class="oira-input oira-input-mono" />
                      </div>
                    </div>
                    <div>
                      <label class="font-mono text-xs text-ink-2 block mb-1">
                        Optional bearer token (blank uses HF OAuth)
                        <span :if={@rt_config.custom_key_configured} class="text-ink ml-1">
                          · saved (<%= @rt_config.custom_key_preview %>)
                        </span>
                      </label>
                      <input type="password" name="custom_api_key" placeholder="Optional API key" autocomplete="off" class="oira-input oira-input-mono" />
                    </div>
                    <div class="flex gap-2 pt-1">
                      <button type="submit" class="oira-btn-you flex-1">
                        <%= if @rt_status.connected?, do: gettext("Reconnect Custom WS"), else: gettext("Connect Custom Realtime") %>
                      </button>
                      <button :if={@rt_status.connected?} type="button" phx-click="disconnect_realtime" class="oira-btn-quiet">
                        <%= gettext("Stop") %>
                      </button>
                    </div>
                  </form>
              <% end %>

              <p :if={@rt_status.last_error} class="pen-you pl-3 font-mono text-xs text-ink break-all">
                <%= @rt_status.last_error %>
              </p>
              <p class="text-sm italic text-ink-2 leading-relaxed">
                <%= gettext("Nudge an antenna to wake it, say 'go to sleep' to rest, or return to Stock Reachy Mini OS at any time.") %>
              </p>
            </section>
          </div>
        </div>
      </main>

      <%!-- Bottom Real-Time BEAM Proof Footer (Five-lane paper-and-ink telemetry) --%>
      <footer id="showcase-beam-proof" class="border-t border-rule mt-6">
        <div class="max-w-[1360px] mx-auto px-5 sm:px-8 py-3 flex flex-wrap items-center justify-between gap-3 font-mono text-xs text-ink-2">
          <div class="flex flex-wrap items-center gap-x-5 gap-y-1.5">
            <span class={[
              "pl-2.5 font-semibold",
              if(@probe.non_blocking_ok, do: "pen-move text-ink", else: "pen-you text-ink")
            ]}>
              BEAM <%= if @probe.non_blocking_ok, do: "non-blocking", else: "busy" %>
            </span>
            <span>50 Hz IK <strong class="text-ink"><%= @probe.p50_tick_ms %> ms</strong> (p99 <%= @probe.p99_tick_ms %> ms)</span>
            <span>Gestures <strong class="text-ink"><%= @probe.gesture_engine %></strong></span>
            <span>Python on CM4 <strong class="text-ink"><%= if @probe.zero_python_on_robot, do: "0", else: "1+" %></strong></span>
            <span>Run queue <strong class="text-ink"><%= @probe.scheduler_run_queue %></strong> (<%= @probe.schedulers_online %> cores · <%= @probe.beam_processes %> procs)</span>
          </div>
          <span>oira.cc · Apache-2.0 · Reachy Mini by Pollen Robotics</span>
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
        "Eres Oira, un simpático robot compañero Reachy Mini corriendo en tiempo real sobre Elixir/OTP (BEAM) y Rust. Responde de forma cálida, natural y clara (1–5 frases cortas) lista para hablar en voz alta. Usa `inspect_beam_runtime` para dar datos reales en vivo de tus procesos, modelos y emociones ONNX, y `play_emotion` si te piden demostrar emociones. Nunca escribas acotaciones, asteriscos ni narración de acciones (*sonríe*, [feliz]); tu cuerpo físico expresa tus emociones automáticamente."
      else
        "You are Oira, a warm, curious Reachy Mini robot companion running real-time on Elixir/OTP (BEAM) and Rust. Reply naturally and clearly (1–5 short spoken sentences) ready to speak aloud. Use `inspect_beam_runtime` for real live measurements of your OTP processes, active models, and ONNX emotions, and `play_emotion` when asked to demonstrate emotions. Never output stage directions, asterisks, brackets, or action narration (*claps*, *smiles*); your physical robot body expresses your emotions automatically."
      end

    # Run Pollen's trained Rust ONNX reaction gesture policy immediately while Gemma 4 thinks
    {:ok, react_pred} = GesturePolicy.predict(prompt, :react, level: "when_sure")
    GestureDirector.perform(react_pred.move, react_pred, mode: :play, max_duration_s: 2.5, kind: :react)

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
             max_tokens: 260,
             timeout_ms: 35_000
           ) do
      clean_text = RobotConversationLoop.sanitize_for_speech(resp.text)
      tools_used = Map.get(resp.usage || %{}, "tools_used", [])
      snap_url = snap && snap[:url]
      explicit_demo? = "play_emotion" in tools_used

      # Stream per-sentence TTS + parallel DirtyCPU Rust ONNX emotion choreography
      # so each sentence starts speaking fast AND shifts physical emotion right at
      # millisecond 0 of its audio, layered with 50 Hz WAV-envelope HeadWobbler.
      caller_pid = self()
      turn_ref = make_ref()

      {tts_ms, sentences_played, used_voice, say_summary} =
        case SentenceStreamer.run_pipelined(
               stream_fn: fn on_chunk ->
                 on_chunk.(clean_text)
                 {:ok, %{text: clean_text}}
               end,
               prepare_fn: fn sentence ->
                 {:ok, pred} = GesturePolicy.predict(sentence, :say, level: "every_sentence")
                 pred
               end,
               synth_fn: fn sentence ->
                 case TTS.synthesize(sentence,
                        adapter: HFTTS,
                        model: hf_stack.tts_model,
                        voice: hf_stack.tts_voice,
                        language: lang,
                        timeout_ms: 30_000
                      ) do
                   {:ok, audio} when is_binary(audio.audio) and byte_size(audio.audio) > 0 ->
                     {:ok, audio.audio}

                   other ->
                     {:error, other}
                 end
               end,
               play_fn: fn sentence, wav, _idx, say_pred ->
                 if not explicit_demo? do
                   dir = Process.get({:showcase_gesture_dir, turn_ref}) || GestureDirector.new()
                   {chosen, next_dir} = GestureDirector.select_move(dir, say_pred, kind: :say)
                   Process.put({:showcase_gesture_dir, turn_ref}, next_dir)
                   send(caller_pid, {:showcase_say_entry, turn_ref, List.last(next_dir.history)})

                   GestureDirector.perform(chosen, say_pred || %{},
                     mode: :play,
                     max_duration_s: GestureDirector.estimate_duration_s(sentence),
                     kind: :say
                   )
                 end

                 play_wav_with_wobble(wav)
               end,
               sanitize_fn: &RobotConversationLoop.sanitize_for_speech/1
             ) do
          {:ok, metrics} ->
            entries = drain_showcase_say_entries(turn_ref, [])

            summary =
              case entries do
                [] ->
                  %{move: nil, confidence: 0.0, latency_ms: 0, source: :rust_onnx, sequence: []}

                list ->
                  last = List.last(list)
                  total_ms = Enum.reduce(list, 0.0, fn e, acc -> acc + (e[:latency_ms] || 0) end)
                  %{last | latency_ms: round(total_ms)} |> Map.put(:sequence, Enum.map(list, & &1.move))
              end

            {metrics.first_tts_ms, metrics.sentences_played, hf_stack.tts_voice, summary}

          _ ->
            {nil, 0, hf_stack.tts_voice, %{move: nil, confidence: 0.0, latency_ms: 0, source: :rust_onnx, sequence: []}}
        end

      gesture_ms = round((react_pred[:latency_ms] || 0) + (say_summary[:latency_ms] || 0))

      TurnTelemetry.record_turn(%{
        stt_ms: nil,
        ttft_ms: resp.latency_ms,
        ttfa_ms: if(tts_ms, do: resp.latency_ms + tts_ms, else: resp.latency_ms),
        llm_ms: resp.latency_ms,
        tts_ms: tts_ms,
        gesture_ms: gesture_ms,
        sentences_played: sentences_played,
        language: lang,
        vision: not is_nil(snap),
        brain_adapter: "Oira.Brain.HuggingFace",
        model: resp.model || hf_stack.brain_model,
        stt_model: hf_stack.stt_model,
        tts_model: hf_stack.tts_model,
        tts_voice: used_voice,
        react_gesture: react_pred.move,
        react_confidence: react_pred.confidence,
        say_gesture: say_summary.move,
        say_confidence: say_summary.confidence,
        gesture_source: to_string(say_summary.source)
      })

      seq_label =
        case say_summary.sequence do
          [] -> say_summary.move
          seq -> Enum.join(seq, "→")
        end

      gesture_tag = if seq_label, do: " · 🎭 #{seq_label} (#{gesture_ms}ms)", else: ""

      meta =
        if tts_ms,
          do: "#{short_model(resp.model)} #{resp.latency_ms} ms#{gesture_tag} · #{used_voice} #{tts_ms} ms",
          else: "#{short_model(resp.model)} #{resp.latency_ms} ms#{gesture_tag}"

      {:ok, clean_text, snap_url, tools_used, meta}
    end
  end

  defp play_wav_with_wobble(wav) when is_binary(wav) do
    wobble_pid =
      if safe_armed?() and safe_sleep_phase() == :awake and Process.whereis(Manager) != nil do
        HeadWobbler.start_for_wav(wav)
      else
        nil
      end

    try do
      RobotConversationLoop.play_wav_blocking(wav)
    after
      if wobble_pid, do: HeadWobbler.stop(wobble_pid)
    end
  end

  defp drain_showcase_say_entries(turn_ref, acc) do
    receive do
      {:showcase_say_entry, ^turn_ref, %{} = entry} ->
        drain_showcase_say_entries(turn_ref, [entry | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp apply_dpad_angles(yaw_deg, pitch_deg, roll_deg, body_deg) do
    if Process.whereis(Manager) do
      if yaw_deg == 0.0 and pitch_deg == 0.0 and roll_deg == 0.0 and body_deg == 0.0 do
        Manager.clear_offset(:dpad)
      else
        deg2rad = :math.pi() / 180.0

        pose = %FullBodyPose{
          head_yaw: yaw_deg * deg2rad,
          head_pitch: pitch_deg * deg2rad,
          head_roll: roll_deg * deg2rad,
          body_yaw: body_deg * deg2rad
        }

        Manager.set_offset(:dpad, pose)
      end
    end

    :ok
  end

  defp resolve_catalog_emotion(name, catalog_moves) when is_binary(name) do
    aliases = %{
      "happy" => "cheerful1",
      "curious" => "curious1",
      "nod" => "yes1",
      "excited" => "enthusiastic1",
      "amazed" => "amazed1",
      "warm" => "loving1",
      "dance" => "dance1"
    }

    preferred = Map.get(aliases, name, name)

    cond do
      preferred in catalog_moves -> preferred
      name in catalog_moves -> name
      true -> preferred
    end
  end

  defp resolve_catalog_emotion(_, _), do: "cheerful1"

  defp play_trained_emotion(name, max_dur_s) when is_binary(name) and name != "" do
    GestureDirector.perform(name, %{source: :manual, latency_ms: 0},
      mode: :play,
      max_duration_s: max_dur_s,
      kind: :manual
    )
  end

  defp play_trained_emotion(_, _), do: false

  @doc false
  def pipeline_hud(rt_config, rt_status, hf_stack, last_turn, live_gesture \\ nil) do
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
        gesture_label: hud_gesture_label(live_gesture, matching_turn),
        gesture_ms: hud_gesture_ms(live_gesture, matching_turn)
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
        gesture_label: hud_gesture_label(live_gesture, hf_turn),
        gesture_ms: hud_gesture_ms(live_gesture, hf_turn)
      }
    end
  end

  defp hud_gesture_label(%{move: move}, _turn) when is_binary(move) and move != "", do: move

  defp hud_gesture_label(_live, %{"say_gesture" => s, "react_gesture" => r})
       when is_binary(s) and is_binary(r),
       do: "#{r}→#{s}"

  defp hud_gesture_label(_live, %{"say_gesture" => s}) when is_binary(s), do: s
  defp hud_gesture_label(_live, %{"react_gesture" => r}) when is_binary(r), do: r
  defp hud_gesture_label(_, _), do: "Rust ONNX"

  defp hud_gesture_ms(%{move: m, latency_ms: ms}, _turn) when is_binary(m) and is_number(ms), do: ms
  defp hud_gesture_ms(_live, %{"gesture_ms" => ms}) when is_number(ms), do: ms
  defp hud_gesture_ms(_, _), do: nil

  defp fmt_ms(ms) when is_number(ms) and ms >= 0, do: "#{round(ms)} ms"
  defp fmt_ms(_), do: "—"

  defp append_msg(list, msg), do: (list ++ [msg]) |> Enum.take(-@max_messages)

  defp voice_phase_label(:connecting, _), do: "Connecting…"
  defp voice_phase_label(:reconnecting, _), do: "Reconnecting…"
  defp voice_phase_label(_phase, false), do: "Resting"
  defp voice_phase_label(:listening, true), do: "Listening"
  defp voice_phase_label(:capturing, true), do: "Hearing you"
  defp voice_phase_label(:thinking, true), do: "Thinking"
  defp voice_phase_label(:speaking, true), do: "Speaking"
  defp voice_phase_label(:sleeping, _), do: "Sleeping"
  defp voice_phase_label(_, true), do: "Ready"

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
