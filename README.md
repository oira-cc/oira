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
