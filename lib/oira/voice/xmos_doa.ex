defmodule Oira.Voice.XmosDoa do
  @moduledoc """
  Zero-Python XMOS XVF3800 4-Mic Direction-of-Arrival (DOA) Sensor Poller.

  Reads `(doa_radians, speech_detected)` directly from Reachy Mini's onboard
  Pollen Robotics / XMOS XVF3800 USB audio DSP (`VID 0x38fb, PID 0x1001`) via
  pure-Rust Linux `USBDEVFS_CONTROL` ioctl in `Oira.Kinematics.ReachyNif.read_xmos_doa/0`.

  - **Coordinate Convention**:
    - Raw XMOS `DOA_VALUE_RADIANS`: `0 = left`, `π/2 = front`, `π = right`.
    - Converted to Reachy's signed head-relative yaw: `relative_yaw_rad = π/2 - doa_rad`
      (`+π/2 = left`, `0.0 = front`, `-π/2 = right`).
  - **Broadcasts**: `{:xmos_doa, sample}` on PubSub topic `"audio:doa"` whenever
    speech is detected or direction shifts meaningfully.
  - **Hardware-Optional**: On macOS or when no XMOS USB mic array is connected,
    backs off gracefully with zero CPU usage and supports `inject_sample/3` for
    simulation & unit tests.
  """

  use GenServer
  require Logger

  alias Oira.Kinematics.ReachyNif
  alias Phoenix.PubSub

  @topic "audio:doa"
  @active_poll_ms 120
  @retry_poll_ms 5_000
  @angle_delta_threshold 0.10

  defstruct [
    :read_fn,
    :poll_ms,
    :broadcast_enabled,
    available: false,
    last_sample: nil,
    samples_read: 0,
    speech_events: 0
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Convert raw XMOS DOA angle (0=left, π/2=front, π=right) into signed Reachy yaw (+left, -right)."
  @spec raw_to_relative_yaw(number()) :: float()
  def raw_to_relative_yaw(doa_rad) when is_number(doa_rad) do
    (:math.pi() / 2.0 - doa_rad)
    |> max(-:math.pi() / 2.0)
    |> min(:math.pi() / 2.0)
    |> Float.round(4)
  end

  @doc "Return live XMOS DOA status & most recent sample."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> %{available: false, last_sample: nil, samples_read: 0, speech_events: 0}
      pid -> GenServer.call(pid, :status)
    end
  catch
    :exit, _ -> %{available: false, last_sample: nil, samples_read: 0, speech_events: 0}
  end

  @doc "Inject a synthetic DOA sample (used by simulation, replay, and tests)."
  @spec inject_sample(GenServer.server(), number(), boolean()) :: :ok
  def inject_sample(server \\ __MODULE__, relative_yaw_rad, speech_detected?)
      when is_number(relative_yaw_rad) and is_boolean(speech_detected?) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.call(pid, {:inject_sample, relative_yaw_rad * 1.0, speech_detected?})
    end
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    auto_poll? =
      Keyword.get(opts, :auto_poll, Application.get_env(:oira, :backend, :hardware) == :hardware)

    state = %__MODULE__{
      read_fn: Keyword.get(opts, :read_fn, &ReachyNif.read_xmos_doa/0),
      poll_ms: Keyword.get(opts, :poll_ms, @active_poll_ms),
      broadcast_enabled: Keyword.get(opts, :broadcast, true)
    }

    if auto_poll? do
      Process.send_after(self(), :poll, 400)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       available: state.available,
       last_sample: state.last_sample,
       samples_read: state.samples_read,
       speech_events: state.speech_events
     }, state}
  end

  def handle_call({:inject_sample, rel_yaw, speech?}, _from, state) do
    raw_doa = Float.round(:math.pi() / 2.0 - rel_yaw, 4)
    sample = build_sample(raw_doa, rel_yaw, speech?, :injected)
    maybe_broadcast(sample, state)

    new_state = %{
      state
      | available: true,
        last_sample: sample,
        samples_read: state.samples_read + 1,
        speech_events: state.speech_events + if(speech?, do: 1, else: 0)
    }

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_info(:poll, state) do
    case safe_read(state.read_fn) do
      {:ok, {raw_doa, speech?}} ->
        if not state.available do
          Logger.info("[XmosDoa] XMOS XVF3800 4-mic hardware DOA online (zero Python!)")
        end

        rel_yaw = raw_to_relative_yaw(raw_doa)
        sample = build_sample(raw_doa, rel_yaw, speech?, :xmos_usb)

        if should_broadcast?(sample, state.last_sample) do
          maybe_broadcast(sample, state)
        end

        Process.send_after(self(), :poll, state.poll_ms)

        {:noreply,
         %{
           state
           | available: true,
             last_sample: sample,
             samples_read: state.samples_read + 1,
             speech_events: state.speech_events + if(speech?, do: 1, else: 0)
         }}

      {:error, _reason} ->
        # Back off quietly on non-CM4 hosts or if USB audio isn't attached yet
        Process.send_after(self(), :poll, @retry_poll_ms)
        {:noreply, %{state | available: false}}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp safe_read(read_fn) do
    read_fn.()
  rescue
    e -> {:error, e}
  end

  defp build_sample(raw_doa, rel_yaw, speech?, source) do
    %{
      doa_rad: Float.round(raw_doa * 1.0, 4),
      relative_yaw_rad: Float.round(rel_yaw * 1.0, 4),
      relative_yaw_deg: Float.round(rel_yaw * 180.0 / :math.pi(), 1),
      speech_detected: speech? === true,
      source: source,
      timestamp_ms: System.monotonic_time(:millisecond)
    }
  end

  defp should_broadcast?(%{speech_detected: true}, _prev), do: true
  defp should_broadcast?(_sample, nil), do: true

  defp should_broadcast?(sample, prev) do
    abs(sample.relative_yaw_rad - prev.relative_yaw_rad) >= @angle_delta_threshold or
      sample.speech_detected != prev.speech_detected
  end

  defp maybe_broadcast(sample, %{broadcast_enabled: true}) do
    if Process.whereis(Oira.PubSub) != nil do
      PubSub.broadcast(Oira.PubSub, @topic, {:xmos_doa, sample})
    end
  end

  defp maybe_broadcast(_sample, _state), do: :ok
end
