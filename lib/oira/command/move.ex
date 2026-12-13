defmodule Oira.Command.Move do
  @moduledoc """
  Move a single motor to a position.

  ## Args

  - `:motor_id` - Motor ID (10-18)
  - `:position` - Target position in ticks (absolute)

  Or for relative movement:
  - `:motor_id` - Motor ID
  - `:delta` - Offset from home position

  ## Examples

      # Absolute move
      Move.execute(%{motor_id: 17, position: 2300})

      # Relative move (from home)
      Move.execute(%{motor_id: 17, delta: 300})
  """
  @behaviour Oira.Command

  alias Oira.Motor.Actuator

  @impl true
  def execute(%{motor_id: id, position: pos}) do
    Actuator.move_absolute(id, pos)
  end

  def execute(%{motor_id: id, delta: delta}) do
    Actuator.move_relative(id, delta)
  end

  @impl true
  def validate(%{motor_id: id} = args) when is_integer(id) and id >= 10 and id <= 18 do
    cond do
      Map.has_key?(args, :position) and is_integer(args.position) -> :ok
      Map.has_key?(args, :delta) and is_integer(args.delta) -> :ok
      true -> {:error, :missing_position_or_delta}
    end
  end

  def validate(_), do: {:error, :invalid_motor_id}

  @impl true
  def cancel do
    # Move is atomic, nothing to cancel
    :ok
  end
end
