---
title: Oira Live Launcher
emoji: ⚡
colorFrom: indigo
colorTo: green
sdk: static
pinned: false
license: apache-2.0
short_description: Launch Oira Live (BEAM+Rust OS) side-by-side on Reachy Mini
tags:
  - reachy_mini
  - reachy_mini_python_app
---

# Oira Live Launcher (`oira.cc`)

Install and launch **Oira Live** — the Apache-2.0 open-core, real-time, non-blocking **Elixir/OTP (BEAM) + Rust** robotics OS and conversation app for Reachy Mini Wireless — directly from the standard Reachy Mini app with **zero SSH and zero terminal commands**.

## What It Runs Concurrently (Zero Python at Runtime)

- **50 Hz 6-DOF Stewart IK & 9-motor Dynamixel SyncWrite** (native Rust NIF)
- **30 fps Hardware H.264 WebRTC Live Eyes** (Membrane Framework)
- **Native Rust ONNX Gesture Policy (`HuggingFaceM4/reachy-gestures`)** (~35 ms on DirtyCPU)
- **Hugging Face Cloud Voice + Vision + MCP** (Cohere Transcribe + Gemma 4 Vision + Qwen3-TTS Aiden + Pollen MCP Tool Spaces)
- **Live BEAM Non-Blocking Proof HUD** (`p99 ~21 ms` scheduler jitter)

## 100% Non-Destructive Side-by-Side Coexistence

- Never uninstalls or modifies `/venvs/mini_daemon`, `reachy-mini-bluetooth.service`, or any system package.
- Downloads a strictly **SHA-256 verified** prebuilt `aarch64` release from [`oira-cc/oira-models`](https://huggingface.co/oira-cc/oira-models) into `/home/pollen/oira-beam`.
- Never switches OS automatically — handoff runs **only** when you explicitly click **Launch Oira Live**.
- Return to Stock Reachy Mini OS anytime in **1 click** (**↩ Stock Reachy OS** in the top bar, or reboot).

Learn more at [oira.cc](https://oira.cc).
