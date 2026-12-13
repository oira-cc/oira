defmodule Oira.Unconscious.DiskMonitor do
  @moduledoc """
  Disk space monitoring - proactive alerting before crashes.

  Monitors disk usage and broadcasts warnings when approaching limits.
  This prevents crashes like the one that killed libcamera-vid when
  disk filled to 98%.

  ## Architecture (José Valim Patterns)

  - Pure functions in `Oira.Disk` module (data first)
  - GenServer only for state and coordination
  - Minimal state: just what's needed for decisions
  - Process.send_after for scheduling (testable)
  - PubSub for event broadcasting (decoupled)

  ## State Machine

      normal ──80%──► warning ──95%──► critical
         ▲                                │
         └────────────<80%────────────────┘
                   (recovered)

  ## Usage

      # Get current status
      DiskMonitor.get_status()
      #=> %{percent_used: 85, level: :warning, ...}

      # Force immediate check
      DiskMonitor.check_now()

      # Subscribe to events
      Phoenix.PubSub.subscribe(Oira.PubSub, "disk:monitor")
      # Receives: {:disk_monitor, {:warning | :critical | :recovered, %Usage{}}}

  """

  use GenServer
  require Logger

  alias Oira.Disk
  alias Oira.Disk.Usage

  # =============================================================================
  # Configuration
  # =============================================================================

  @default_warning_percent 80
  @default_critical_percent 95
  @default_check_interval_ms 30_000  # 30 seconds
  @pubsub_topic "disk:monitor"

  # =============================================================================
  # State
  # =============================================================================

  defmodule State do
    @moduledoc false
    defstruct [
      # Configuration
      warning_percent: 80,
      critical_percent: 95,
      check_interval_ms: 30_000,

      # Runtime state
      enabled: true,
      last_reading: nil,
      warning_sent: false,
      critical_sent: false,
      timer_ref: nil
    ]
  end

  # =============================================================================
  # Public API
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get current disk monitoring status"
  @spec get_status() :: map()
  def get_status do
    GenServer.call(__MODULE__, :status)
  catch
    :exit, _ -> default_status()
  end

  @doc "Enable disk monitoring"
  @spec enable() :: :ok
  def enable do
    GenServer.cast(__MODULE__, :enable)
  end

  @doc "Disable disk monitoring"
  @spec disable() :: :ok
  def disable do
    GenServer.cast(__MODULE__, :disable)
  end

  @doc "Force immediate disk check"
  @spec check_now() :: :ok
  def check_now do
    GenServer.cast(__MODULE__, :check_now)
  end

  @doc "Update warning and critical thresholds"
  @spec set_thresholds(warning_percent :: integer(), critical_percent :: integer()) :: :ok | {:error, term()}
  def set_thresholds(warning_percent, critical_percent)
      when is_integer(warning_percent) and is_integer(critical_percent) do
    GenServer.call(__MODULE__, {:set_thresholds, warning_percent, critical_percent})
  end

  # =============================================================================
  # GenServer Callbacks
  # =============================================================================

  @impl true
  def init(opts) do
    warning = Keyword.get(opts, :warning_percent, @default_warning_percent)
    critical = Keyword.get(opts, :critical_percent, @default_critical_percent)
    interval = Keyword.get(opts, :check_interval_ms, @default_check_interval_ms)

    state = %State{
      warning_percent: warning,
      critical_percent: critical,
      check_interval_ms: interval,
      enabled: true
    }

    Logger.info("[DiskMonitor] Starting (warn: #{warning}%, critical: #{critical}%, interval: #{interval}ms)")

    # Perform initial check immediately
    state = perform_check(state)

    # Schedule periodic checks
    timer_ref = schedule_check(state.check_interval_ms)

    {:ok, %{state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      enabled: state.enabled,
      last_reading: state.last_reading,
      warning_percent: state.warning_percent,
      critical_percent: state.critical_percent,
      warning_sent: state.warning_sent,
      critical_sent: state.critical_sent,
      level: current_level(state)
    }

    {:reply, status, state}
  end

  @impl true
  def handle_call({:set_thresholds, warning, critical}, _from, state) do
    if warning >= critical do
      {:reply, {:error, :warning_must_be_less_than_critical}, state}
    else
      Logger.info("[DiskMonitor] Thresholds updated: #{warning}% warn, #{critical}% critical")

      new_state = %{state |
        warning_percent: warning,
        critical_percent: critical,
        # Reset flags to re-evaluate
        warning_sent: false,
        critical_sent: false
      }

      {:reply, :ok, new_state}
    end
  end

  @impl true
  def handle_cast(:enable, state) do
    Logger.info("[DiskMonitor] Enabled")
    {:noreply, %{state | enabled: true}}
  end

  @impl true
  def handle_cast(:disable, state) do
    Logger.warning("[DiskMonitor] Disabled - disk monitoring paused!")
    {:noreply, %{state | enabled: false}}
  end

  @impl true
  def handle_cast(:check_now, state) do
    new_state = perform_check(state)
    {:noreply, new_state}
  end

  @impl true
  def handle_info(:check_disk, state) do
    new_state = perform_check(state)
    timer_ref = schedule_check(state.check_interval_ms)
    {:noreply, %{new_state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_info(msg, state) do
    Logger.debug("[DiskMonitor] Ignoring: #{inspect(msg)}")
    {:noreply, state}
  end

  # =============================================================================
  # Private - Core Logic
  # =============================================================================

  defp perform_check(%{enabled: false} = state), do: state

  defp perform_check(state) do
    case Disk.read_usage("/") do
      {:ok, reading} ->
        evaluate_reading(reading, state)

      {:error, reason} ->
        Logger.warning("[DiskMonitor] Failed to read disk: #{inspect(reason)}")
        state
    end
  end

  defp evaluate_reading(%Usage{percent_used: percent} = reading, state) do
    case classify_level(percent, state) do
      :normal ->
        handle_normal(reading, state)

      :warning ->
        handle_warning(reading, state)

      :critical ->
        handle_critical(reading, state)
    end
  end

  defp classify_level(percent, state) do
    cond do
      percent >= state.critical_percent -> :critical
      percent >= state.warning_percent -> :warning
      true -> :normal
    end
  end

  defp handle_normal(reading, state) do
    # Check if we recovered from warning/critical
    if state.warning_sent or state.critical_sent do
      Logger.info("[DiskMonitor] Disk usage normal (#{reading.percent_used}%) - recovered")
      broadcast(:recovered, reading)
    end

    %{state |
      last_reading: reading,
      warning_sent: false,
      critical_sent: false
    }
  end

  defp handle_warning(reading, state) do
    if not state.warning_sent do
      Logger.warning("[DiskMonitor] Disk at #{reading.percent_used}% (#{Disk.human_size(reading.available_mb)} free) - approaching limit!")
      broadcast(:warning, reading)
    end

    %{state |
      last_reading: reading,
      warning_sent: true,
      critical_sent: false
    }
  end

  defp handle_critical(reading, state) do
    if not state.critical_sent do
      Logger.error("[DiskMonitor] CRITICAL: Disk at #{reading.percent_used}% (#{Disk.human_size(reading.available_mb)} free)!")
      broadcast(:critical, reading)
      log_cleanup_suggestions(reading)
    end

    %{state |
      last_reading: reading,
      warning_sent: true,
      critical_sent: true
    }
  end

  defp log_cleanup_suggestions(%Usage{available_mb: avail}) do
    Logger.error("""
    [DiskMonitor] CLEANUP SUGGESTIONS:
    ─────────────────────────────────────────
    Only #{Disk.human_size(avail)} free! Risk of service crashes.

    Run these commands to free space:
      sudo apt-get clean                    # Clear apt cache
      rm -rf /tmp/*                         # Clear temp files
      du -sh /home/pollen/* | sort -rh     # Find large dirs

    Common space hogs:
      /home/pollen/oira/_build/          # Elixir build artifacts
      /home/pollen/.cache/                 # User cache
      /var/log/                            # System logs
    ─────────────────────────────────────────
    """)
  end

  # =============================================================================
  # Private - Helpers
  # =============================================================================

  defp schedule_check(interval_ms) do
    Process.send_after(self(), :check_disk, interval_ms)
  end

  defp broadcast(level, reading) do
    Phoenix.PubSub.broadcast(Oira.PubSub, @pubsub_topic, {:disk_monitor, {level, reading}})
  rescue
    _ -> :ok  # PubSub might not be available
  end

  defp current_level(%{last_reading: nil}), do: :unknown
  defp current_level(%{critical_sent: true}), do: :critical
  defp current_level(%{warning_sent: true}), do: :warning
  defp current_level(_), do: :normal

  defp default_status do
    %{
      enabled: false,
      last_reading: nil,
      warning_percent: @default_warning_percent,
      critical_percent: @default_critical_percent,
      warning_sent: false,
      critical_sent: false,
      level: :unknown
    }
  end
end
