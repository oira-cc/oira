defmodule Oira.Body.PositionBroadcaster do
  @moduledoc """
  Broadcasts motor positions from StateTable to PubSub for hardware mode.

  In hardware mode, the Body GenServer writes positions to ETS (StateTable)
  but doesn't broadcast to PubSub. This module bridges that gap by:

  - Polling StateTable at ~50Hz
  - Broadcasting to "body:positions" topic
  - Only broadcasting when positions actually change
  - Enabling Remote.PositionStreamer to forward positions to desktop

  ## Design Pattern

  Follows the Playground.Broadcaster pattern:
  - Timer-based polling (not subscription-based)
  - Change detection to reduce bandwidth
  - Graceful handling when StateTable not ready

  ## Architecture

  ```
  Hardware Mode:
  Actuators → StateTable (ETS) → PositionBroadcaster → PubSub "body:positions"
                                                              ↓
                                              PositionStreamer (injected) → Desktop
  ```

  ## Configuration

  Only starts in hardware mode. In simulation/WASM mode, the SimulationController
  or WASMBridge handles position broadcasting.
  """
  use GenServer

  require Logger

  alias Oira.Motor.StateTable

  @poll_interval_ms 20  # 50Hz - matches typical servo update rate
  @position_change_threshold 2  # Dynamixel ticks (~0.3°)

  # =============================================================================
  # Client API
  # =============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get broadcaster stats"
  def stats do
    GenServer.call(__MODULE__, :stats)
  end

  @doc "Enable/disable broadcasting"
  def set_enabled(enabled) when is_boolean(enabled) do
    GenServer.call(__MODULE__, {:set_enabled, enabled})
  end

  # =============================================================================
  # Server Callbacks
  # =============================================================================

  @impl true
  def init(_opts) do
    backend = Application.get_env(:oira, :backend, :hardware)

    if backend == :hardware do
      Logger.info("[PositionBroadcaster] Starting - polling StateTable at #{div(1000, @poll_interval_ms)}Hz")
      schedule_poll()

      {:ok, %{
        enabled: true,
        last_positions: nil,
        poll_count: 0,
        broadcast_count: 0,
        started_at: System.monotonic_time(:millisecond)
      }}
    else
      Logger.debug("[PositionBroadcaster] Skipping - not in hardware mode (backend=#{backend})")
      # Don't poll in non-hardware modes
      {:ok, %{enabled: false, last_positions: nil, poll_count: 0, broadcast_count: 0, started_at: nil}}
    end
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats = %{
      enabled: state.enabled,
      poll_count: state.poll_count,
      broadcast_count: state.broadcast_count,
      uptime_ms: if(state.started_at, do: System.monotonic_time(:millisecond) - state.started_at, else: 0),
      last_positions: state.last_positions
    }
    {:reply, stats, state}
  end

  @impl true
  def handle_call({:set_enabled, enabled}, _from, state) do
    Logger.info("[PositionBroadcaster] #{if enabled, do: "Enabled", else: "Disabled"}")

    if enabled and not state.enabled do
      # Re-enable: schedule polling
      schedule_poll()
    end

    {:reply, :ok, %{state | enabled: enabled}}
  end

  @impl true
  def handle_info(:poll, %{enabled: false} = state) do
    # Disabled - don't reschedule
    {:noreply, state}
  end

  @impl true
  def handle_info(:poll, state) do
    new_state = do_poll(state)
    schedule_poll()
    {:noreply, new_state}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # =============================================================================
  # Private Functions
  # =============================================================================

  defp do_poll(state) do
    case get_positions_safe() do
      nil ->
        # StateTable not ready yet
        state

      positions when map_size(positions) == 0 ->
        # No motors registered yet
        state

      positions ->
        new_state = %{state | poll_count: state.poll_count + 1}

        if positions_changed?(state.last_positions, positions) do
          # Broadcast positions
          Phoenix.PubSub.broadcast(
            Oira.PubSub,
            "body:positions",
            {:positions, positions}
          )

          %{new_state |
            last_positions: positions,
            broadcast_count: new_state.broadcast_count + 1
          }
        else
          new_state
        end
    end
  end

  defp get_positions_safe do
    StateTable.get_all_positions()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp positions_changed?(nil, _new), do: true

  defp positions_changed?(old, new) do
    # Check if any motor position changed by more than threshold
    Enum.any?(new, fn {motor_id, new_pos} ->
      case Map.get(old, motor_id) do
        nil -> true
        old_pos -> abs(new_pos - old_pos) >= @position_change_threshold
      end
    end)
  end

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval_ms)
  end
end
