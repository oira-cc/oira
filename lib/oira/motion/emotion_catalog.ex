defmodule Oira.Motion.EmotionCatalog do
  @moduledoc """
  Discovers and loads recorded 6-DOF emotions and dances compatible with Pollen
  Robotics / Hugging Face datasets:

  - `pollen-robotics/reachy-mini-emotions-library` (81 emotions + `.wav`)
  - `Anne-Charlotte/new-emotions`
  - `pollen-robotics/reachy-mini-dances-library` (20 dances)

  Searches configured directories first, then local Hugging Face Hub cache
  directories (`~/.cache/huggingface/hub/datasets--*`) so robots that already
  cached Pollen's official emotion/dance packs use them immediately with zero
  extra download.
  """

  alias Oira.Motion.RecordedMove

  @default_max_duration_s 3.0

  @doc "Return all discovered directories containing recorded move JSON files."
  @spec search_dirs(keyword()) :: [Path.t()]
  def search_dirs(opts \\ []) do
    explicit =
      Keyword.get(opts, :dirs) ||
        Application.get_env(:oira, :emotion_dirs) ||
        case System.get_env("OIRA_EMOTIONS_DIR") do
          dir when is_binary(dir) and dir != "" -> String.split(dir, ":", trim: true)
          _ -> []
        end

    hf_dirs = discover_hf_dataset_dirs()

    (List.wrap(explicit) ++ hf_dirs)
    |> Enum.uniq()
    |> Enum.filter(&File.dir?/1)
  end

  @doc "List all available recorded emotion & dance names (without `.json` extension)."
  @spec list_moves(keyword()) :: [String.t()]
  def list_moves(opts \\ []) do
    opts
    |> index_files()
    |> Map.keys()
    |> Enum.sort()
  end

  @doc "Check whether a named recorded move exists in any catalog directory."
  @spec exists?(String.t(), keyword()) :: boolean()
  def exists?(name, opts \\ []) when is_binary(name) do
    Map.has_key?(index_files(opts), name)
  end

  @doc """
  Load a named recorded move as an `Oira.Motion.RecordedMove` struct.

  ## Options
  - `:max_duration_s` — clip long emotions during live conversation (default: `3.0`, pass `nil` for full length)
  - `:dirs` — override search directories (great for tests)
  """
  @spec load_move(String.t(), keyword()) :: {:ok, RecordedMove.t()} | {:error, term()}
  def load_move(name, opts \\ []) when is_binary(name) do
    case Map.fetch(index_files(opts), name) do
      {:ok, path} ->
        case RecordedMove.load(path) do
          {:ok, move} ->
            max_dur = Keyword.get(opts, :max_duration_s, @default_max_duration_s)
            {:ok, maybe_clip_duration(move, max_dur)}

          {:error, reason} ->
            {:error, reason}
        end

      :error ->
        {:error, {:move_not_found, name}}
    end
  end

  @doc "Build a map of `move_name => json_path` across all discovered catalog directories."
  @spec index_files(keyword()) :: %{String.t() => Path.t()}
  def index_files(opts \\ []) do
    opts
    |> search_dirs()
    |> Enum.reduce(%{}, fn dir, acc ->
      dir
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.reduce(acc, fn file, inner ->
        name = Path.basename(file, ".json")
        # Earlier search dirs take precedence
        Map.put_new(inner, name, file)
      end)
    end)
  end

  defp maybe_clip_duration(move, nil), do: move

  defp maybe_clip_duration(%RecordedMove{timestamps: ts, trajectory: traj} = move, max_s)
       when is_number(max_s) and max_s > 0 do
    case ts do
      [] ->
        move

      _ ->
        pairs = Enum.zip(ts, traj) |> Enum.take_while(fn {t, _} -> t <= max_s end)

        case pairs do
          [] ->
            move

          clipped ->
            {new_ts, new_traj} = Enum.unzip(clipped)
            %{move | timestamps: new_ts, trajectory: new_traj}
        end
    end
  end

  defp discover_hf_dataset_dirs do
    home = System.user_home() || ""
    hub = Path.join([home, ".cache", "huggingface", "hub"])

    patterns = [
      Path.join([hub, "datasets--pollen-robotics--reachy-mini-emotions-library", "snapshots", "*"]),
      Path.join([hub, "datasets--Anne-Charlotte--new-emotions", "snapshots", "*", "data"]),
      Path.join([hub, "datasets--Anne-Charlotte--new-emotions", "snapshots", "*"]),
      Path.join([hub, "datasets--pollen-robotics--reachy-mini-dances-library", "snapshots", "*"])
    ]

    Enum.flat_map(patterns, fn pat ->
      pat
      |> Path.wildcard()
      |> Enum.filter(&File.dir?/1)
      |> Enum.sort(:desc)
    end)
  end
end
