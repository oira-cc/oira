<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/oira-lockup-on-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/oira-lockup.png" />
    <img alt="Oira" src="docs/assets/oira-lockup.png" width="240" />
  </picture>
</p>

<p align="center">
  <strong>Give AI a real-time body — without dropping a frame, a word, or a gesture.</strong>
</p>

<p align="center">
  <img alt="Oira — An open operating system for Reachy Mini" src="docs/assets/oira-banner-1280x640.png" width="100%" />
</p>

Oira is an open-core **Elixir/OTP (BEAM) + Rust** robotics operating system and live conversation app for **Pollen Robotics' Reachy Mini Wireless**. It runs **five concurrent real-time loops** natively on the robot's Raspberry Pi CM4 with **zero Python on the robot** and **100% side-by-side coexistence** with Pollen's stock OS.

- Website: [oira.cc](https://oira.cc)
- Reachy Mini App Store Launcher: [huggingface.co/spaces/oira-cc/oira_launcher](https://huggingface.co/spaces/oira-cc/oira_launcher)
- Prebuilt `aarch64` Releases: [huggingface.co/oira-cc/oira-models](https://huggingface.co/oira-cc/oira-models)

---

## Why BEAM + Rust on Reachy Mini?

On a Raspberry Pi CM4, traditional single-threaded Python robotics loops contend over the GIL when live camera streaming, expressive gesture playback, speech, and 50 Hz motor control run together.

Oira runs every loop concurrently across preemptive BEAM schedulers and native Rust NIFs:

| Real-Time Loop | Runtime | Implementation |
|---|---|---|
| **50 Hz 6-DOF Stewart IK & 9 Motors** | Native Rust NIF (`reachy_kinematics_nif`) + BEAM | `lib/oira/body.ex`, `lib/oira/motion/manager.ex`, `native/reachy_kinematics_nif/` |
| **30 fps Live Eyes (H.264 WebRTC)** | Membrane Framework | `lib/oira/media/video_pipeline.ex` |
| **Per-Sentence Rust ONNX Emotions (`~75 ms`)** | Native Rust ONNX (`reachy_gestures_nif`) + `GestureDirector` | `lib/oira/voice/gesture_policy.ex`, `lib/oira/voice/gesture_director.ex`, `native/reachy_gestures_nif/` |
| **4-Mic XMOS DOA & Streaming Voice** | Pure Elixir ALSA + USBDEVFS + `SentenceStreamer` | `lib/oira/voice/robot_conversation_loop.ex`, `lib/oira/voice/xmos_doa.ex` |
| **Pluggable Cloud & Realtime WS AI** | Pure Elixir `Req` HTTP/2 SSE + `Mint.WebSocket` | `Qwen3-ASR` + `Gemma 4 Vision` + `Qwen3-TTS (Aiden)` + OpenAI / Custom Realtime WS + Pollen MCP Tool Spaces |
| **Safe Live BEAM/OTP Self-Introspection** | Read-only allowlisted OTP inspector + `play_emotion` | `lib/oira/tools/beam_introspect.ex` |
| **Physical-Presence Spoken Pairing & Sleep** | Acoustic room-only PIN + smooth min-jerk wake/sleep | `lib/oira/access/spoken_pin.ex`, `lib/oira/sleep.ex`, `lib/oira/antenna_touch_detector.ex` |
| **Fullscreen Live Telemetry HUD** | Phoenix LiveView 1.2 (`oira.cc` light & dark) | `lib/oira_web/live/showcase_live.ex` |

---

## 60-Second Install on Reachy Mini Wireless

1. Open your Reachy Mini dashboard and install **`oira-cc/oira_launcher`** from Hugging Face Spaces (source in [`apps/oira-hf-launcher/`](apps/oira-hf-launcher/)).
2. Click **Download & Install Oira Live** (verifies SHA-256 against [`oira-cc/oira-models`](https://huggingface.co/oira-cc/oira-models)), then click **Launch Oira Live**.
3. Click **Sign in with Hugging Face** once — voice, vision, per-sentence Rust ONNX gestures, and Pollen MCP Tool Spaces activate immediately (or switch to **OpenAI / Custom Realtime WebSocket** live in one click).
4. Pairing a second device in the room? Click **Ask Oira to speak a 6-digit PIN** on `/access` — Oira reads a single-use code aloud through its own speaker (never shown on screen or logged).
5. Click **Return to Stock Reachy Mini OS** anytime to hand control right back to Pollen's daemon with zero modification to Bluetooth, calibration, or stock apps.

---

## Things to Try Right Away (Voice or Chat)

Open **Live Eyes** (`30 fps H.264 WebRTC`) and **Fullscreen HUD** so you can watch the 50 Hz Stewart IK latency (`p50`/`p99`), Rust ONNX emotions, and active models update in real time while talking or pasting any of these prompts:

### 1. Live BEAM / OTP Self-Introspection (Real-Time Elixir Actor Proof)
Oira exposes a strictly read-only, allowlisted `inspect_beam_runtime` tool (zero dynamic atoms, zero secrets or GenServer state reads) so you can explore Elixir/OTP directly with your robot:

- **Overview & Concurrency:**
  > *"Inspect your live BEAM runtime and active models right now. How many Elixir actor processes are running, what is your 50 Hz Stewart IK tick latency, and why is this different from a single-threaded Python app with a GIL?"*
- **Supervision Tree & Fault Isolation:**
  > *"Show me your `Oira.Supervisor` supervision tree and list the supervised children guarding your motors, audio, and camera."*
- **Process-Level Inspection:**
  > *"Inspect `Oira.Motion.Manager` and `Oira.Voice.RobotConversationLoop` — what are their mailbox lengths, memory usage, and reductions?"*
- **Distributed Erlang & Actor Model:**
  > *"Explain how your BEAM actor model and distributed Erlang work using your own live VM stats."*

### 2. Rust ONNX Emotions & Live Physical Choreography (`play_emotion`)
Oira runs `HuggingFaceM4/reachy-gestures` natively in Rust on BEAM Dirty CPU schedulers (~75 ms) and choreographs a distinct 50 Hz Pollen emotion per spoken sentence layered with audio-synced head/antenna motion:

- **Explore the Trained ONNX Catalog:**
  > *"Inspect your ONNX emotions — how many trained `say` and `react` labels do you run in Rust, and how many Pollen 50 Hz motions are cached on the robot?"*
- **Live Emotion & Dance Sequence:**
  > *"Call `play_emotion` to physically demonstrate `amazed1`, `laughing2`, and `dance1` in sequence while describing each one!"*
- **Spanish (Bilingual EN / ES):**
  > *"Inspecciona tu runtime BEAM y tus emociones ONNX ahora mismo, dime cuántos procesos de Elixir tienes activos y muéstrame `curious1` y `cheerful1`."*

### 3. Vision, MCP Tool Spaces & Physical-Presence Pairing
- **Live Vision (`look_at_camera`):** *"Look at what I'm holding and describe it in two sentences."*
- **Pollen MCP Tool Spaces:** Toggle `pollen-robotics/reachy-mini-weather-tool` or `reachy-mini-search-tool` ON in the Tools drawer and ask *"What's the weather in Paris right now?"*
- **Room-Only Spoken Pairing PIN:** Open `/access` from another phone, tablet, or laptop on your Wi-Fi and click **Ask Oira to speak a 6-digit PIN** — Reachy Mini reads a single-use code aloud in the room (AI voice or offline `espeak-ng`, never shown on screen or logged).
- **Antennas Sleep & Wake:** Say *"Go to sleep"* / *"A dormir"* to tuck smoothly into sleep posture, then gently touch or wiggle an antenna to wake back up into continuous 50 Hz breathing.

---

## Building from Source (Reproducible Release)

This repository builds the exact same release published to `oira-cc/oira-models`.

### Local Development & Tests (No Hardware Required)

```bash
mix deps.get
mix compile
mix test
```

### Production Release on Reachy Mini Wireless (`linux-aarch64`)

```bash
export MIX_ENV=prod
mix deps.get --only prod
mix assets.deploy
mix release --overwrite
```

---

## License

Licensed under the **Apache License 2.0** — see [LICENSE.md](LICENSE.md) and [ATTRIBUTION.md](ATTRIBUTION.md).
Built with respect for [Pollen Robotics](https://www.pollen-robotics.com/) (Reachy Mini hardware design CC BY-NC-SA) and the [Hugging Face](https://huggingface.co/) open-source community.
