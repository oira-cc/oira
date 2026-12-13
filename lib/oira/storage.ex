defmodule Oira.Storage do
  @moduledoc """
  Single source of truth for persistent runtime media & memory directories.

  Setting `OIRA_MEDIA_DIR` (or `OIRA_WORLD_DATA_DIR`, whose parent directory is
  used) stores camera snapshots and Hugging Face OAuth state outside the release
  directory so upgrades never wipe user login.
  """

  @spec media_root() :: String.t() | nil
  def media_root do
    cond do
      is_binary(env = System.get_env("OIRA_MEDIA_DIR")) and String.trim(env) != "" ->
        Path.expand(String.trim(env))

      is_binary(world_dir = System.get_env("OIRA_WORLD_DATA_DIR")) and String.trim(world_dir) != "" ->
        world_dir |> String.trim() |> Path.expand() |> Path.dirname()

      true ->
        nil
    end
  end

  @doc "Directory for explicit cued camera snapshots (`/snapshots/*`)."
  @spec snapshots_dir() :: String.t()
  def snapshots_dir, do: subdir("snapshots", "priv/snapshots")

  @doc "Directory for persistent runtime config (HF OAuth, access grants, telemetry)."
  @spec memory_dir() :: String.t()
  def memory_dir do
    case String.trim(System.get_env("OIRA_WORLD_DATA_DIR", "")) do
      dir when dir != "" -> Path.expand(dir)
      _ -> Path.join(Application.app_dir(:oira, "priv"), "memory")
    end
  end

  @spec url_exists?(String.t() | nil) :: boolean()
  def url_exists?("/snapshots/" <> file),
    do: File.regular?(Path.join(snapshots_dir(), Path.basename(file)))

  def url_exists?(_), do: false

  defp subdir(name, priv_fallback) do
    case media_root() do
      nil -> Application.app_dir(:oira, priv_fallback)
      root -> Path.join(root, name)
    end
  end
end
