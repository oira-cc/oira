import Config

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :motor_id, :joint]

config :logger, level: :info

config :oira,
  robot_name: "oira",
  edition: :showcase,
  profile: :robot,
  control_rate_hz: 50,
  enable_safety_limits: true,
  auto_disarm_on_error: true,
  auto_arm_on_start: false,
  watchdog_timeout_ms: nil,
  dynamixel: [
    port: "/dev/ttyAMA3",
    baudrate: 1_000_000,
    protocol_version: 2.0
  ],
  motors: %{
    body_yaw: %{id: 10, model: :xc330_m288, offset: 0, pid: {200, 0, 0}},
    stewart_1: %{id: 11, model: :xl330_m288, offset: 1024, pid: {300, 0, 0}},
    stewart_2: %{id: 12, model: :xl330_m288, offset: 1024, pid: {300, 0, 0}},
    stewart_3: %{id: 13, model: :xl330_m288, offset: -1024, pid: {300, 0, 0}},
    stewart_4: %{id: 14, model: :xl330_m288, offset: -1024, pid: {300, 0, 0}},
    stewart_5: %{id: 15, model: :xl330_m288, offset: 1024, pid: {300, 0, 0}},
    stewart_6: %{id: 16, model: :xl330_m288, offset: -1024, pid: {300, 0, 0}},
    antenna_right: %{id: 17, model: :xl330_m077, offset: 0, pid: {200, 0, 0}},
    antenna_left: %{id: 18, model: :xl330_m077, offset: 0, pid: {200, 0, 0}}
  },
  stewart_platform: [
    base_radius: 0.05,
    platform_radius: 0.03,
    neutral_height: 0.07,
    min_leg_length: 0.055,
    max_leg_length: 0.085
  ],
  limits: %{
    body_yaw: {-2.79, 2.79},
    head_x: {-0.02, 0.02},
    head_y: {-0.02, 0.02},
    head_z: {0.05, 0.09},
    head_roll: {-0.70, 0.70},
    head_pitch: {-0.70, 0.70},
    head_yaw: {-3.14, 3.14},
    antenna_left: {-0.79, 0.79},
    antenna_right: {-0.79, 0.79}
  },
  kinematics: Oira.Kinematics.ReachyMini

config :oira, :voice_pipeline,
  stt_adapter: Oira.Voice.STT.HuggingFace,
  tts_adapter: Oira.Voice.TTS.HuggingFace,
  stt: [
    hf_model: "CohereLabs/cohere-transcribe-03-2026",
    language: "auto"
  ],
  tts: [
    hf_model: "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
    voice: "Aiden"
  ]

config :oira, :brain,
  adapter: Oira.Brain.HuggingFace,
  hf_model: "google/gemma-4-26B-A4B-it"

config :oira, Oira.Bridge.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: OiraWeb.ErrorHTML, json: Oira.Bridge.ErrorJSON],
    layout: false
  ],
  pubsub_server: Oira.PubSub,
  live_view: [signing_salt: "OzBJUnwgr1wkMCtODyn15RGRbDdXhs3P"]

config :phoenix, :json_library, Jason
config :oira, Oira.Access, enforce: true

config :esbuild,
  version: "0.25.4",
  oira: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :tailwind,
  version: "4.1.12",
  oira: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

import_config "#{config_env()}.exs"
