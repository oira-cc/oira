defmodule Oira.Command.Interpolate do
  @moduledoc """
  Smooth interpolation for multiple motors.

  Moves motors from their current positions to target positions
  using linear interpolation over a specified duration.

  ## Args

  - `:targets` - Map of motor_id => target_position
  - `:duration_ms` - Total duration in milliseconds
  - `:steps` - Number of interpolation steps (default: 50)

  ## Example

      Interpolate.execute(%{
        targets: %{11 => 2100, 12 => 1900, 13 => 2100},
        duration_ms: 2000,
        steps: 50
      })
  """
  @behaviour Oira.Command

  alias Oira.Motor.Actuator

  @default_steps 50

  @impl true
  def execute(%{targets: targets, duration_ms: duration_ms} = args) when is_map(targets) do
    steps = Map.get(args, :steps, @default_steps)
    step_delay = div(duration_ms, steps)

    # Read current positions for all motors
    start_positions =
      for {id, _target} <- targets, into: %{} do
        {:ok, state} = Actuator.get_state(id)
        {id, state.home}
      end

    # Interpolate
    for step <- 1..steps do
      t = step / steps

      for {id, target} <- targets do
        start = Map.get(start_positions, id)
        position = lerp(start, target, t)
        Actuator.move_absolute(id, position)
      end

      Process.sleep(step_delay)
    end

    :ok
  end

  def execute(_), do: {:error, :invalid_args}

  @impl true
  def validate(%{targets: targets, duration_ms: duration_ms})
      when is_map(targets) and is_integer(duration_ms) and duration_ms > 0 do
    :ok
  end

  def validate(_), do: {:error, :invalid_args}

  @impl true
  def cancel do
    # Interpolation runs synchronously, cancellation handled by Runtime
    :ok
  end

  # Linear interpolation
  defp lerp(a, b, t) do
    round(a + (b - a) * t)
  end
end
