defmodule Oira.Edition do
  @moduledoc """
  Runtime edition selector for Oira Open Core (`:showcase` default).
  """

  @default_edition :showcase

  @spec current() :: :showcase | :full
  def current do
    case Application.get_env(:oira, :edition) || System.get_env("OIRA_EDITION") do
      :showcase -> :showcase
      "showcase" -> :showcase
      :full -> :full
      "full" -> :full
      _ -> @default_edition
    end
  end

  @spec showcase?() :: boolean()
  def showcase?, do: current() == :showcase

  @spec full?() :: boolean()
  def full?, do: current() == :full

  @spec home_path() :: String.t()
  def home_path, do: "/showcase"
end
