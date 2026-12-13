defmodule Oira.MixProject do
  use Mix.Project

  @app :oira
  @version "0.2.0"
  @source_url "https://github.com/oira-cc/oira"
  @homepage_url "https://oira.cc"

  def project do
    [
      app: @app,
      version: @version,
      homepage_url: @homepage_url,
      source_url: @source_url,
      description:
        "Oira Open Core — Real-time, non-blocking Elixir/OTP (BEAM) + Rust robotics OS for Reachy Mini Wireless.",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      releases: [{@app, host_release()}]
    ]
  end

  def application do
    [
      mod: {Oira.Application, []},
      extra_applications: [:logger, :runtime_tools, :inets, :ssl, :crypto, :public_key]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # JSON, HTTP & OpenAI/HF Realtime WebSocket client
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"},
      {:mint_web_socket, "~> 1.0"},

      # Web interface — Phoenix 1.8 + LiveView 1.2 + Bandit
      {:bandit, "~> 1.15"},
      {:phoenix, "~> 1.8.18"},
      {:phoenix_live_view, "~> 1.2.16"},
      {:phoenix_html, "~> 4.4"},
      {:websock_adapter, "~> 0.5"},
      {:phoenix_live_reload, "~> 1.7", only: :dev},
      {:cors_plug, "~> 3.0"},

      # Assets & i18n
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:gettext, "~> 1.1"},

      # Telemetry
      {:telemetry, "~> 1.4"},
      {:telemetry_metrics, "~> 1.2"},
      {:telemetry_poller, "~> 1.3"},

      # Hardware bus & native Rust NIFs (6-DOF Stewart IK + ONNX Gesture Policy)
      {:circuits_uart, "~> 1.7"},
      {:rustler, "~> 0.38"},

      # Real-time 30 fps WebRTC Live Eyes (Membrane)
      {:membrane_core, "~> 1.3"},
      {:membrane_webrtc_plugin, "~> 0.26.8"},
      {:membrane_portaudio_plugin, "~> 0.19.6"},
      {:membrane_opus_plugin, "~> 0.21"},
      {:membrane_rtp_opus_plugin, "~> 0.10.3"},
      {:membrane_raw_audio_format, "~> 0.12.3"},
      {:membrane_h264_ffmpeg_plugin, "~> 0.32"},
      {:membrane_h26x_plugin, "~> 0.11"},
      {:membrane_rtp_h264_plugin, "~> 0.20.7"},
      {:membrane_rtp_plugin, "~> 0.31"},
      {:membrane_udp_plugin, "~> 0.14.4"},
      {:membrane_file_plugin, "~> 0.17.5"},
      {:membrane_mp4_plugin, "~> 0.37"},
      {:membrane_tee_plugin, "~> 0.12.0"},
      {:membrane_realtimer_plugin, "~> 0.11"},

      # Testing
      {:lazy_html, ">= 0.1.16", only: :test},
      {:mox, "~> 1.3", only: :test},
      {:stream_data, "~> 1.4", only: [:dev, :test]}
    ]
  end

  defp host_release do
    [
      overwrite: true,
      include_erts: true,
      strip_beams: Mix.env() == :prod,
      steps: [:assemble],
      applications: [
        runtime_tools: :permanent
      ]
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["tailwind oira", "esbuild oira"],
      "assets.deploy": [
        "tailwind oira --minify",
        "esbuild oira --minify",
        "phx.digest"
      ],
      test: ["test --no-start"]
    ]
  end
end
