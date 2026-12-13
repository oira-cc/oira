defmodule Oira.Media.WebRTCSignaling do
  @moduledoc """
  WebRTC signaling for browser-based media streaming.

  This module provides WebRTC peer connection management for
  streaming video and audio to web browsers with ultra-low latency.

  ## Usage with Phoenix LiveView

  In your LiveView:

      def mount(_params, _session, socket) do
        if connected?(socket) do
          {:ok, signaling} = Oira.Media.WebRTCSignaling.create_session()
          socket = Oira.Media.WebRTCSignaling.attach_capture(socket, signaling)
        end
        {:ok, socket}
      end

  ## Architecture

  Uses Membrane's WebRTC plugin for:
  - ICE candidate exchange
  - SDP offer/answer negotiation
  - DTLS-SRTP encryption
  - H264 video + Opus audio

  """

  require Logger

  alias Membrane.WebRTC.Signaling

  @doc """
  Creates a new WebRTC signaling session.

  Returns a signaling struct that can be used with Membrane.WebRTC.Source/Sink.
  """
  @spec create_session() :: {:ok, Signaling.t()} | {:error, term()}
  def create_session do
    {:ok, Signaling.new()}
  end

  @doc """
  Creates a video streaming pipeline to a WebRTC peer.

  ## Options

    * `:video_source` - Source of video frames (default: test pattern)
    * `:audio_source` - Source of audio (default: silence)
    * `:signaling` - The WebRTC signaling session

  """
  @spec start_stream(Signaling.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_stream(signaling, opts \\ []) do
    pipeline_opts = [
      signaling: signaling,
      video_source: Keyword.get(opts, :video_source, :test),
      audio_source: Keyword.get(opts, :audio_source, :silence)
    ]

    Membrane.Pipeline.start_link(
      Oira.Media.WebRTCPipeline,
      pipeline_opts
    )
  end

  @doc """
  Attaches a WebRTC capture component to a LiveView socket.

  This sets up the client-side JavaScript for camera capture.
  """
  def attach_capture(socket, _signaling, _opts \\ []) do
    # This would use Membrane.WebRTC.Live.Capture
    # For now, return the socket unchanged
    Logger.debug("[WebRTCSignaling] attach_capture called")
    socket
  end

  @doc """
  Attaches a WebRTC player component to a LiveView socket.

  This sets up the client-side JavaScript for video playback.
  """
  def attach_player(socket, _signaling, _opts \\ []) do
    # This would use Membrane.WebRTC.Live.Player
    Logger.debug("[WebRTCSignaling] attach_player called")
    socket
  end
end

defmodule Oira.Media.WebRTCPipeline do
  @moduledoc """
  Membrane pipeline for WebRTC streaming.

  Sends video and audio to a WebRTC peer (browser).
  """

  use Membrane.Pipeline

  require Logger

  @impl true
  def handle_init(_ctx, opts) do
    Logger.info("[WebRTCPipeline] Initializing")

    signaling = opts[:signaling]
    video_source = opts[:video_source]
    audio_source = opts[:audio_source]

    spec = build_spec(signaling, video_source, audio_source)

    {[spec: spec], %{signaling: signaling}}
  end

  defp build_spec(signaling, _video_source, _audio_source) do
    # Simplified WebRTC pipeline - receives from browser, sends back
    # TODO: Add proper video/audio sources when ready
    [
      child(:webrtc, %Membrane.WebRTC.Source{
        signaling: signaling,
        allowed_video_codecs: :h264
      })
      |> via_out(:output, options: [kind: :video])
      |> via_in(:input, options: [kind: :video])
      |> child(:webrtc_sink, %Membrane.WebRTC.Sink{
        video_codec: :h264,
        signaling: signaling
      })
    ]
  end

  @impl true
  def handle_child_notification(notification, child, _ctx, state) do
    Logger.debug("[WebRTCPipeline] #{child}: #{inspect(notification)}")
    {[], state}
  end
end
