defmodule Oira.TestCase do
  @moduledoc """
  Base test case for Oira tests.

  Provides common setup and helper functions.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import Oira.TestCase.Helpers
    end
  end

  setup _tags do
    # Ensure mock backend is configured
    Application.put_env(:oira, :backend, :mock)
    :ok
  end
end

defmodule Oira.TestCase.Helpers do
  @moduledoc """
  Helper functions for tests.
  """

  @doc "Create neutral joint positions (all zeros)"
  def neutral_joints, do: List.duplicate(0.0, 9)

  @doc "Create random valid joint positions"
  def random_joints do
    limits = Oira.Limits.joint_limits()

    0..8
    |> Enum.map(fn idx ->
      {min, max} = Map.get(limits, idx)
      min + :rand.uniform() * (max - min)
    end)
  end

  @doc "Assert two floats are approximately equal"
  def assert_approx(actual, expected, tolerance \\ 0.001) do
    diff = abs(actual - expected)

    unless diff < tolerance do
      raise ExUnit.AssertionError,
        message: "Expected #{actual} to be approximately #{expected} (diff: #{diff})"
    end
  end
end
