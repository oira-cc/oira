import Config

config :logger, level: :warning

config :oira,
  backend: :mock,
  dynamixel: [
    port: :mock,
    baudrate: 1_000_000,
    protocol_version: 2.0
  ]

config :oira, Oira.Bridge.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  server: false

config :oira, Oira.Access,
  enforce: true,
  data_dir: Path.join(System.tmp_dir!(), "oira_open_core_access_test_#{System.pid()}")

config :oira, Oira.Voice.TurnTelemetry,
  data_dir: Path.join(System.tmp_dir!(), "oira_open_core_telemetry_test_#{System.pid()}")

config :oira,
  gesture_onnx_enabled: false,
  uart_module: Oira.Protocol.MockUART,
  kinematics_module: Oira.Kinematics.MockStewart
