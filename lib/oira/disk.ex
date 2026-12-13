defmodule Oira.Disk do
  @moduledoc """
  Pure functions for disk space operations.

  José Valim pattern: Data structures before processes.
  This module provides pure, testable functions for reading disk usage.
  The GenServer (DiskMonitor) handles coordination and state.

  ## Usage

      iex> Oira.Disk.read_usage("/")
      {:ok, %Oira.Disk.Usage{
        path: "/",
        total_mb: 14336,
        used_mb: 12288,
        available_mb: 2048,
        percent_used: 86,
        timestamp: ~U[2026-01-04 10:30:00Z]
      }}

  """

  defmodule Usage do
    @moduledoc """
    Disk usage data structure.

    All sizes are in megabytes for consistency and human readability.
    """
    @derive Jason.Encoder
    defstruct [
      :path,
      :total_mb,
      :used_mb,
      :available_mb,
      :percent_used,
      :timestamp
    ]

    @type t :: %__MODULE__{
            path: String.t(),
            total_mb: non_neg_integer(),
            used_mb: non_neg_integer(),
            available_mb: non_neg_integer(),
            percent_used: non_neg_integer(),
            timestamp: DateTime.t()
          }
  end

  @doc """
  Read disk usage for a given path.

  Uses `df` command which is available on all Unix systems including Pi4.
  Returns megabytes for all size fields.

  ## Examples

      iex> Oira.Disk.read_usage("/")
      {:ok, %Oira.Disk.Usage{percent_used: 85, ...}}

      iex> Oira.Disk.read_usage("/nonexistent")
      {:error, :path_not_found}

  """
  @spec read_usage(String.t()) :: {:ok, Usage.t()} | {:error, term()}
  def read_usage(path \\ "/") do
    # Use `df -m` (1M blocks) — portable across both Linux (CM4) and macOS (host)
    case System.cmd("df", ["-m", path], stderr_to_stdout: true) do
      {output, 0} ->
        parse_df_output(output, path)

      {output, _code} ->
        if String.contains?(output, "No such file") do
          {:error, :path_not_found}
        else
          {:error, {:df_failed, output}}
        end
    end
  catch
    :error, e -> {:error, {:system_error, e}}
  end

  @doc """
  Check if disk usage is above a threshold.

  Returns `:ok` if below threshold, `{:warning, usage}` or `{:critical, usage}` otherwise.
  """
  @spec check_threshold(Usage.t(), warning_percent :: integer(), critical_percent :: integer()) ::
          :ok | {:warning, Usage.t()} | {:critical, Usage.t()}
  def check_threshold(%Usage{percent_used: percent} = usage, warning_percent, critical_percent) do
    cond do
      percent >= critical_percent -> {:critical, usage}
      percent >= warning_percent -> {:warning, usage}
      true -> :ok
    end
  end

  @doc """
  Format bytes as human-readable string.

  ## Examples

      iex> Oira.Disk.human_size(1024)
      "1.0 GB"

      iex> Oira.Disk.human_size(512)
      "512 MB"

  """
  @spec human_size(non_neg_integer()) :: String.t()
  def human_size(mb) when mb >= 1024 do
    gb = mb / 1024
    "#{Float.round(gb, 1)} GB"
  end

  def human_size(mb) do
    "#{mb} MB"
  end

  # =============================================================================
  # Private - Parsing
  # =============================================================================

  defp parse_df_output(output, path) do
    # df output format:
    # Filesystem     1M-blocks   Used Available Use% Mounted on
    # /dev/mmcblk0p2    14336  12288      2048  86% /
    lines = String.split(output, "\n", trim: true)

    # Skip header, get data line
    case Enum.at(lines, 1) do
      nil ->
        {:error, :no_output}

      line ->
        parse_df_line(line, path)
    end
  end

  defp parse_df_line(line, path) do
    # Split on whitespace
    parts = String.split(line, ~r/\s+/, trim: true)

    case parts do
      [_fs, total, used, avail, percent | _rest] ->
        {:ok,
         %Usage{
           path: path,
           total_mb: parse_int(total),
           used_mb: parse_int(used),
           available_mb: parse_int(avail),
           percent_used: parse_percent(percent),
           timestamp: DateTime.utc_now()
         }}

      _ ->
        {:error, {:parse_error, line}}
    end
  rescue
    _ -> {:error, {:parse_error, line}}
  end

  defp parse_int(str) do
    str
    |> String.trim()
    |> String.to_integer()
  end

  defp parse_percent(str) do
    str
    |> String.trim_trailing("%")
    |> String.to_integer()
  end
end
