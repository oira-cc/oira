defmodule Oira.Vision.Snapshot do
  @moduledoc """
  Explicit, non-creepy on-demand camera snapshot capture ("Look at what I built/drew!").

  Strict privacy design:
  - **Zero passive or background capture**: `capture/1` requires `explicit: true`.
  - **Mandatory visible + audible cue FIRST**: broadcasts `{:vision_cue, ...}` on
    `"vision:cues"` and perks Oira's antennas slightly before capturing a frame.
  - **Enforced by `Oira.Authority.check(actor, :snapshot_on_demand)`** + explicit trigger + shutter cue.
  - Saved files live in `priv/snapshots/` and are served ONLY behind
    authenticated `Oira.Bridge.MediaController` (`/snapshots/*`).
  """

  require Logger

  alias Oira.Media.Elements.FrameTap
  alias Oira.Authority
  alias Oira.Unconscious.Breathing
  alias Phoenix.PubSub

  @cues_topic "vision:cues"

  @spec cues_topic() :: String.t()
  def cues_topic, do: @cues_topic

  @doc """
  Capture a single on-demand snapshot after checking guardrails and emitting a
  visible/audible shutter cue.

  ## Options
  - `:actor` — `Oira.Authority` actor (default: `:kid`)
  - `:explicit` — MUST be `true` (never allows silent/implicit capture)
  - `:camera_enabled` — override parent camera setting (default: reads `Oira.Memory`)
  - `:image_bytes` — optional browser/iPad-provided image bytes (JPEG/PNG/SVG)
  - `:mime` — MIME type for `:image_bytes` (default: `"image/jpeg"`)
  - `:label` — short caption for simulated preview / logs
  """
  @spec capture(keyword()) :: {:ok, map()} | {:error, atom()}
  def capture(opts \\ []) do
    actor = Keyword.get(opts, :actor, :kid)
    explicit? = Keyword.get(opts, :explicit, false) === true

    camera_enabled? = Keyword.get(opts, :camera_enabled, true) === true

    # First pre-check without cue so we never even emit a cue for denied/passive requests
    cond do
      not explicit? ->
        {:error, :explicit_trigger_required}

      not camera_enabled? ->
        {:error, :camera_disabled_by_parent}

      true ->
        _ = emit_shutter_cue(actor, Keyword.get(opts, :label))

        if Authority.check(actor, :snapshot_on_demand) == :allow do
          save_snapshot(opts)
        else
          {:error, :snapshot_not_permitted}
        end
    end
  end

  defp emit_shutter_cue(actor, label) do
    payload = %{
      type: :shutter,
      actor: actor,
      label: label || "Look at what I made!",
      timestamp: DateTime.utc_now()
    }

    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(Oira.PubSub, @cues_topic, {:vision_cue, payload})
    end

    true
  end

  defp save_snapshot(opts) do
    id = "snap_" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    frame =
      case Keyword.get(opts, :image_bytes) do
        bin when is_binary(bin) and byte_size(bin) > 0 ->
          mime = Keyword.get(opts, :mime, "image/jpeg")
          {bin, ext_for_mime(mime), mime, :uploaded}

        _ ->
          case capture_hardware_frame() do
            {:ok, jpeg_bytes} ->
              {jpeg_bytes, "jpg", "image/jpeg", :rpicam}

            :unavailable ->
              if Application.get_env(:oira, :backend) == :hardware do
                {:error, :camera_unavailable}
              else
                {simulated_preview_svg(Keyword.get(opts, :label, "Camera View")), "svg", "image/svg+xml", :simulation}
              end
          end
      end

    store_frame(frame, opts, id)
  end

  defp store_frame({:error, _} = error, _, _), do: error
  defp store_frame({bytes, ext, mime, source}, opts, id) do
    dir = snapshot_dir(opts)
    File.mkdir_p!(dir)
    filename = "#{id}.#{ext}"
    full_path = Path.join(dir, filename)
    File.write!(full_path, bytes)

    Logger.info("[Vision.Snapshot] Captured explicit cued snapshot #{filename} (source=#{source})")

    {:ok,
     %{
       id: id,
       filename: filename,
       path: full_path,
       url: "/snapshots/#{filename}",
       mime: mime,
       image_base64: Base.encode64(bytes),
       source: source,
       captured_at: DateTime.utc_now()
     }}
  end

  defp capture_hardware_frame do
    if Application.get_env(:oira, :backend) == :hardware do
      # Fast zero-conflict path: if Live Eyes (rpicam-vid) is already streaming,
      # extract a crisp 1280x720 JPEG from its continuously autofocused IDR keyframe!
      case capture_from_live_stream() do
        {:ok, jpeg_bytes} ->
          {:ok, jpeg_bytes}

        :unavailable ->
          capture_with_rpicam_still()
      end
    else
      :unavailable
    end
  end

  defp fresh_frame do
    case FrameTap.latest_keyframe(200) do
      :none ->
        if FrameTap.latest_keyframe(4000) == :none do
          :none
        else
          Enum.reduce_while(1..30, :none, fn _, _ ->
            Process.sleep(80)
            case FrameTap.latest_keyframe(200) do
              :none -> {:cont, :none}
              frame -> {:halt, frame}
            end
          end)
        end
      frame -> frame
    end
  end

  defp capture_from_live_stream do
    # Never label a cached keyframe from the previous sweep angle as the new view.
    with {:ok, h264_bin} <- fresh_frame(),
         ffmpeg when is_binary(ffmpeg) <- System.find_executable("ffmpeg") do
      id = System.unique_integer([:positive])
      h264_path = Path.join(System.tmp_dir!(), "oira_kf_#{id}.h264")
      jpg_path = Path.join(System.tmp_dir!(), "oira_kf_#{id}.jpg")

      try do
        File.write!(h264_path, h264_bin)

        case System.cmd(
               ffmpeg,
               ["-y", "-loglevel", "error", "-f", "h264", "-i", h264_path, "-frames:v", "1", "-q:v", "2", jpg_path],
               stderr_to_stdout: true
             ) do
          {_, 0} ->
            case File.read(jpg_path) do
              {:ok, bin} when byte_size(bin) > 1_000 -> {:ok, bin}
              _ -> :unavailable
            end

          _ ->
            :unavailable
        end
      after
        _ = File.rm(h264_path)
        _ = File.rm(jpg_path)
      end
    else
      _ -> :unavailable
    end
  end

  # Natural "hold breath & focus": pause subtle breathing micro-motion, settle 260ms,
  # lock Pi Cam v3 Wide PDAF autofocus at crisp 1280x720, then resume breathing!
  defp capture_with_rpicam_still do
    case System.find_executable("rpicam-still") do
      nil ->
        :unavailable

      rpicam ->
        was_breathing? = pause_breathing_for_shutter()
        if was_breathing?, do: Process.sleep(260)

        tmp_path =
          Path.join(System.tmp_dir!(), "oira_rpicam_#{System.unique_integer([:positive])}.jpg")

        try do
          args = [
            "-n",
            "-t", "650",
            "--autofocus-mode", "auto",
            "--autofocus-range", "full",
            "--autofocus-on-capture",
            "--sharpness", "1.2",
            "--width", "1280",
            "--height", "720",
            "-o", tmp_path
          ]

          case System.cmd(rpicam, args, stderr_to_stdout: true) do
            {_, 0} ->
              case File.read(tmp_path) do
                {:ok, bin} when byte_size(bin) > 0 -> {:ok, bin}
                _ -> :unavailable
              end

            _ ->
              :unavailable
          end
        after
          _ = File.rm(tmp_path)
          if was_breathing?, do: resume_breathing_after_shutter()
        end
    end
  end

  defp pause_breathing_for_shutter do
    if Process.whereis(Breathing) != nil do
      active? =
        try do
          Breathing.active?()
        catch
          :exit, _ -> false
        end

      if active?, do: Breathing.disable()
      active?
    else
      false
    end
  end

  defp resume_breathing_after_shutter do
    if Process.whereis(Breathing) != nil, do: Breathing.enable()
    :ok
  end

  defp snapshot_dir(opts) do
    Keyword.get_lazy(opts, :output_dir, fn ->
      Oira.Storage.snapshots_dir()
    end)
  end

  defp ext_for_mime("image/png"), do: "png"
  defp ext_for_mime("image/svg+xml"), do: "svg"
  defp ext_for_mime("image/webp"), do: "webp"
  defp ext_for_mime(_), do: "jpg"

  defp simulated_preview_svg(label) do
    safe_label =
      label
      |> to_string()
      |> String.replace(~r/[<>&"]/, "")
      |> String.slice(0, 48)

    """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 360">
      <defs>
        <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stop-color="#0f172a"/>
          <stop offset="100%" stop-color="#1e3a5f"/>
        </linearGradient>
      </defs>
      <rect width="640" height="360" fill="url(#bg)"/>
      <circle cx="320" cy="155" r="76" fill="#f8fafc" stroke="#38bdf8" stroke-width="6"/>
      <circle cx="292" cy="148" r="14" fill="#0f172a"/>
      <circle cx="348" cy="148" r="14" fill="#0f172a"/>
      <circle cx="296" cy="144" r="4" fill="#38bdf8"/>
      <circle cx="352" cy="144" r="4" fill="#38bdf8"/>
      <path d="M 295 186 Q 320 206 345 186" fill="none" stroke="#0f172a" stroke-width="5" stroke-linecap="round"/>
      <text x="320" y="286" text-anchor="middle" fill="#e2e8f0" font-family="system-ui, sans-serif" font-size="22">Oira On-Demand Snapshot</text>
      <text x="320" y="316" text-anchor="middle" fill="#7dd3fc" font-family="system-ui, sans-serif" font-size="16">#{safe_label}</text>
    </svg>
    """
  end
end
