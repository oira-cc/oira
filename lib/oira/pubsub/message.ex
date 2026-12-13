defmodule Oira.PubSub.Message do
  @moduledoc """
  Typed message wrapper for PubSub events.

  ## Jose Valim Pattern: Data Structures First

  Define the message structure before the PubSub process.

  ## Usage

      message = Message.new(:actuator, [:motor, :stewart, 11], %PositionChanged{...})
      PubSub.publish(message)
  """

  @type t :: %__MODULE__{
          timestamp: integer(),
          source: atom(),
          topic: [atom()],
          payload: struct() | map()
        }

  @enforce_keys [:source, :topic, :payload]
  defstruct [:timestamp, :source, :topic, :payload]

  @doc "Create a new message with automatic timestamp"
  def new(source, topic, payload) do
    %__MODULE__{
      timestamp: System.monotonic_time(:nanosecond),
      source: source,
      topic: topic,
      payload: payload
    }
  end
end

# Payload structs for different message types

defmodule Oira.PubSub.Message.Motor.PositionChanged do
  @moduledoc "Motor position changed event"
  defstruct [:motor_id, :position, :previous_position]
end

defmodule Oira.PubSub.Message.Motor.Enabled do
  @moduledoc "Motor enabled event"
  defstruct [:motor_id]
end

defmodule Oira.PubSub.Message.Motor.Disabled do
  @moduledoc "Motor disabled event"
  defstruct [:motor_id]
end

defmodule Oira.PubSub.Message.Behavior.Started do
  @moduledoc "Behavior execution started"
  defstruct [:behavior, :motor_groups]
end

defmodule Oira.PubSub.Message.Behavior.Completed do
  @moduledoc "Behavior execution completed"
  defstruct [:behavior, :result, :duration_ms]
end

defmodule Oira.PubSub.Message.Safety.StateChanged do
  @moduledoc "Safety state changed"
  defstruct [:from_state, :to_state, :reason]
end
