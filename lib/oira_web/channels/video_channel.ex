defmodule OiraWeb.VideoChannel do
  @moduledoc """
  Phoenix Channel for video WebRTC signaling.

  Manages the VideoPipeline and WebRTC connection for video streaming.
  Browser connects here, channel starts pipeline, pipeline sends video via WebRTC.

  ## Flow

  1. Browser joins "video:lobby"
  2. Browser sends "start_session"
  3. Channel starts VideoPipeline with WebRTC sink
  4. Pipeline generates SDP offer → channel sends to browser
  5. Browser sends SDP answer → channel forwards to pipeline
  6. ICE candidates exchanged
  7. Video streams!

  """

  use Phoenix.Channel

  require Logger

  alias Membrane.WebRTC.Signaling

  @impl true
  def join("video:lobby", params, socket) do
    session_key = socket.assigns[:user_id] || socket.id || :erlang.unique_integer([:positive]) |> to_string()
    pubsub_topic = params["pubsub_topic"] || "video:iseeyou:#{session_key}"

    Logger.info("[VideoChannel] Client joined video:lobby, session_key: #{session_key}")

    # Create signaling channel for WebRTC
    signaling = Signaling.new()
    :ok = Signaling.register_peer(signaling, message_format: :json_data)

    socket =
      socket
      |> assign(:signaling, signaling)
      |> assign(:pipeline, nil)
      |> assign(:session_key, session_key)
      |> assign(:pubsub_topic, pubsub_topic)

    {:ok, %{session_id: session_key}, socket}
  end

  @impl true
  def handle_in("start_session", params, socket) do
    pubsub_topic = params["pubsub_topic"] || socket.assigns.pubsub_topic
    signaling = socket.assigns.signaling

    Logger.info("[VideoChannel] Starting video session")
    Logger.info("[VideoChannel]   pubsub_topic: #{pubsub_topic}")
    Logger.info("[VideoChannel]   signaling: #{inspect(signaling)}")

    # Start pipeline directly (like VoiceChannel does) - NOT via supervisor
    # This ensures signaling is properly connected
    opts = %{
      webrtc_signaling: signaling,
      pubsub_topic: pubsub_topic
    }

    # Use Membrane.Pipeline.start() NOT start_link()
    # This returns {:ok, supervisor, pipeline} and keeps pipeline unlinked from channel
    case Membrane.Pipeline.start(Oira.Media.VideoPipeline, opts) do
      {:ok, _supervisor, pipeline} ->
        Logger.info("[VideoChannel] Pipeline started: #{inspect(pipeline)}")
        Process.monitor(pipeline)
        socket = assign(socket, :pipeline, pipeline)
        {:reply, {:ok, %{status: "started"}}, socket}

      {:error, reason} ->
        Logger.error("[VideoChannel] Failed to start pipeline: #{inspect(reason)}")
        {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  @impl true
  def handle_in("video_answer", %{"sdp" => sdp}, socket) do
    Logger.info("[VideoChannel] Received SDP answer from browser")
    msg = %{"type" => "sdp_answer", "data" => %{"type" => "answer", "sdp" => sdp}}
    :ok = Signaling.signal(socket.assigns.signaling, msg)
    {:noreply, socket}
  end

  @impl true
  def handle_in("video_ice", candidate, socket) do
    Logger.debug("[VideoChannel] Received ICE candidate from browser")
    msg = %{
      "type" => "ice_candidate",
      "data" => %{
        "candidate" => candidate["candidate"],
        "sdpMid" => candidate["sdpMid"],
        "sdpMLineIndex" => candidate["sdpMLineIndex"]
      }
    }
    :ok = Signaling.signal(socket.assigns.signaling, msg)
    {:noreply, socket}
  end

  @impl true
  def handle_in("stop_session", _params, socket) do
    Logger.info("[VideoChannel] Stopping video session")

    if socket.assigns[:pipeline] do
      try do
        Oira.Media.VideoPipeline.terminate(socket.assigns.pipeline)
      catch
        :exit, _ -> :ok
      end
    end

    {:reply, {:ok, %{status: "stopped"}}, assign(socket, :pipeline, nil)}
  end

  @impl true
  def handle_in(event, payload, socket) do
    Logger.warning("[VideoChannel] Unknown event: #{event}, payload: #{inspect(payload, limit: 200)}")
    {:noreply, socket}
  end

  # Handle signaling messages from Membrane WebRTC
  @impl true
  def handle_info({:membrane_webrtc_signaling, _pid, message, _metadata}, socket) do
    Logger.info("[VideoChannel] Signaling message: #{inspect(message, limit: 200)}")

    case message do
      %{"type" => "sdp_offer", "data" => data} ->
        Logger.info("[VideoChannel] Sending SDP offer to browser")
        push(socket, "video_offer", %{sdp: data["sdp"]})

      %{"type" => "ice_candidate", "data" => candidate} ->
        push(socket, "video_ice", candidate)

      _ ->
        Logger.debug("[VideoChannel] Unknown signaling: #{inspect(message)}")
    end

    {:noreply, socket}
  end

  # Pipeline terminated
  def handle_info({:DOWN, _ref, :process, pid, reason}, socket) do
    if socket.assigns[:pipeline] == pid do
      Logger.info("[VideoChannel] Pipeline terminated: #{inspect(reason)}")
      {:noreply, assign(socket, :pipeline, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Logger.debug("[VideoChannel] Unhandled message: #{inspect(msg, limit: 200)}")
    {:noreply, socket}
  end

  @impl true
  def terminate(reason, socket) do
    Logger.info("[VideoChannel] Terminating: #{inspect(reason)}")

    # Clean up pipeline
    if socket.assigns[:pipeline] do
      try do
        Oira.Media.VideoPipeline.terminate(socket.assigns.pipeline)
      catch
        :exit, _ -> :ok
      end
    end

    # Close signaling
    if socket.assigns[:signaling] do
      try do
        Signaling.close(socket.assigns.signaling)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end
end
