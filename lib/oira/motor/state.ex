defmodule Oira.Motor.State do
  @moduledoc """
  Runtime state for a motor. Mutable, stored in ETS.

  ## Jose Valim Pattern: Minimal State

  Only what's needed for coordination:
  - Current position (from hardware reads)
  - Home position (captured at enable)
  - Enabled flag (torque on/off)
  - Temperature (for safety monitoring)

  ## Why ETS?

  Multiple processes need fast concurrent reads:
  - Actuators read their own state
  - Behaviors check positions
  - LiveView displays values
  - Safety monitors temperature

  ETS with `read_concurrency: true` enables lock-free reads.
  """

  @type t :: %__MODULE__{
          id: non_neg_integer(),
          position: integer(),
          velocity: integer(),
          temperature: float(),
          enabled: boolean(),
          home: integer(),
          last_updated: integer()
        }

  defstruct [
    :id,
    position: 0,
    velocity: 0,
    temperature: 0.0,
    enabled: false,
    home: 0,
    last_updated: 0
  ]

  @doc "Create new state with ID"
  @spec new(non_neg_integer()) :: t()
  def new(id) when is_integer(id) do
    %__MODULE__{id: id, last_updated: System.monotonic_time(:nanosecond)}
  end

  @doc "Create state from hardware read"
  @spec from_position(non_neg_integer(), integer()) :: t()
  def from_position(id, position) when is_integer(id) and is_integer(position) do
    %__MODULE__{
      id: id,
      position: position,
      home: position,
      last_updated: System.monotonic_time(:nanosecond)
    }
  end

  @doc "Update position in state"
  @spec update_position(t(), integer()) :: t()
  def update_position(%__MODULE__{} = state, position) do
    %{state | position: position, last_updated: System.monotonic_time(:nanosecond)}
  end

  @doc "Mark state as enabled"
  @spec enable(t()) :: t()
  def enable(%__MODULE__{} = state) do
    %{state | enabled: true, last_updated: System.monotonic_time(:nanosecond)}
  end

  @doc "Mark state as disabled"
  @spec disable(t()) :: t()
  def disable(%__MODULE__{} = state) do
    %{state | enabled: false, last_updated: System.monotonic_time(:nanosecond)}
  end

  @doc "Update home position"
  @spec capture_home(t(), integer()) :: t()
  def capture_home(%__MODULE__{} = state, position) do
    %{state | home: position, last_updated: System.monotonic_time(:nanosecond)}
  end
end
