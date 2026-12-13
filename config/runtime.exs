import Config

if config_env() == :prod do
  host = System.get_env("PHX_HOST") || "localhost"
  port = String.to_integer(System.get_env("PORT") || "6767")
  https_port = String.to_integer(System.get_env("HTTPS_PORT") || "6768")
  keyfile = System.get_env("SSL_KEY_PATH") || "priv/cert/selfsigned_key.pem"
  certfile = System.get_env("SSL_CERT_PATH") || "priv/cert/selfsigned.pem"

  base_endpoint = [
    server: true,
    check_origin: :conn,
    url: [host: host, port: port, scheme: "http"],
    http: [ip: {0, 0, 0, 0}, port: port]
  ]

  endpoint_cfg =
    if File.exists?(keyfile) and File.exists?(certfile) do
      base_endpoint ++
        [
          https: [
            ip: {0, 0, 0, 0},
            port: https_port,
            cipher_suite: :strong,
            keyfile: keyfile,
            certfile: certfile
          ]
        ]
    else
      base_endpoint
    end

  config :oira, Oira.Bridge.Endpoint, endpoint_cfg
end

secret_key_base =
  case {config_env(), System.get_env("SECRET_KEY_BASE")} do
    {_, value} when is_binary(value) and byte_size(value) >= 64 ->
      value

    {:prod, _} ->
      raise """
      environment variable SECRET_KEY_BASE is missing (or shorter than 64 bytes).
      Generate one with: mix phx.gen.secret
      """

    {_dev_or_test, _} ->
      Base.encode64(:crypto.strong_rand_bytes(64))
  end

config :oira, Oira.Bridge.Endpoint, secret_key_base: secret_key_base

config :oira, robot_name: System.get_env("REACHY_NAME", "oira")

if System.get_env("OIRA_EDITION") == "showcase" do
  config :oira, edition: :showcase
end

if System.get_env("OIRA_HANDS_FREE_VOICE") in ["true", "1"] do
  config :oira, hands_free_voice: true
end

brain_updates =
  []
  |> then(fn acc ->
    case System.get_env("OIRA_BRAIN_ADAPTER") do
      "huggingface" -> Keyword.put(acc, :adapter, Oira.Brain.HuggingFace)
      "mock" -> Keyword.put(acc, :adapter, Oira.Brain.Mock)
      _ -> acc
    end
  end)
  |> then(fn acc ->
    case System.get_env("OIRA_HF_BRAIN_MODEL") || System.get_env("OIRA_BRAIN_MODEL") do
      model when is_binary(model) and model != "" -> Keyword.put(acc, :hf_model, model)
      _ -> acc
    end
  end)

if brain_updates != [] do
  existing_brain = Application.get_env(:oira, :brain, [])
  config :oira, :brain, Keyword.merge(existing_brain, brain_updates)
end

vp_existing = Application.get_env(:oira, :voice_pipeline, [])

vp_updated =
  vp_existing
  |> then(fn vp ->
    case System.get_env("OIRA_STT_ADAPTER") do
      "huggingface" -> Keyword.put(vp, :stt_adapter, Oira.Voice.STT.HuggingFace)
      "echo" -> Keyword.put(vp, :stt_adapter, Oira.Voice.STT.Echo)
      _ -> vp
    end
  end)
  |> then(fn vp ->
    case System.get_env("OIRA_TTS_ADAPTER") do
      "huggingface" -> Keyword.put(vp, :tts_adapter, Oira.Voice.TTS.HuggingFace)
      "silent" -> Keyword.put(vp, :tts_adapter, Oira.Voice.TTS.Silent)
      _ -> vp
    end
  end)
  |> then(fn vp ->
    case System.get_env("OIRA_TTS_SPEAKER") do
      "robot" -> Keyword.put(vp, :speaker, :robot)
      "browser" -> Keyword.put(vp, :speaker, :browser)
      "both" -> Keyword.put(vp, :speaker, :both)
      _ -> vp
    end
  end)
  |> then(fn vp ->
    stt_cfg = Keyword.get(vp, :stt, [])

    stt_cfg =
      case System.get_env("OIRA_HF_STT_MODEL") || System.get_env("OIRA_STT_MODEL") do
        model when is_binary(model) and model != "" -> Keyword.put(stt_cfg, :hf_model, model)
        _ -> stt_cfg
      end

    if stt_cfg != [], do: Keyword.put(vp, :stt, stt_cfg), else: vp
  end)
  |> then(fn vp ->
    tts_cfg = Keyword.get(vp, :tts, [])

    tts_cfg =
      case System.get_env("OIRA_HF_TTS_MODEL") || System.get_env("OIRA_TTS_MODEL") do
        model when is_binary(model) and model != "" -> Keyword.put(tts_cfg, :hf_model, model)
        _ -> tts_cfg
      end

    tts_cfg =
      case System.get_env("OIRA_HF_TTS_VOICE") || System.get_env("OIRA_TTS_VOICE") do
        voice when is_binary(voice) and voice != "" -> Keyword.put(tts_cfg, :voice, voice)
        _ -> tts_cfg
      end

    if tts_cfg != [], do: Keyword.put(vp, :tts, tts_cfg), else: vp
  end)

if vp_updated != vp_existing do
  config :oira, :voice_pipeline, vp_updated
end

case System.get_env("OIRA_AUTO_ARM") do
  "false" -> config :oira, auto_arm_on_start: false
  "0" -> config :oira, auto_arm_on_start: false
  "true" -> config :oira, auto_arm_on_start: true
  "1" -> config :oira, auto_arm_on_start: true
  _ -> :ok
end

case System.get_env("OIRA_BACKEND") do
  "hardware" -> config :oira, backend: :hardware
  "mock" -> config :oira, backend: :mock
  _ -> :ok
end

if port = System.get_env("OIRA_DYNAMIXEL_PORT") do
  existing = Application.get_env(:oira, :dynamixel, [])
  config :oira, dynamixel: Keyword.put(existing, :port, port)
end
