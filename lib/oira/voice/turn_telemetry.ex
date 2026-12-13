defmodule Oira.Voice.TurnTelemetry do
  @moduledoc """
  Closed-loop **Embodied Turn & Motion Telemetry** for Oira.

  Records structured per-turn voice, gesture-policy, and physical body metrics
  into both an instant ETS ring buffer (last 50 turns) and an append-only local
  JSONL file (`priv/memory/telemetry.jsonl`).

  Enables  closed-loop embodiment:
  - Any human builder or authenticated MCP agent (`system_diagnostics`) can
    inspect real turn latencies (`stt_ms`, `llm_ms`, `tts_ms`), gesture policy
    picks & confidence (`HuggingFaceM4/reachy-gestures`), motor temperatures,
    and active Brain/STT/TTS organs — then refine policies and deploy verified
    updates via Ed25519 signed BEAM OTA!
  """

  use GenServer
  require Logger

  alias Phoenix.PubSub

  @topic "voice:telemetry"
  @max_ring 50

  @spec topic() :: String.t()
  def topic, do: @topic

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Record a completed embodied turn event (non-blocking cast)."
  @spec record_turn(map(), GenServer.server()) :: :ok
  def record_turn(metrics, server \\ __MODULE__) when is_map(metrics) do
    if server_alive?(server) do
      GenServer.cast(server, {:record_turn, metrics})
    end

    :ok
  end

  @doc "Fetch recent embodied turn telemetry records (newest first)."
  @spec recent(pos_integer(), GenServer.server()) :: [map()]
  def recent(limit \\ 15, server \\ __MODULE__) do
    if server_alive?(server) do
      GenServer.call(server, {:recent, limit})
    else
      []
    end
  catch
    :exit, _ -> []
  end

  defp server_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp server_alive?(name), do: Process.whereis(name) != nil

  @doc "Compute live summary statistics across recorded turns (p50 latencies, top gestures, count)."
  @spec summary(GenServer.server()) :: map()
  def summary(server \\ __MODULE__) do
    turns = recent(@max_ring, server)
    count = length(turns)

    %{
      turns_recorded: count,
      p50_stt_ms: p50(turns, "stt_ms"),
      p50_ttft_ms: p50(turns, "ttft_ms"),
      p50_ttfa_ms: p50(turns, "ttfa_ms"),
      p50_llm_ms: p50(turns, "llm_ms"),
      p50_tts_ms: p50(turns, "tts_ms"),
      gestures:
        turns
        |> Enum.map(& &1["say_gesture"])
        |> Enum.reject(&is_nil/1)
        |> Enum.frequencies(),
      last_turn: List.first(turns)
    }
  end

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:oira, __MODULE__, []), opts)
    data_dir = Keyword.get(config, :data_dir, default_data_dir()) |> Path.expand()
    File.mkdir_p!(data_dir)
    path = Path.join(data_dir, "telemetry.jsonl")
    unless File.exists?(path), do: File.write!(path, "")

    initial = load_recent(path, @max_ring)
    {:ok, %{path: path, ring: initial}}
  end

  @impl true
  def handle_cast({:record_turn, raw_metrics}, state) do
    entry =
      raw_metrics
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put_new("timestamp", DateTime.utc_now() |> DateTime.to_iso8601())

    File.mkdir_p!(Path.dirname(state.path))

    case File.write(state.path, Jason.encode!(entry) <> "\n", [:append]) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("[TurnTelemetry] Append failed: #{inspect(reason)}")
    end

    ring = Enum.take([entry | state.ring], @max_ring)

    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(Oira.PubSub, @topic, {:turn_telemetry, entry})
    end

    {:noreply, %{state | ring: ring}}
  end

  @impl true
  def handle_call({:recent, limit}, _from, state) do
    {:reply, Enum.take(state.ring, limit), state}
  end

  defp p50([], _key), do: nil

  defp p50(turns, key) do
    vals =
      turns
      |> Enum.map(& &1[key])
      |> Enum.filter(&is_number/1)
      |> Enum.sort()

    case vals do
      [] -> nil
      list -> Enum.at(list, div(length(list), 2))
    end
  end

  defp load_recent(path, max) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.take(-max)
    |> Enum.reverse()
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, map} when is_map(map) -> [map]
        _ -> []
      end
    end)
  rescue
    _ -> []
  end

  defp default_data_dir do
    Oira.Storage.memory_dir()
  rescue
    _ -> Path.expand("priv/memory")
  end
end
