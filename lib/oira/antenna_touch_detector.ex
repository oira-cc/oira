defmodule Oira.AntennaTouchDetector do
  @moduledoc """
  Pollen startup_app.AntennaTouchDetector, in radians. A new detector uses
  its first complete sample as the fixed reference until reset.
  """
  defstruct reference: nil, armed: false

  def update(%__MODULE__{reference: nil}, {r, l} = pair) when is_number(r) and is_number(l),
    do: {false, %__MODULE__{reference: pair, armed: true}}

  def update(%__MODULE__{reference: {r0, l0}} = state, {r, l})
      when is_number(r) and is_number(l) do
    delta = max(abs(r - r0), abs(l - l0))

    cond do
      state.armed and delta >= 0.25 -> {true, %{state | armed: false}}
      not state.armed and delta <= 0.10 -> {false, %{state | armed: true}}
      true -> {false, state}
    end
  end

  def update(state, _missing), do: {false, state}
end
