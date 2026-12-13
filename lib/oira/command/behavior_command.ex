defmodule Oira.Command.BehaviorCommand do
  @moduledoc """
  Command wrapper for executing Behavior modules.

  This bridges the Command system (Phase 2) with the Behavior system (Phase 3).
  Behaviors are modules with callbacks, BehaviorCommand wraps them as Commands
  for execution via Runtime.

  ## Args

  - `:behavior_module` - The behavior module to execute (e.g., Oira.Behavior.Nod)
  - `:context` - Context map passed to behavior's execute/1

  ## Example

      Runtime.execute(BehaviorCommand, %{
        behavior_module: Oira.Behavior.Nod,
        context: []
      })
  """
  @behaviour Oira.Command

  alias Oira.PubSub
  alias Oira.PubSub.Message

  require Logger

  @impl true
  def execute(%{behavior_module: behavior_module, context: context}) do
    start_time = System.monotonic_time(:millisecond)

    # Execute the behavior
    result = behavior_module.execute(context)

    # Calculate duration
    duration_ms = System.monotonic_time(:millisecond) - start_time

    # Publish completion
    behavior_name = behavior_module_to_name(behavior_module)

    PubSub.publish([:behavior, :completed], %Message.Behavior.Completed{
      behavior: behavior_name,
      result: result,
      duration_ms: duration_ms
    })

    Logger.info("[BehaviorCommand] #{behavior_name} completed in #{duration_ms}ms")

    result
  end

  @impl true
  def validate(%{behavior_module: mod}) when is_atom(mod) do
    if function_exported?(mod, :execute, 1) do
      :ok
    else
      {:error, :invalid_behavior_module}
    end
  end

  def validate(_), do: {:error, :missing_behavior_module}

  @impl true
  def cancel do
    # Behaviors run synchronously, cancellation handled by Runtime
    :ok
  end

  # Convert module name to atom name for logging/pubsub
  defp behavior_module_to_name(module) do
    module
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
    |> String.to_atom()
  end
end
