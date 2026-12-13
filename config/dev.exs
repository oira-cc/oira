import Config

config :oira,
  backend: :mock,
  auto_arm_on_start: false

config :oira, Oira.Bridge.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 6767],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64)),
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:oira, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:oira, ~w(--watch)]}
  ]

config :oira, dev_routes: true
config :logger, :console, format: "[$level] $message\n"
config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime
