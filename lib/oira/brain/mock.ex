defmodule Oira.Brain.Mock do
  @moduledoc """
  Deterministic offline fallback brain adapter for local development and tests.
  """

  @behaviour Oira.Brain

  alias Oira.Brain.Response

  @impl true
  def capabilities do
    %{streaming: true, vision: true, local: true, protocol: :mock}
  end

  @impl true
  def reply(messages, opts \\ []) when is_list(messages) do
    lang = Keyword.get(opts, :language, "en")

    last_user =
      messages
      |> Enum.reverse()
      |> Enum.find_value("", fn msg ->
        role = Map.get(msg, :role) || Map.get(msg, "role")
        if role in [:user, "user"], do: extract_text(Map.get(msg, :content) || Map.get(msg, "content"))
      end)

    text =
      if lang == "es" do
        "¡Hola! Te escucho claro. Has dicho: #{last_user}"
      else
        "Hi there! I heard you clearly. You said: #{last_user}"
      end

    {:ok,
     %Response{
       text: String.trim(text),
       provider: :mock,
       model: "oira-mock",
       language: lang,
       expression: :curious,
       latency_ms: 1
     }}
  end

  @impl true
  def stream_reply(messages, on_chunk, opts \\ []) when is_function(on_chunk, 1) do
    {:ok, %Response{text: text} = resp} = reply(messages, opts)
    on_chunk.(text)
    {:ok, resp}
  end

  defp extract_text(bin) when is_binary(bin), do: bin
  defp extract_text(parts) when is_list(parts) do
    parts
    |> Enum.map(fn
      %{"type" => "text", "text" => t} -> t
      %{type: "text", text: t} -> t
      _ -> ""
    end)
    |> Enum.join(" ")
  end
  defp extract_text(_), do: ""
end
