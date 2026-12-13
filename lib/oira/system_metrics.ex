defmodule Oira.SystemMetrics do
  @moduledoc """
  Collects real-time system metrics from Raspberry Pi 4.

  Reads from Linux proc/sys filesystems and broadcasts via PubSub
  for real-time display in all LiveViews.

  ## Metrics Collected

  - CPU usage percentage (from /proc/stat)
  - RAM usage (from /proc/meminfo)
  - CPU temperature (from /sys/class/thermal)
  - CPU frequency (from /sys/devices/system/cpu)
  - Throttling status (from /sys/class/thermal)
  - BEAM VM memory

  ## Usage

  Metrics are broadcast to "system:metrics" PubSub topic every second.
  Subscribe in LiveView:

      def mount(_params, _session, socket) do
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Oira.PubSub, "system:metrics")
        end
        {:ok, assign(socket, :metrics, Oira.SystemMetrics.get())}
      end

      def handle_info({:system_metrics, metrics}, socket) do
        {:noreply, assign(socket, :metrics, metrics)}
      end

  """

  use GenServer

  require Logger

  @pubsub_topic "system:metrics"
  @collect_interval 1_000  # 1 second

  # Linux filesystem paths
  @cpu_stat_file "/proc/stat"
  @meminfo_file "/proc/meminfo"
  @loadavg_file "/proc/loadavg"
  @thermal_file "/sys/class/thermal/thermal_zone0/temp"
  @cpu_freq_file "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq"
  @throttle_file "/sys/class/thermal/cooling_device0/cur_state"

  # ============================================================================
  # Client API
  # ============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Get current metrics snapshot.
  """
  @spec get() :: map()
  def get do
    GenServer.call(__MODULE__, :get)
  catch
    :exit, _ -> default_metrics()
  end

  @doc """
  Force a metrics collection and broadcast.
  """
  def collect_now do
    GenServer.cast(__MODULE__, :collect)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    Logger.info("[SystemMetrics] Starting Pi4 metrics collection")

    # Initial collection
    metrics = collect_all_metrics(nil)

    # Schedule periodic collection
    :timer.send_interval(@collect_interval, :collect)

    {:ok, %{metrics: metrics, prev_cpu: nil}}
  end

  @impl true
  def handle_call(:get, _from, state) do
    {:reply, state.metrics, state}
  end

  @impl true
  def handle_cast(:collect, state) do
    metrics = collect_all_metrics(state.prev_cpu)
    broadcast(metrics)
    {:noreply, %{state | metrics: metrics, prev_cpu: metrics.cpu_raw}}
  end

  @impl true
  def handle_info(:collect, state) do
    metrics = collect_all_metrics(state.prev_cpu)
    broadcast(metrics)
    {:noreply, %{state | metrics: metrics, prev_cpu: metrics.cpu_raw}}
  end

  # ============================================================================
  # Private: Collection
  # ============================================================================

  defp collect_all_metrics(prev_cpu) do
    cpu = collect_cpu(prev_cpu)
    memory = collect_memory()
    temperature = collect_temperature()
    frequency = collect_cpu_frequency()
    throttling = collect_throttling()
    load = collect_load_average()
    beam = collect_beam_memory()

    %{
      # CPU
      cpu_percent: cpu.percent,
      cpu_raw: cpu.raw,

      # Memory
      mem_total_mb: memory.total_mb,
      mem_used_mb: memory.used_mb,
      mem_available_mb: memory.available_mb,
      mem_percent: memory.percent,

      # Pi4-specific
      temperature_c: temperature,
      cpu_freq_mhz: frequency,
      throttling: throttling,

      # Load average
      load_1m: load.load_1m,
      load_5m: load.load_5m,
      load_15m: load.load_15m,

      # BEAM VM
      beam_total_mb: beam.total_mb,
      beam_processes_mb: beam.processes_mb,

      # Metadata
      collected_at: DateTime.utc_now(),
      is_pi4: File.exists?(@thermal_file)
    }
  end

  defp default_metrics do
    %{
      cpu_percent: 0.0,
      cpu_raw: nil,
      mem_total_mb: 0,
      mem_used_mb: 0,
      mem_available_mb: 0,
      mem_percent: 0.0,
      temperature_c: 0.0,
      cpu_freq_mhz: 0,
      throttling: false,
      load_1m: 0.0,
      load_5m: 0.0,
      load_15m: 0.0,
      beam_total_mb: 0,
      beam_processes_mb: 0,
      collected_at: DateTime.utc_now(),
      is_pi4: false
    }
  end

  # CPU usage from /proc/stat
  # Calculates delta between readings for accurate percentage
  defp collect_cpu(prev_raw) do
    case File.read(@cpu_stat_file) do
      {:ok, content} ->
        raw = parse_cpu_stat(content)

        percent = if prev_raw do
          calculate_cpu_percent(prev_raw, raw)
        else
          0.0
        end

        %{percent: percent, raw: raw}

      {:error, _} ->
        %{percent: 0.0, raw: nil}
    end
  end

  defp parse_cpu_stat(content) do
    content
    |> String.split("\n")
    |> Enum.find("", &String.starts_with?(&1, "cpu "))
    |> String.split()
    |> Enum.drop(1)  # Drop "cpu" label
    |> Enum.map(&String.to_integer/1)
  rescue
    _ -> []
  end

  defp calculate_cpu_percent(prev, curr) when length(prev) >= 4 and length(curr) >= 4 do
    # Fields: user, nice, system, idle, iowait, irq, softirq, steal
    [p_user, p_nice, p_system, p_idle | _] = prev
    [c_user, c_nice, c_system, c_idle | _] = curr

    prev_idle = p_idle
    curr_idle = c_idle

    prev_total = p_user + p_nice + p_system + p_idle
    curr_total = c_user + c_nice + c_system + c_idle

    total_delta = curr_total - prev_total
    idle_delta = curr_idle - prev_idle

    if total_delta > 0 do
      percent = ((total_delta - idle_delta) / total_delta) * 100.0
      Float.round(percent, 1)
    else
      0.0
    end
  end

  defp calculate_cpu_percent(_, _), do: 0.0

  # Memory from /proc/meminfo
  defp collect_memory do
    case File.read(@meminfo_file) do
      {:ok, content} ->
        lines = String.split(content, "\n")

        total_kb = extract_meminfo(lines, "MemTotal")
        available_kb = extract_meminfo(lines, "MemAvailable")
        used_kb = total_kb - available_kb

        percent = if total_kb > 0, do: (used_kb / total_kb) * 100.0, else: 0.0

        %{
          total_mb: div(total_kb, 1024),
          available_mb: div(available_kb, 1024),
          used_mb: div(used_kb, 1024),
          percent: Float.round(percent, 1)
        }

      {:error, _} ->
        %{total_mb: 0, available_mb: 0, used_mb: 0, percent: 0.0}
    end
  end

  defp extract_meminfo(lines, key) do
    lines
    |> Enum.find("", &String.starts_with?(&1, key))
    |> String.split()
    |> Enum.at(1, "0")
    |> String.to_integer()
  rescue
    _ -> 0
  end

  # CPU temperature from /sys/class/thermal
  defp collect_temperature do
    case File.read(@thermal_file) do
      {:ok, content} ->
        millidegrees = content |> String.trim() |> String.to_integer()
        Float.round(millidegrees / 1000.0, 1)

      {:error, _} ->
        0.0
    end
  rescue
    _ -> 0.0
  end

  # CPU frequency from /sys/devices/system/cpu
  defp collect_cpu_frequency do
    case File.read(@cpu_freq_file) do
      {:ok, content} ->
        khz = content |> String.trim() |> String.to_integer()
        div(khz, 1000)  # Convert to MHz

      {:error, _} ->
        0
    end
  rescue
    _ -> 0
  end

  # Throttling status from /sys/class/thermal
  defp collect_throttling do
    case File.read(@throttle_file) do
      {:ok, content} ->
        state = content |> String.trim() |> String.to_integer()
        state > 0

      {:error, _} ->
        false
    end
  rescue
    _ -> false
  end

  # Load average from /proc/loadavg
  defp collect_load_average do
    case File.read(@loadavg_file) do
      {:ok, content} ->
        parts = String.split(content)

        %{
          load_1m: parse_float(Enum.at(parts, 0), 0.0),
          load_5m: parse_float(Enum.at(parts, 1), 0.0),
          load_15m: parse_float(Enum.at(parts, 2), 0.0)
        }

      {:error, _} ->
        %{load_1m: 0.0, load_5m: 0.0, load_15m: 0.0}
    end
  end

  defp parse_float(nil, default), do: default
  defp parse_float(str, default) do
    case Float.parse(str) do
      {val, _} -> Float.round(val, 2)
      :error -> default
    end
  end

  # BEAM VM memory
  defp collect_beam_memory do
    memory = :erlang.memory()

    %{
      total_mb: div(Keyword.get(memory, :total, 0), 1024 * 1024),
      processes_mb: div(Keyword.get(memory, :processes, 0), 1024 * 1024)
    }
  end

  # ============================================================================
  # Private: Broadcast
  # ============================================================================

  defp broadcast(metrics) do
    Phoenix.PubSub.broadcast(Oira.PubSub, @pubsub_topic, {:system_metrics, metrics})
  end
end
