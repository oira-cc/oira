defmodule Oira.MCP.ToolSpaces do
  @moduledoc """
  Pure-Elixir outbound MCP (Model Context Protocol) client for **Hugging Face Tool Spaces**.

  Lets Oira discover and invoke safe community Tool Spaces (such as Pollen
  Robotics' `pollen-robotics/reachy-mini-search-tool` and
  `pollen-robotics/reachy-mini-weather-tool`, or any custom HF Space exposing
  Gradio / Streamable HTTP MCP) with **zero Python on the CM4**.

  ## Parent-First Safety
  - Pre-seeded Tool Spaces start **disabled by default** until a parent
    explicitly enables them in Oira Studio (`/studio?tab=ai`).
  - `call_tool/4` refuses any Space that is not explicitly enabled.
  - Automatically forwards the user's Hugging Face token from `Oira.Companion.HFAuth`
    so private or rate-limited Spaces work seamlessly.
  """

  use GenServer
  require Logger

  alias Oira.Companion.HFAuth
  alias Oira.Storage
  alias Phoenix.PubSub

  @topic "mcp:tool_spaces"
  @mcp_protocol_version "2024-11-05"

  @default_spaces [
    %{
      id: "pollen-robotics/reachy-mini-search-tool",
      label: "Reachy Mini Web Search",
      description: "Live factual search powered by Pollen Robotics' Hugging Face MCP Tool Space.",
      enabled: false,
      builtin: true
    },
    %{
      id: "pollen-robotics/reachy-mini-weather-tool",
      label: "Reachy Mini Weather",
      description: "Real-time weather forecasts via Pollen Robotics' Hugging Face MCP Tool Space.",
      enabled: false,
      builtin: true
    }
  ]

  defstruct [
    :path,
    spaces: [],
    tools_cache: %{},
    http_post: nil,
    hf_auth_server: HFAuth
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "List all configured HF MCP Tool Spaces with their live URL and cached tools."
  @spec list_spaces(GenServer.server()) :: [map()]
  def list_spaces(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil ->
        Enum.map(@default_spaces, &enrich_space(&1, %{}))

      pid ->
        GenServer.call(pid, :list_spaces)
    end
  end

  @doc "List only parent-enabled HF MCP Tool Spaces."
  @spec enabled_spaces(GenServer.server()) :: [map()]
  def enabled_spaces(server \\ __MODULE__) do
    server |> list_spaces() |> Enum.filter(& &1.enabled)
  end

  @doc "Add a custom Hugging Face Tool Space (`owner/space-name`). Disabled by default."
  @spec add_space(String.t(), keyword(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def add_space(space_id, opts \\ [], server \\ __MODULE__) when is_binary(space_id) do
    trimmed = String.trim(space_id)

    if valid_space_id?(trimmed) do
      case GenServer.whereis(server) do
        nil -> {:error, :tool_spaces_not_running}
        pid -> GenServer.call(pid, {:add_space, trimmed, opts})
      end
    else
      {:error, :invalid_space_id}
    end
  end

  @doc "Enable or disable a configured Tool Space."
  @spec set_enabled(String.t(), boolean(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def set_enabled(space_id, enabled?, server \\ __MODULE__)
      when is_binary(space_id) and is_boolean(enabled?) do
    case GenServer.whereis(server) do
      nil -> {:error, :tool_spaces_not_running}
      pid -> GenServer.call(pid, {:set_enabled, space_id, enabled?})
    end
  end

  @doc "Remove a custom Tool Space by ID."
  @spec remove_space(String.t(), GenServer.server()) :: :ok | {:error, term()}
  def remove_space(space_id, server \\ __MODULE__) when is_binary(space_id) do
    case GenServer.whereis(server) do
      nil -> {:error, :tool_spaces_not_running}
      pid -> GenServer.call(pid, {:remove_space, space_id})
    end
  end

  @doc "Discover MCP tools advertised by a specific enabled Space (via JSON-RPC `tools/list`)."
  @spec discover_tools(String.t(), keyword(), GenServer.server()) ::
          {:ok, [map()]} | {:error, term()}
  def discover_tools(space_id, opts \\ [], server \\ __MODULE__) when is_binary(space_id) do
    case GenServer.whereis(server) do
      nil -> {:error, :tool_spaces_not_running}
      pid -> GenServer.call(pid, {:discover_tools, space_id, opts}, 15_000)
    end
  end

  @doc "Invoke an MCP tool on an enabled Hugging Face Tool Space (`tools/call`)."
  @spec call_tool(String.t(), String.t(), map(), keyword(), GenServer.server()) ::
          {:ok, map()} | {:error, term()}
  def call_tool(space_id, tool_name, arguments \\ %{}, opts \\ [], server \\ __MODULE__)
      when is_binary(space_id) and is_binary(tool_name) and is_map(arguments) do
    case GenServer.whereis(server) do
      nil -> {:error, :tool_spaces_not_running}
      pid -> GenServer.call(pid, {:call_tool, space_id, tool_name, arguments, opts}, 20_000)
    end
  end

  @doc """
  Build OpenAI-compatible `tools` definitions and a reverse lookup map
  `%{openai_fn_name => {space_id, mcp_tool_name}}` for all currently **enabled**
  Hugging Face MCP Tool Spaces.

  Auto-discovers tools on enabled spaces whose cache is empty, gracefully
  skipping unreachable spaces so live voice turns never fail.
  """
  @spec openai_tools(keyword(), GenServer.server()) :: {[map()], %{String.t() => {String.t(), String.t()}}}
  def openai_tools(opts \\ [], server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil ->
        {[], %{}}

      _pid ->
        enabled = enabled_spaces(server)

        Enum.reduce(enabled, {[], %{}}, fn space, {tools_acc, map_acc} ->
          discovered =
            case space.tools do
              [_ | _] = cached ->
                cached

              _ ->
                if Keyword.get(opts, :auto_discover, true) do
                  case discover_tools(space.id, opts, server) do
                    {:ok, list} when is_list(list) -> list
                    _ -> []
                  end
                else
                  []
                end
            end

          Enum.reduce(discovered, {tools_acc, map_acc}, fn tool, {t_acc, m_acc} ->
            fn_name = encode_openai_fn_name(space.id, tool.name, m_acc)

            tool_def = %{
              "type" => "function",
              "function" => %{
                "name" => fn_name,
                "description" => String.slice("[#{space.label}] #{tool.description}", 0, 500),
                "parameters" => normalize_tool_schema(tool.input_schema)
              }
            }

            {t_acc ++ [tool_def], Map.put(m_acc, fn_name, {space.id, tool.name})}
          end)
        end)
    end
  end

  @doc """
  Execute a single OpenAI-format tool call returned by an LLM (`function.name` +
  JSON arguments) against the mapped enabled Hugging Face MCP Tool Space.
  Returns a compact UTF-8 text summary ready for a `role: "tool"` message.
  """
  @spec execute_openai_tool_call(
          String.t(),
          String.t() | map() | nil,
          %{String.t() => {String.t(), String.t()}},
          keyword(),
          GenServer.server()
        ) :: {:ok, String.t()} | {:error, term()}
  def execute_openai_tool_call(fn_name, raw_args, tool_map, opts \\ [], server \\ __MODULE__)
      when is_binary(fn_name) and is_map(tool_map) do
    with {space_id, tool_name} <- Map.get(tool_map, fn_name) || {:error, :unknown_tool},
         {:ok, args} <- decode_tool_args(raw_args),
         {:ok, result} <- call_tool(space_id, tool_name, args, opts, server) do
      {:ok, format_mcp_tool_result(result)}
    end
  end

  defp encode_openai_fn_name(space_id, tool_name, existing_map) do
    space_slug =
      space_id
      |> String.split("/")
      |> List.last()
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")
      |> String.slice(0, 24)

    tool_slug =
      tool_name
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "_")
      |> String.trim("_")
      |> String.slice(0, 28)

    base = "mcp_#{space_slug}_#{tool_slug}" |> String.slice(0, 60)

    if Map.has_key?(existing_map, base) do
      "#{String.slice(base, 0, 54)}_#{map_size(existing_map) + 1}"
    else
      base
    end
  end

  defp normalize_tool_schema(%{"type" => "object"} = schema), do: schema

  defp normalize_tool_schema(schema) when is_map(schema) and map_size(schema) > 0 do
    Map.put_new(schema, "type", "object")
  end

  defp normalize_tool_schema(_), do: %{"type" => "object", "properties" => %{}}

  defp decode_tool_args(nil), do: {:ok, %{}}
  defp decode_tool_args(""), do: {:ok, %{}}
  defp decode_tool_args(map) when is_map(map), do: {:ok, map}

  defp decode_tool_args(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:ok, %{}}
    end
  end

  defp decode_tool_args(_), do: {:ok, %{}}

  defp format_mcp_tool_result(%{"content" => items}) when is_list(items) do
    items
    |> Enum.map(fn
      %{"text" => text} when is_binary(text) -> text
      other -> Jason.encode!(other)
    end)
    |> Enum.join("\n")
    |> String.slice(0, 4_000)
  end

  defp format_mcp_tool_result(other) when is_map(other) do
    other |> Jason.encode!() |> String.slice(0, 4_000)
  end

  defp format_mcp_tool_result(other), do: other |> to_string() |> String.slice(0, 4_000)

  @doc "Validate a Hugging Face Space ID (`owner/space-name`)."
  @spec valid_space_id?(String.t()) :: boolean()
  def valid_space_id?(space_id) when is_binary(space_id) do
    Regex.match?(~r/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\/[a-zA-Z0-9][a-zA-Z0-9._-]{0,95}$/, space_id)
  end

  def valid_space_id?(_), do: false

  @doc "Resolve a Hugging Face Space ID (`owner/space_name`) to its canonical Streamable HTTP MCP URL."
  @spec space_mcp_url(String.t()) :: String.t()
  def space_mcp_url(space_id) when is_binary(space_id) do
    [owner, name] = String.split(space_id, "/", parts: 2)
    slug = "#{owner}-#{name}" |> String.downcase() |> String.replace(~r/[^a-z0-9-]+/, "-")
    "https://#{slug}.hf.space/gradio_api/mcp/"
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    data_dir =
      opts
      |> Keyword.get(:data_dir, Storage.memory_dir())
      |> Path.expand()

    File.mkdir_p!(data_dir)
    path = Path.join(data_dir, "tool_spaces.json")

    spaces = load_or_seed_spaces(path)

    {:ok,
     %__MODULE__{
       path: path,
       spaces: spaces,
       http_post: Keyword.get(opts, :http_post, &default_http_post/3),
       hf_auth_server: Keyword.get(opts, :hf_auth_server, HFAuth)
     }}
  end

  @impl true
  def handle_call(:list_spaces, _from, state) do
    {:reply, Enum.map(state.spaces, &enrich_space(&1, state.tools_cache)), state}
  end

  def handle_call({:add_space, space_id, opts}, _from, state) do
    case Enum.find(state.spaces, &(&1.id == space_id)) do
      %{} = existing ->
        {:reply, {:ok, enrich_space(existing, state.tools_cache)}, state}

      nil ->
        entry = %{
          id: space_id,
          label: Keyword.get(opts, :label) || space_id,
          description: Keyword.get(opts, :description, "Custom Hugging Face MCP Tool Space."),
          enabled: Keyword.get(opts, :enabled, false),
          builtin: false,
          mcp_url: Keyword.get(opts, :mcp_url)
        }

        updated = state.spaces ++ [entry]
        :ok = persist_spaces(state.path, updated)
        new_state = %{state | spaces: updated}
        broadcast(new_state)
        {:reply, {:ok, enrich_space(entry, new_state.tools_cache)}, new_state}
    end
  end

  def handle_call({:set_enabled, space_id, enabled?}, _from, state) do
    case Enum.find_index(state.spaces, &(&1.id == space_id)) do
      nil ->
        {:reply, {:error, :unknown_space}, state}

      idx ->
        updated_space = state.spaces |> Enum.at(idx) |> Map.put(:enabled, enabled?)
        updated = List.replace_at(state.spaces, idx, updated_space)
        :ok = persist_spaces(state.path, updated)
        new_state = %{state | spaces: updated}
        Logger.info("[MCP.ToolSpaces] Space #{space_id} enabled=#{enabled?}")
        broadcast(new_state)
        {:reply, {:ok, enrich_space(updated_space, new_state.tools_cache)}, new_state}
    end
  end

  def handle_call({:remove_space, space_id}, _from, state) do
    case Enum.find(state.spaces, &(&1.id == space_id)) do
      nil ->
        {:reply, {:error, :unknown_space}, state}

      %{builtin: true} ->
        {:reply, {:error, :cannot_remove_builtin_space}, state}

      _ ->
        updated = Enum.reject(state.spaces, &(&1.id == space_id))
        cache = Map.delete(state.tools_cache, space_id)
        :ok = persist_spaces(state.path, updated)
        new_state = %{state | spaces: updated, tools_cache: cache}
        broadcast(new_state)
        {:reply, :ok, new_state}
    end
  end

  def handle_call({:discover_tools, space_id, opts}, _from, state) do
    with {:ok, space} <- find_space(state.spaces, space_id),
         http_post = Keyword.get(opts, :http_post, state.http_post),
         token = resolve_token(opts, state.hf_auth_server),
         url = Map.get(space, :mcp_url) || space_mcp_url(space.id),
         {:ok, %{"tools" => tools}} when is_list(tools) <-
           mcp_rpc(url, token, "tools/list", %{}, http_post) do
      normalized =
        Enum.map(tools, fn t ->
          %{
            name: t["name"] || "",
            description: t["description"] || "",
            input_schema: t["inputSchema"] || %{}
          }
        end)

      new_state = %{state | tools_cache: Map.put(state.tools_cache, space_id, normalized)}
      broadcast(new_state)
      {:reply, {:ok, normalized}, new_state}
    else
      {:ok, other} -> {:reply, {:error, {:unexpected_mcp_response, other}}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:call_tool, space_id, tool_name, arguments, opts}, _from, state) do
    with {:ok, space} <- find_space(state.spaces, space_id),
         true <- space.enabled or {:error, :space_disabled},
         http_post = Keyword.get(opts, :http_post, state.http_post),
         token = resolve_token(opts, state.hf_auth_server),
         url = Map.get(space, :mcp_url) || space_mcp_url(space.id),
         {:ok, result} <-
           mcp_rpc(url, token, "tools/call", %{"name" => tool_name, "arguments" => arguments}, http_post) do
      {:reply, {:ok, result}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # ===========================================================================
  # Streamable HTTP MCP JSON-RPC 2.0 Client
  # ===========================================================================

  defp mcp_rpc(url, token, method, params, http_post) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => System.unique_integer([:positive]),
      "method" => method,
      "params" => params
    }

    headers =
      [
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", @mcp_protocol_version}
      ] ++
        if(is_binary(token) and token != "", do: [{"authorization", "Bearer #{token}"}], else: [])

    case http_post.(url, headers, payload) do
      {:ok, status, body} when status in 200..299 ->
        extract_rpc_result(body)

      {:ok, status, body} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp extract_rpc_result(%{"result" => result}), do: {:ok, result}
  defp extract_rpc_result(%{"error" => err}), do: {:error, {:mcp_error, err}}

  defp extract_rpc_result(raw) when is_binary(raw) do
    # Support Streamable HTTP `text/event-stream` single-shot MCP responses
    data_line =
      raw
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.find(&String.starts_with?(&1, "data: "))

    json_str =
      case data_line do
        "data: " <> rest -> rest
        _ -> raw
      end

    case Jason.decode(json_str) do
      {:ok, decoded} when is_map(decoded) -> extract_rpc_result(decoded)
      _ -> {:error, :invalid_mcp_json}
    end
  end

  defp extract_rpc_result(_), do: {:error, :invalid_mcp_response}

  defp default_http_post(url, headers, payload) do
    case Req.post(url, headers: headers, json: payload, receive_timeout: 15_000, retry: false) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_token(opts, hf_auth_server) do
    Keyword.get(opts, :token) || HFAuth.get_token(hf_auth_server)
  end

  defp find_space(spaces, space_id) do
    case Enum.find(spaces, &(&1.id == space_id)) do
      nil -> {:error, :unknown_space}
      space -> {:ok, space}
    end
  end

  defp enrich_space(space, tools_cache) do
    tools = Map.get(tools_cache, space.id, [])

    space
    |> Map.put(:mcp_url, Map.get(space, :mcp_url) || space_mcp_url(space.id))
    |> Map.put(:tools, tools)
    |> Map.put(:tool_count, length(tools))
  end

  defp load_or_seed_spaces(path) do
    with true <- File.regular?(path),
         {:ok, raw} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(raw) do
      loaded =
        Enum.flat_map(list, fn
          %{"id" => id} = item when is_binary(id) ->
            [
              %{
                id: id,
                label: item["label"] || id,
                description: item["description"] || "",
                enabled: item["enabled"] == true,
                builtin: item["builtin"] == true,
                mcp_url: item["mcp_url"]
              }
            ]

          _ ->
            []
        end)

      existing_ids = MapSet.new(loaded, & &1.id)
      missing_defaults = Enum.reject(@default_spaces, &MapSet.member?(existing_ids, &1.id))
      loaded ++ missing_defaults
    else
      _ -> @default_spaces
    end
  end

  defp persist_spaces(path, spaces) do
    tmp = path <> ".tmp"
    payload = Jason.encode!(spaces, pretty: true)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, payload),
         :ok <- File.rename(tmp, path) do
      :ok
    end
  end

  defp broadcast(state) do
    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(
        Oira.PubSub,
        @topic,
        {:mcp_tool_spaces_updated, Enum.map(state.spaces, &enrich_space(&1, state.tools_cache))}
      )
    end
  end
end
