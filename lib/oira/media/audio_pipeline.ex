defmodule Oira.Media.AudioPipeline do
  @moduledoc """
  Bidirectional audio streaming using Membrane Framework.

  Handles:
  - Microphone input → Opus encoding → Network (WebRTC/RTP)
  - Network → Opus decoding → Speaker output

  ## Architecture

  ```
  INPUT (Microphone):
  PortAudio Source → Opus Encoder → RTP Payloader → UDP Sink

  OUTPUT (Speaker):
  UDP Source → RTP Depayloader → Opus Decoder → PortAudio Sink
  ```

  ## Configuration

  - Sample rate: 16kHz (optimized for voice)
  - Channels: 1 (mono)
  - Codec: Opus (low latency mode)

  """

  use Membrane.Pipeline

  require Logger

  alias Membrane.{RTP, UDP}

  @type config :: %{
          audio_sample_rate: pos_integer(),
          client_ip: :inet.ip_address(),
          audio_port: pos_integer()
        }

  def start_link(config) do
    Logger.info("[AudioPipeline] Starting Membrane audio pipeline")
    Membrane.Pipeline.start_link(__MODULE__, config)
  end

  @impl true
  def handle_init(_ctx, config) do
    Logger.info("[AudioPipeline] Initializing with config: #{inspect(config)}")

    # Build the audio capture and streaming pipeline
    spec = build_audio_spec(config)

    {[spec: spec], %{config: config}}
  end

  @impl true
  def handle_child_notification(notification, child, _ctx, state) do
    Logger.debug("[AudioPipeline] Notification from #{child}: #{inspect(notification)}")
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(:audio_sink, :input, _ctx, state) do
    Logger.info("[AudioPipeline] Audio stream ended")
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(_element, _pad, _ctx, state) do
    {[], state}
  end

  # Build the Membrane pipeline specification
  defp build_audio_spec(config) do
    {ip1, ip2, ip3, ip4} = config.client_ip

    [
      # Audio capture from microphone
      child(:mic_source, %Membrane.PortAudio.Source{
        sample_format: :s16le,
        sample_rate: config.audio_sample_rate,
        channels: 1,
        # Use default input device
        device_id: :default
      })

      # Encode to Opus for efficient transmission
      |> child(:opus_encoder, %Membrane.Opus.Encoder{
        application: :voip,
        bitrate: 32_000
      })

      # Package for RTP transport
      |> child(:rtp_payloader, RTP.Opus.Payloader)

      # Multiplex into RTP stream
      |> child(:rtp_muxer, Membrane.RTP.Muxer)

      # Send over UDP
      |> child(:audio_sink, %UDP.Sink{
        destination_port_no: config.audio_port,
        destination_address: {ip1, ip2, ip3, ip4}
      })
    ]
  end

  @doc """
  Adds a speaker output pipeline for receiving audio.

  Call this when a client connects and wants to send audio to the robot.
  """
  def add_speaker_output(pipeline_pid, listen_port) do
    spec = [
      # Receive RTP packets
      child(:speaker_source, %UDP.Source{
        local_port_no: listen_port
      })

      # Demux RTP
      |> child(:rtp_demuxer, Membrane.RTP.Demuxer)

      # Depacketize Opus
      |> child(:rtp_depayloader, RTP.Opus.Depayloader)

      # Decode Opus to raw audio
      |> child(:opus_decoder, Membrane.Opus.Decoder)

      # Output to speaker
      |> child(:speaker_sink, %Membrane.PortAudio.Sink{
        device_id: :default,
        latency: :low
      })
    ]

    Membrane.Pipeline.call(pipeline_pid, {:add_spec, spec})
  end
end
