defmodule Oira.Command.Sequence do
  @moduledoc """
  Execute a sequence of commands with timing.

  Used for behaviors like nod, celebrate, wiggle, etc.

  ## Args

  - `:steps` - List of step maps with:
    - `:command` - Module implementing Oira.Command
    - `:args` - Args map for the command
    - `:delay_ms` - Delay after this step (optional, default 0)

  ## Example

      Sequence.execute(%{
        steps: [
          %{command: Move, args: %{motor_id: 17, delta: 300}, delay_ms: 300},
          %{command: Move, args: %{motor_id: 17, delta: -300}, delay_ms: 300},
          %{command: Move, args: %{motor_id: 17, delta: 0}, delay_ms: 0}
        ]
      })
  """
  @behaviour Oira.Command

  require Logger

  @impl true
  def execute(%{steps: steps}) when is_list(steps) do
    Enum.reduce_while(steps, :ok, fn step, _acc ->
      case execute_step(step) do
        :ok ->
          delay = Map.get(step, :delay_ms, 0)
          if delay > 0, do: Process.sleep(delay)
          {:cont, :ok}

        {:error, reason} ->
          Logger.error("[Sequence] Step failed: #{inspect(reason)}")
          {:halt, {:error, reason}}
      end
    end)
  end

  def execute(_), do: {:error, :invalid_steps}

  @impl true
  def validate(%{steps: steps}) when is_list(steps) do
    Enum.reduce_while(steps, :ok, fn step, _acc ->
      case validate_step(step) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def validate(_), do: {:error, :missing_steps}

  @impl true
  def cancel do
    # Sequence runs synchronously, cancellation handled by Runtime
    :ok
  end

  # Private

  defp execute_step(%{command: cmd, args: args}) do
    cmd.execute(args)
  end

  defp execute_step(invalid) do
    {:error, {:invalid_step, invalid}}
  end

  defp validate_step(%{command: cmd, args: args}) when is_atom(cmd) and is_map(args) do
    if function_exported?(cmd, :validate, 1) do
      cmd.validate(args)
    else
      :ok
    end
  end

  defp validate_step(_), do: {:error, :invalid_step_format}
end
