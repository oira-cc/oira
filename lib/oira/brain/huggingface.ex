defmodule Oira.Brain.HuggingFace do
  @moduledoc """
  Hugging Face Inference Providers (`router.huggingface.co`) adapter for `Oira.Brain`.

  Streams open-weight LLMs and Vision-Language Models directly to Oira's
  non-blocking BEAM conversation pipeline using the user's Hugging Face sign-in
  (`Oira.Companion.HFAuth`) — zero extra vendor keys, zero Python on the robot,
  and zero interference with 50 Hz Stewart IK motor motion or 30 fps live video!
  """

  @behaviour Oira.Brain

  alias Oira.Brain
  alias Oira.Brain.Response
  alias Oira.Companion.HFAuth
  alias Oira.MCP.ToolSpaces
  alias Oira.Tools.BeamIntrospect

  @default_base_url "https://router.huggingface.co/v1"
  @default_model "google/gemma-4-26B-A4B-it"
  @max_tool_rounds 2

  @impl true
  def capabilities do
    %{
      streaming: true,
      vision: true,
      local: false,
      protocol: :hf_inference_router
    }
  end

  @doc "Curated open-weight models verified live on Hugging Face Inference Providers (`router.huggingface.co`)."
  @spec recommended_models() :: [map()]
  def recommended_models do
    [
      %{id: "google/gemma-4-26B-A4B-it", label: "Google Gemma 4 26B-A4B (Fast Multimodal Vision + EN/ES — Default)"},
      %{id: "google/gemma-4-31B-it", label: "Google Gemma 4 31B IT (Deep Multimodal Tutor)"},
      %{id: "Qwen/Qwen3-VL-8B-Instruct", label: "Qwen 3 VL 8B (Fast Camera Vision + Chat)"},
      %{id: "Qwen/Qwen3-VL-30B-A3B-Instruct", label: "Qwen 3 VL 30B-A3B (Rich Multimodal Vision)"},
      %{id: "Qwen/Qwen3.8-27B", label: "Qwen 3.8 27B (Fast Multilingual Chat)"},
      %{id: "Qwen/Qwen2.5-72B-Instruct", label: "Qwen 2.5 72B Instruct (Bilingual EN/ES)"},
      %{id: "meta-llama/Llama-3.3-70B-Instruct", label: "Llama 3.3 70B Instruct (Warm Conversational)"}
    ]
  end

  @doc "Return the active Hugging Face Inference Router model ID."
  @spec default_model() :: String.t()
  def default_model do
    cfg = Application.get_env(:oira, :brain, [])

    Keyword.get(cfg, :hf_model) ||
      System.get_env("OIRA_HF_MODEL") ||
      @default_model
  end

  @impl true
  def reply(messages, opts \\ []) when is_list(messages) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, cfg} <- resolve_config(opts) do
      {tools, tool_map} = resolve_mcp_tools(opts)
      openai_messages = Brain.format_openai_messages(messages)

      case run_completion_with_tools(openai_messages, tools, tool_map, cfg, opts, 0, []) do
        {:ok, body, tools_used} ->
          text = body |> extract_reply_text() |> Brain.strip_think_tags()
          usage = body |> Map.get("usage", %{}) |> maybe_put_tools_used(tools_used)

          {:ok,
           %Response{
             text: String.trim(text),
             provider: :huggingface_router,
             model: cfg.model,
             language: Keyword.get(opts, :language, "en"),
             usage: usage,
             latency_ms: System.monotonic_time(:millisecond) - t0
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def stream_reply(messages, on_chunk, opts \\ [])
      when is_list(messages) and is_function(on_chunk, 1) do
    {tools, _tool_map} = resolve_mcp_tools(opts)

    if tools != [] do
      # When community MCP Tool Spaces are enabled, run the tool-capable loop
      # and stream the final spoken reply cleanly to `on_chunk`.
      case reply(messages, opts) do
        {:ok, %Response{text: text} = resp} ->
          if text != "", do: on_chunk.(text)
          {:ok, resp}

        err ->
          err
      end
    else
      do_stream_reply(messages, on_chunk, opts)
    end
  end

  defp do_stream_reply(messages, on_chunk, opts) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, cfg} <- resolve_config(opts) do
      url = String.trim_trailing(cfg.base_url, "/") <> "/chat/completions"

      payload = %{
        "model" => cfg.model,
        "messages" => Brain.format_openai_messages(messages),
        "max_tokens" => cfg.max_tokens,
        "temperature" => cfg.temperature,
        "stream" => true
      }

      into_fun = fn {:data, chunk}, {req, resp} ->
        acc = Req.Response.get_private(resp, :sse_acc, %{buffer: "", text: ""})
        {deltas, remaining} = Brain.parse_sse_deltas(acc.buffer <> chunk)

        Enum.each(deltas, fn delta ->
          if delta != "", do: on_chunk.(delta)
        end)

        updated = %{buffer: remaining, text: acc.text <> Enum.join(deltas)}
        {:cont, {req, Req.Response.put_private(resp, :sse_acc, updated)}}
      end

      req_opts =
        [
          url: url,
          headers: [{"authorization", "Bearer #{cfg.token}"}],
          json: payload,
          into: into_fun,
          receive_timeout: cfg.timeout_ms,
          retry: false
        ]
        |> maybe_put_plug(opts[:plug])

      case Req.post(req_opts) do
        {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
          acc = Req.Response.get_private(resp, :sse_acc, %{text: ""})

          text =
            if acc.text != "" do
              acc.text
            else
              extracted = extract_reply_text(resp.body)
              if extracted != "", do: on_chunk.(extracted)
              extracted
            end

          {:ok,
           %Response{
             text: text |> Brain.strip_think_tags() |> String.trim(),
             provider: :huggingface_router,
             model: cfg.model,
             language: Keyword.get(opts, :language, "en"),
             latency_ms: System.monotonic_time(:millisecond) - t0
           }}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http_error, status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # ===========================================================================
  # MCP Tool-Calling Loop (Non-Blocking BEAM Parallel Execution)
  # ===========================================================================

  defp resolve_mcp_tools(opts) do
    if Keyword.get(opts, :use_mcp_tools, true) do
      server = Keyword.get(opts, :tool_spaces_server, ToolSpaces)
      tool_opts = Keyword.get(opts, :tool_spaces_opts, [])
      {mcp_tools, mcp_map} = ToolSpaces.openai_tools(tool_opts, server)
      beam_name = BeamIntrospect.tool_name()
      play_name = BeamIntrospect.play_tool_name()

      builtins = [
        BeamIntrospect.chat_tool_spec(),
        BeamIntrospect.play_emotion_chat_tool_spec()
      ]

      merged_map =
        mcp_map
        |> Map.put(beam_name, :builtin_beam_introspect)
        |> Map.put(play_name, :builtin_play_emotion)

      {mcp_tools ++ builtins, merged_map}
    else
      {[], %{}}
    end
  end

  defp run_completion_with_tools(messages, tools, tool_map, cfg, opts, round, used_acc) do
    url = String.trim_trailing(cfg.base_url, "/") <> "/chat/completions"

    payload =
      %{
        "model" => cfg.model,
        "messages" => messages,
        "max_tokens" => cfg.max_tokens,
        "temperature" => cfg.temperature,
        "stream" => false
      }
      |> maybe_put_tools(tools, round < @max_tool_rounds)

    req_opts =
      [
        url: url,
        headers: [{"authorization", "Bearer #{cfg.token}"}],
        json: payload,
        receive_timeout: cfg.timeout_ms,
        retry: false
      ]
      |> maybe_put_plug(opts[:plug])

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        case extract_tool_calls(body) do
          [_ | _] = tool_calls when round < @max_tool_rounds and map_size(tool_map) > 0 ->
            {assistant_msg, tool_msgs, called_names} =
              execute_tool_calls(body, tool_calls, tool_map, opts)

            run_completion_with_tools(
              messages ++ [assistant_msg | tool_msgs],
              tools,
              tool_map,
              cfg,
              opts,
              round + 1,
              used_acc ++ called_names
            )

          _ ->
            {:ok, body, used_acc}
        end

      {:ok, %Req.Response{status: 400}} when tools != [] and round == 0 ->
        # Graceful fallback if a specific HF provider/model does not support `tools`
        run_completion_with_tools(messages, [], %{}, cfg, opts, 0, used_acc)

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp execute_tool_calls(body, tool_calls, tool_map, opts) do
    server = Keyword.get(opts, :tool_spaces_server, ToolSpaces)
    tool_opts = Keyword.get(opts, :tool_spaces_opts, [])

    assistant_msg =
      case get_in(body, ["choices", Access.at(0), "message"]) do
        %{} = msg -> msg
        _ -> %{"role" => "assistant", "content" => nil, "tool_calls" => tool_calls}
      end

    results =
      tool_calls
      |> Task.async_stream(
        fn tc ->
          call_id = tc["id"] || "call_#{System.unique_integer([:positive])}"
          fn_name = get_in(tc, ["function", "name"]) || ""
          raw_args = get_in(tc, ["function", "arguments"])

          content =
            case fn_name do
              "inspect_beam_runtime" ->
                {:ok, data} = BeamIntrospect.execute(raw_args)
                Jason.encode!(data)

              "play_emotion" ->
                {:ok, data} = BeamIntrospect.play_emotions(raw_args)
                Jason.encode!(data)

              _ ->
                case ToolSpaces.execute_openai_tool_call(fn_name, raw_args, tool_map, tool_opts, server) do
                  {:ok, text} -> text
                  {:error, reason} -> "Tool error: #{inspect(reason)}"
                end
            end

          {fn_name, %{"role" => "tool", "tool_call_id" => call_id, "name" => fn_name, "content" => content}}
        end,
        max_concurrency: 4,
        timeout: 22_000,
        on_timeout: :kill_task
      )
      |> Enum.flat_map(fn
        {:ok, item} -> [item]
        _ -> []
      end)

    called_names = Enum.map(results, &elem(&1, 0))
    tool_msgs = Enum.map(results, &elem(&1, 1))
    {assistant_msg, tool_msgs, called_names}
  end

  defp maybe_put_tools(payload, [_ | _] = tools, true),
    do: payload |> Map.put("tools", tools) |> Map.put("tool_choice", "auto")

  defp maybe_put_tools(payload, _, _), do: payload

  defp extract_tool_calls(%{"choices" => [%{"message" => %{"tool_calls" => [_ | _] = calls}} | _]}),
    do: calls

  defp extract_tool_calls(_), do: []

  defp maybe_put_tools_used(usage, []), do: usage
  defp maybe_put_tools_used(usage, used) when is_map(usage), do: Map.put(usage, "tools_used", used)
  defp maybe_put_tools_used(_, used), do: %{"tools_used" => used}

  # ===========================================================================
  # Helpers
  # ===========================================================================

  defp resolve_config(opts) do
    brain_cfg = Application.get_env(:oira, :brain, [])
    hf_server = Keyword.get(opts, :hf_auth_server, HFAuth)

    token =
      Keyword.get(opts, :api_key) ||
        Keyword.get(opts, :token) ||
        HFAuth.get_token(hf_server)

    if is_binary(token) and String.trim(token) != "" do
      {:ok,
       %{
         token: String.trim(token),
         base_url:
           Keyword.get(opts, :base_url) ||
             Keyword.get(brain_cfg, :hf_base_url) ||
             System.get_env("OIRA_HF_ROUTER_URL") ||
             @default_base_url,
         model:
           Keyword.get(opts, :model) ||
             Keyword.get(brain_cfg, :hf_model) ||
             System.get_env("OIRA_HF_MODEL") ||
             @default_model,
         max_tokens: Keyword.get(opts, :max_tokens, 450),
         temperature: Keyword.get(opts, :temperature, 0.7),
         timeout_ms: Keyword.get(opts, :timeout_ms, 45_000)
       }}
    else
      {:error, :hf_auth_required}
    end
  end

  defp maybe_put_plug(req_opts, nil), do: req_opts
  defp maybe_put_plug(req_opts, plug), do: Keyword.put(req_opts, :plug, plug)

  defp extract_reply_text(%{"choices" => [%{"message" => %{"content" => text}} | _]})
       when is_binary(text),
       do: text

  defp extract_reply_text(_), do: ""
end
