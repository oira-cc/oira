defmodule Oira.Brain do
  @moduledoc """
  Hexagonal port (Elixir Behaviour) for Oira's conversational & vision AI brain.

  Adapters in Oira Open Core:
  - `Oira.Brain.HuggingFace` — Hugging Face Inference Providers (`google/gemma-4-26B-A4B-it` + MCP tools)
  - `Oira.Brain.Mock` — Deterministic offline mock for local tests and development
  """

  defmodule Response do
    @moduledoc "Normalized reply returned by any `Oira.Brain` adapter."
    @derive Jason.Encoder
    defstruct [
      :text,
      :provider,
      :model,
      language: "en",
      expression: :curious,
      tool_calls: [],
      usage: %{},
      latency_ms: 0
    ]

    @type t :: %__MODULE__{
            text: String.t(),
            provider: atom() | String.t(),
            model: String.t() | nil,
            language: String.t(),
            expression: atom(),
            tool_calls: [map()],
            usage: map(),
            latency_ms: non_neg_integer()
          }
  end

  @type message :: %{
          required(:role) => :system | :user | :assistant | String.t(),
          required(:content) => String.t() | [map()],
          optional(:image_base64) => String.t() | nil,
          optional(:image_mime) => String.t() | nil
        }

  @callback reply(messages :: [message()], opts :: keyword()) ::
              {:ok, Response.t()} | {:error, term()}

  @callback stream_reply(
              messages :: [message()],
              on_chunk :: (String.t() -> any()),
              opts :: keyword()
            ) :: {:ok, Response.t()} | {:error, term()}

  @callback capabilities() :: %{
              required(:streaming) => boolean(),
              required(:vision) => boolean(),
              required(:local) => boolean(),
              optional(atom()) => term()
            }

  @adapters %{
    "huggingface" => Oira.Brain.HuggingFace,
    "mock" => Oira.Brain.Mock
  }

  @spec available_adapters() :: %{String.t() => module()}
  def available_adapters, do: @adapters

  @spec adapter_key(module()) :: String.t()
  def adapter_key(mod) do
    Enum.find_value(@adapters, "huggingface", fn {k, v} -> if v == mod, do: k end)
  end

  @spec set_adapter(module() | String.t()) :: :ok | {:error, :unknown_adapter}
  def set_adapter(key) when is_binary(key) do
    case Map.fetch(@adapters, key) do
      {:ok, mod} -> set_adapter(mod)
      :error -> {:error, :unknown_adapter}
    end
  end

  def set_adapter(mod) when is_atom(mod) do
    if mod in Map.values(@adapters) do
      cfg = Application.get_env(:oira, :brain, [])
      Application.put_env(:oira, :brain, Keyword.put(cfg, :adapter, mod))
      :ok
    else
      {:error, :unknown_adapter}
    end
  end

  @spec adapter(keyword()) :: module()
  def adapter(opts \\ []) do
    Keyword.get(opts, :adapter) ||
      Application.get_env(:oira, :brain, [])
      |> Keyword.get(:adapter, Oira.Brain.HuggingFace)
  end

  @spec hf_model() :: String.t()
  def hf_model, do: Oira.Brain.HuggingFace.default_model()

  @spec model() :: String.t()
  def model, do: hf_model()

  @spec set_hf_model(String.t() | nil) :: :ok
  def set_hf_model(model) when is_binary(model) do
    trimmed = String.trim(model)
    cfg = Application.get_env(:oira, :brain, [])

    updated =
      if trimmed == "", do: Keyword.delete(cfg, :hf_model), else: Keyword.put(cfg, :hf_model, trimmed)

    Application.put_env(:oira, :brain, updated)
    :ok
  end

  def set_hf_model(_), do: :ok

  @spec reply([message()], keyword()) :: {:ok, Response.t()} | {:error, term()}
  def reply(messages, opts \\ []) when is_list(messages) do
    adapter(opts).reply(messages, opts)
  end

  @spec stream_reply([message()], (String.t() -> any()), keyword()) ::
          {:ok, Response.t()} | {:error, term()}
  def stream_reply(messages, on_chunk, opts \\ [])
      when is_list(messages) and is_function(on_chunk, 1) do
    adapter(opts).stream_reply(messages, on_chunk, opts)
  end

  @spec capabilities(keyword()) :: map()
  def capabilities(opts \\ []) do
    adapter(opts).capabilities()
  end

  @doc """
  Format messages into OpenAI-compatible JSON maps, expanding optional
  `:image_base64` fields into multimodal `image_url` content parts.
  """
  @spec format_openai_messages([message()]) :: [map()]
  def format_openai_messages(messages) when is_list(messages) do
    Enum.map(messages, fn msg ->
      role = to_string(Map.get(msg, :role) || Map.get(msg, "role") || "user")
      content = Map.get(msg, :content) || Map.get(msg, "content") || ""
      image_b64 = Map.get(msg, :image_base64) || Map.get(msg, "image_base64")
      mime = Map.get(msg, :image_mime) || Map.get(msg, "image_mime") || "image/jpeg"

      if is_binary(image_b64) and image_b64 != "" do
        %{
          "role" => role,
          "content" => [
            %{"type" => "text", "text" => to_string(content)},
            %{"type" => "image_url", "image_url" => %{"url" => "data:#{mime};base64,#{image_b64}"}}
          ]
        }
      else
        %{"role" => role, "content" => content}
      end
    end)
  end

  @doc false
  @spec strip_think_tags(String.t() | term()) :: String.t()
  def strip_think_tags(text) when is_binary(text) do
    text
    |> String.replace(~r/<think>.*?<\/think>/su, "")
    |> String.replace(~r/<think>.*\z/su, "")
    |> String.trim()
  end

  def strip_think_tags(_), do: ""

  @doc false
  @spec parse_sse_deltas(String.t()) :: {[String.t()], String.t()}
  def parse_sse_deltas(data) when is_binary(data) do
    lines = String.split(data, "\n")

    {complete, incomplete} =
      if String.ends_with?(data, "\n") do
        {lines, ""}
      else
        {Enum.slice(lines, 0..-2//1), List.last(lines) || ""}
      end

    deltas =
      Enum.flat_map(complete, fn line ->
        case String.trim(line) do
          "data: [DONE]" ->
            []

          "data: " <> json ->
            case Jason.decode(json) do
              {:ok, %{"choices" => [%{"delta" => %{"content" => delta}} | _]}}
              when is_binary(delta) ->
                [delta]

              _ ->
                []
            end

          _ ->
            []
        end
      end)

    {deltas, incomplete}
  end
end
