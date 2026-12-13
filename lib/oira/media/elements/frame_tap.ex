defmodule Oira.Media.Elements.FrameTap do
  @moduledoc """
  Membrane filter that taps video stream for CV processing.

  ## Architecture

  Passthrough filter that periodically broadcasts keyframes for face detection.
  Parses H264 NALUs to find complete keyframes (SPS + PPS + IDR) that can be
  decoded as standalone units.

  ## H264 NALU Types

  - 7 = SPS (Sequence Parameter Set) - required for decode
  - 8 = PPS (Picture Parameter Set) - required for decode
  - 5 = IDR slice (keyframe) - self-contained, decodable

  ## Pipeline Position

      source → parser → frame_tap → webrtc_sink

  """

  use Membrane.Filter

  require Logger

  import Bitwise

  alias Membrane.H264

  # H264 NALU types
  @nalu_sps 7
  @nalu_pps 8
  @nalu_idr 5
  @latest_keyframe_key {__MODULE__, :latest_keyframe}

  @doc """
  Return the latest complete H.264 IDR keyframe cached by a live `FrameTap`
  if captured within `max_age_ms` (default 4 000 ms), or `:none`.
  """
  @spec latest_keyframe(pos_integer()) :: {:ok, binary()} | :none
  def latest_keyframe(max_age_ms \\ 4_000) do
    case :persistent_term.get(@latest_keyframe_key, nil) do
      {bin, ts_ms} when is_binary(bin) and is_integer(ts_ms) ->
        if System.monotonic_time(:millisecond) - ts_ms <= max_age_ms, do: {:ok, bin}, else: :none

      _ ->
        :none
    end
  end

  def_input_pad :input,
    flow_control: :auto,
    accepted_format: %H264{alignment: alignment} when alignment in [:au, :nalu]

  def_output_pad :output,
    flow_control: :auto,
    accepted_format: %H264{alignment: alignment} when alignment in [:au, :nalu]

  def_options interval_ms: [
    spec: pos_integer(),
    default: 200,
    description: "Interval between frame broadcasts (ms)"
  ],
  pubsub_topic: [
    spec: String.t(),
    default: "video:frames",
    description: "PubSub topic for frame broadcasts"
  ]

  @impl true
  def handle_init(_ctx, opts) do
    # Initialize last_broadcast to allow immediate first broadcast
    # Subtract interval so first keyframe is broadcast immediately
    now = System.monotonic_time(:millisecond)

    state = %{
      interval_ms: opts.interval_ms,
      pubsub_topic: opts.pubsub_topic,
      last_broadcast: now - opts.interval_ms - 1,
      frame_count: 0,
      broadcast_count: 0,
      # Store latest SPS and PPS for keyframe assembly
      sps: nil,
      pps: nil,
      width: 1280,
      height: 720
    }

    Logger.info("[FrameTap] Initialized (interval: #{opts.interval_ms}ms, monotonic: #{now})")
    {[], state}
  end

  @impl true
  def handle_stream_format(:input, %H264{width: w, height: h} = format, _ctx, state) do
    Logger.info("[FrameTap] Stream format: #{w}x#{h}")
    state = %{state | width: w, height: h}
    {[stream_format: {:output, format}], state}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    now = System.monotonic_time(:millisecond)
    payload = buffer.payload

    # Log every 100 frames
    state = if rem(state.frame_count, 100) == 0 and state.frame_count > 0 do
      Logger.info("[FrameTap] Processed #{state.frame_count} NALUs, broadcast #{state.broadcast_count} keyframes")
      state
    else
      state
    end

    # Debug first 5 NALUs to understand format
    if state.frame_count < 5 do
      bytes = :binary.part(payload, 0, min(byte_size(payload), 8))
      hex = bytes |> :binary.bin_to_list() |> Enum.map(&Integer.to_string(&1, 16)) |> Enum.join(" ")
      Logger.info("[FrameTap] NALU ##{state.frame_count} first bytes: #{hex} (size: #{byte_size(payload)})")
    end

    # Parse NALU type and update state
    state = case parse_nalu_type(payload) do
      {:ok, @nalu_sps} ->
        %{state | sps: payload, frame_count: state.frame_count + 1}

      {:ok, @nalu_pps} ->
        %{state | pps: payload, frame_count: state.frame_count + 1}

      {:ok, @nalu_idr} ->
        # IDR frame - broadcast complete keyframe if we have SPS/PPS
        state = %{state | frame_count: state.frame_count + 1}
        maybe_broadcast_keyframe(payload, state, now)

      _ ->
        # Other NALU types (P-frames, etc) - just count
        %{state | frame_count: state.frame_count + 1}
    end

    # Always pass through to WebRTC
    {[buffer: {:output, buffer}], state}
  end

  @impl true
  def handle_end_of_stream(:input, _ctx, state) do
    {[end_of_stream: :output], state}
  end

  # ─────────────────────────────────────────────────────────────
  # Private: NALU Parsing
  # ─────────────────────────────────────────────────────────────

  # Parse NALU type from payload (first byte after start code)
  # AnnexB format uses start codes: 0x00 0x00 0x00 0x01 or 0x00 0x00 0x01
  defp parse_nalu_type(<<0, 0, 0, 1, header, _rest::binary>>) do
    nal_type = header &&& 0x1F
    if nal_type in [@nalu_sps, @nalu_pps, @nalu_idr] do
      Logger.debug("[FrameTap] Found important NALU type #{nal_type}")
    end
    {:ok, nal_type}
  end

  defp parse_nalu_type(<<0, 0, 1, header, _rest::binary>>) do
    nal_type = header &&& 0x1F
    if nal_type in [@nalu_sps, @nalu_pps, @nalu_idr] do
      Logger.debug("[FrameTap] Found important NALU type #{nal_type} (short start code)")
    end
    {:ok, nal_type}
  end

  defp parse_nalu_type(payload) when byte_size(payload) > 0 do
    # Debug: log first few bytes to see what format we're getting
    <<first::8, second::8, third::8, fourth::8, _rest::binary>> =
      if byte_size(payload) >= 4, do: payload, else: payload <> <<0, 0, 0, 0>>
    Logger.debug("[FrameTap] Unknown NALU format, first bytes: #{first} #{second} #{third} #{fourth}")
    :error
  end

  defp parse_nalu_type(_) do
    :error
  end

  # ─────────────────────────────────────────────────────────────
  # Private: Keyframe Broadcast
  # ─────────────────────────────────────────────────────────────

  defp maybe_broadcast_keyframe(idr_data, state, now) do
    elapsed = now - state.last_broadcast
    has_sps = state.sps != nil
    has_pps = state.pps != nil

    Logger.info("[FrameTap] IDR frame! elapsed=#{elapsed}ms, has_sps=#{has_sps}, has_pps=#{has_pps}")

    # Check rate limiting
    if elapsed >= state.interval_ms do
      # Check we have SPS and PPS
      if has_sps && has_pps do
        broadcast_keyframe(state.sps, state.pps, idr_data, state, now)
      else
        Logger.warning("[FrameTap] IDR without SPS/PPS, skipping")
        state
      end
    else
      Logger.debug("[FrameTap] Rate limited (#{elapsed}ms < #{state.interval_ms}ms)")
      state
    end
  end

  defp broadcast_keyframe(sps, pps, idr, state, now) do
    # Assemble complete keyframe: SPS + PPS + IDR
    # This can be decoded as a standalone H264 file
    keyframe = sps <> pps <> idr
    keyframe_size = byte_size(keyframe)

    if state.broadcast_count < 3 or rem(state.broadcast_count, 10) == 0 do
      Logger.info("[FrameTap] Broadcasting keyframe ##{state.broadcast_count + 1} (#{keyframe_size} bytes)")
    end

    :persistent_term.put(@latest_keyframe_key, {keyframe, now})

    Phoenix.PubSub.broadcast(
      Oira.PubSub,
      state.pubsub_topic,
      {:h264_frame, keyframe, state.width, state.height}
    )

    %{state |
      last_broadcast: now,
      broadcast_count: state.broadcast_count + 1
    }
  end
end
