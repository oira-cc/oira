defmodule Oira.PubSub do
  @moduledoc """
  Hierarchical PubSub for robot events.

  ## Topic Structure

  Topics are lists of atoms that form a hierarchy:

      [:motor]                 → All motor events
      [:motor, :stewart]       → Stewart motor events
      [:motor, :stewart, 11]   → Specific motor events
      [:motor, :antenna]       → Antenna motor events
      [:behavior, :started]    → Behavior lifecycle
      [:behavior, :completed]  → Behavior lifecycle
      [:safety]                → Safety state changes

  ## Hierarchical Delivery

  When publishing to `[:motor, :stewart, 11]`, subscribers receive:
  - Subscribers to `[:motor, :stewart, 11]` (exact match)
  - Subscribers to `[:motor, :stewart]` (parent)
  - Subscribers to `[:motor]` (grandparent)

  ## Usage

      # Subscribe
      PubSub.subscribe([:motor])
      PubSub.subscribe([:behavior, :completed])

      # Publish
      PubSub.publish([:motor, :stewart, 11], %PositionChanged{...})

      # Receive in GenServer/LiveView
      def handle_info({:oira, topic, message}, state) do
        # topic is the original topic, e.g., [:motor, :stewart, 11]
        # message is the payload
      end
  """

  alias Phoenix.PubSub, as: PhxPubSub

  @pubsub Oira.PubSub

  @doc "Subscribe to a topic"
  @spec subscribe([atom()]) :: :ok | {:error, term()}
  def subscribe(topic) when is_list(topic) do
    topic_string = topic_to_string(topic)
    PhxPubSub.subscribe(@pubsub, topic_string)
  end

  @doc "Unsubscribe from a topic"
  @spec unsubscribe([atom()]) :: :ok | {:error, term()}
  def unsubscribe(topic) when is_list(topic) do
    topic_string = topic_to_string(topic)
    PhxPubSub.unsubscribe(@pubsub, topic_string)
  end

  @doc "Publish message to topic and all ancestor topics"
  @spec publish([atom()], term()) :: :ok
  def publish(topic, message) when is_list(topic) do
    # Publish to exact topic
    PhxPubSub.broadcast(@pubsub, topic_to_string(topic), {:oira, topic, message})

    # Publish to all ancestor topics
    publish_to_ancestors(topic, message)

    :ok
  end

  @doc "Publish a Message struct (extracts topic from message)"
  @spec publish(Oira.PubSub.Message.t()) :: :ok
  def publish(%Oira.PubSub.Message{topic: topic, payload: payload}) do
    publish(topic, payload)
  end

  # Publish to parent topics recursively
  defp publish_to_ancestors(topic, message) when length(topic) > 1 do
    parent = Enum.drop(topic, -1)
    PhxPubSub.broadcast(@pubsub, topic_to_string(parent), {:oira, topic, message})
    publish_to_ancestors(parent, message)
  end

  defp publish_to_ancestors(_topic, _message), do: :ok

  # Convert topic list to string for Phoenix.PubSub
  defp topic_to_string(topic) do
    topic
    |> Enum.map(&to_string/1)
    |> Enum.join(":")
  end
end
