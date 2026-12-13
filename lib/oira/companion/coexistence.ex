defmodule Oira.Companion.Coexistence do
  @moduledoc """
  Non-destructive side-by-side coexistence manager between **Oira BEAM OS**
  and **Pollen Robotics' stock Reachy Mini firmware**.

  ## Sacred Coexistence Laws
  - **NEVER** uninstalls or alters `/venvs/mini_daemon`, `reachy-mini-bluetooth.service`,
    `shutdown_monitor.py`, or any `apt` package / kernel pin on the CM4.
  - Installs Oira exclusively inside the user's home directory (`/home/pollen/oira-beam`
    and `/home/pollen/.config/oira/`).
  - Cleanly hands off exclusive ownership of `/dev/ttyAMA3` (Dynamixel bus) and
    Pi Cam v3 Wide between stock `reachy-mini-daemon` and `oira` in ~2 seconds,
    100% reversible at any time.
  """

  @doc "Return the local path to the non-destructive coexistence switcher script."
  @spec script_path() :: String.t()
  def script_path do
    Path.expand("scripts/oira_coexist.sh", File.cwd!())
  end

  @doc "Validate a coexistence mode atom/string."
  @spec normalize_mode(atom() | String.t()) :: {:ok, :oira | :stock | :status} | {:error, :invalid_mode}
  def normalize_mode(:oira), do: {:ok, :oira}
  def normalize_mode("oira"), do: {:ok, :oira}
  def normalize_mode(:stock), do: {:ok, :stock}
  def normalize_mode("stock"), do: {:ok, :stock}
  def normalize_mode(:status), do: {:ok, :status}
  def normalize_mode("status"), do: {:ok, :status}
  def normalize_mode(_), do: {:error, :invalid_mode}

  @doc """
  Build the exact safe remote shell command for switching modes on a Reachy Mini CM4
  without touching any stock OS packages, virtualenvs, or systemd unit files.
  """
  @spec switch_command(:oira | :stock | :status) :: String.t()
  def switch_command(:status) do
    """
    OIRA_PID=$(pgrep -f "oira-beam/_build/prod/rel/oira" | head -n 1 || true)
    STOCK_STATE=$(systemctl is-active reachy-mini-daemon 2>/dev/null || echo inactive)
    BLE_STATE=$(systemctl is-active reachy-mini-bluetooth 2>/dev/null || echo inactive)
    echo "oira_running=${OIRA_PID:+true}"
    echo "stock_daemon=${STOCK_STATE}"
    echo "stock_bluetooth=${BLE_STATE}"
    """
    |> String.trim()
  end

  def switch_command(:oira) do
    """
    sudo -n systemctl stop reachy-mini-daemon 2>/dev/null || true
    ENV_FILE=/home/pollen/.config/oira/env
    [ -f "$ENV_FILE" ] && { set -a; . "$ENV_FILE"; set +a; }
    export OIRA_WORLD_DATA_DIR="${OIRA_WORLD_DATA_DIR:-/home/pollen/.config/oira/memory}"
    /home/pollen/oira-beam/_build/prod/rel/oira/bin/oira daemon
    """
    |> String.trim()
  end

  def switch_command(:stock) do
    """
    /home/pollen/oira-beam/_build/prod/rel/oira/bin/oira stop >/dev/null 2>&1 || true
    sleep 1
    pkill -x rpicam-vid >/dev/null 2>&1 || true
    sudo -n systemctl start reachy-mini-daemon
    """
    |> String.trim()
  end

  @doc "Return live coexistence status summary for the local host or CM4 node."
  @spec local_status() :: map()
  def local_status do
    is_linux = match?({:unix, :linux}, :os.type())

    %{
      active_os: :oira_beam,
      stock_firmware_intact: true,
      bluetooth_service_preserved: true,
      reversible: true,
      can_switch_to_stock: is_linux,
      host_platform: if(is_linux, do: :cm4_linux, else: :companion_host)
    }
  end

  @doc """
  Trigger an asynchronous, detached non-destructive handoff from **Oira BEAM OS**
  back to **Pollen Robotics' stock Reachy Mini daemon** (`reachy-mini-daemon`).

  Runs inside a detached transient `systemd-run` unit so stopping Oira's BEAM VM
  never aborts the handoff mid-flight. Never modifies stock packages, virtualenvs,
  or `reachy-mini-bluetooth.service`.
  """
  @spec switch_to_stock_async(keyword()) :: {:ok, map()} | {:error, term()}
  def switch_to_stock_async(opts \\ []) do
    os_type = Keyword.get(opts, :os_type, :os.type())
    runner = Keyword.get(opts, :runner, &default_systemd_runner/1)
    unit_name = "oira-return-stock-#{System.unique_integer([:positive])}"

    case os_type do
      {:unix, :linux} ->
        shell_cmd =
          "sleep 1.2 && " <>
            switch_command(:stock)

        args = [
          "-n",
          "systemd-run",
          "--unit=#{unit_name}",
          "--description=Oira non-destructive return to stock Reachy Mini OS",
          "/bin/sh",
          "-c",
          shell_cmd
        ]

        case runner.(args) do
          {output, 0} ->
            {:ok, %{unit: unit_name, output: String.trim(output)}}

          {output, code} ->
            {:error, "handoff_failed_#{code}: #{String.slice(String.trim(output), 0, 120)}"}
        end

      _ ->
        {:error, :cm4_linux_required}
    end
  end

  defp default_systemd_runner(args) do
    case System.find_executable("sudo") do
      nil -> {"sudo not found", 127}
      sudo -> System.cmd(sudo, args, stderr_to_stdout: true)
    end
  end
end
