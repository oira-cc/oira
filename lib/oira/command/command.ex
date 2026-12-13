defmodule Oira.Command do
  @moduledoc """
  Behaviour for executable commands.

  ## Jose Valim Pattern

  Commands are data-first units of work. The behaviour defines:
  - `execute/1` - Execute with args map
  - `cancel/0` - Stop execution (optional for atomic commands)

  ## Usage

      defmodule MyCommand do
        @behaviour Oira.Command

        @impl true
        def execute(%{motor_id: id, position: pos}) do
          Actuator.move_absolute(id, pos)
        end

        @impl true
        def cancel, do: :ok
      end
  """

  @type result :: :ok | {:error, term()}

  @doc "Execute the command with given args"
  @callback execute(args :: map()) :: result()

  @doc "Cancel the command (for long-running commands)"
  @callback cancel() :: :ok

  @doc "Validate args before execution"
  @callback validate(args :: map()) :: :ok | {:error, term()}

  @optional_callbacks [validate: 1, cancel: 0]
end
