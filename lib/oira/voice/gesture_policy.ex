defmodule Oira.Voice.GesturePolicy do
  @moduledoc """
  Trained feeling/gesture policy organ powered by Hugging Face's
  `HuggingFaceM4/reachy-gestures` multilingual MiniLM INT8 ONNX classifier.

  Supports BOTH trained policy heads:
  - `:react` — immediate physical reaction to what the **human just said**
  - `:say`   — expressive recorded emotion for what **Oira is about to say**

  Runs ONNX Runtime in a dedicated, BEAM-supervised OS port (`gesture_policy_port.py`)
  so ML inference NEVER blocks BEAM's 50 Hz real-time motor schedulers. When the
  ONNX model is not present (host/simulator/CI tests), gracefully degrades to a
  deterministic bilingual EN/ES heuristic classifier so tests and simulations run
  100% offline with zero crashes.
  """

  use GenServer
  require Logger

  alias Oira.Voice.GestureNif

  @calm_moves ~w(understanding2 thoughtful2 helpful1 welcoming2 calming1)

  defstruct [
    :port,
    :python_bin,
    :script_path,
    rust_ready: false,
    onnx_ready: false,
    say_labels: 0,
    react_labels: 0,
    level: "when_sure",
    next_id: 1,
    pending: %{},
    calm_idx: 0,
    line_buf: ""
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

  @doc """
  Predict the best recorded Reachy Mini emotion name for `text` and `kind` (`:say` | `:react`).

  Returns `{:ok, %{move: String.t() | nil, confidence: float(), source: :onnx | :heuristic, latency_ms: number()}}`.
  """
  @spec predict(String.t(), :say | :react, keyword()) :: {:ok, map()}
  def predict(text, kind \\ :say, opts \\ []) when is_binary(text) and kind in [:say, :react] do
    server = Keyword.get(opts, :server, __MODULE__)
    default_level = if kind == :say, do: "every_sentence", else: "when_sure"
    level = Keyword.get(opts, :level, default_level)

    if server_alive?(server) do
      GenServer.call(server, {:predict, text, kind, level}, Keyword.get(opts, :timeout_ms, 2_500))
    else
      {:ok, heuristic_match(text, kind)}
    end
  catch
    :exit, _ -> {:ok, heuristic_match(text, kind)}
  end

  @doc "Return whether the native HuggingFaceM4/reachy-gestures ONNX worker is loaded."
  @spec onnx_ready?(GenServer.server()) :: boolean()
  def onnx_ready?(server \\ __MODULE__) do
    if server_alive?(server) do
      GenServer.call(server, :status).onnx_ready
    else
      false
    end
  catch
    :exit, _ -> false
  end

  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    if server_alive?(server) do
      GenServer.call(server, :status)
    else
      %{onnx_ready: false, rust_ready: false, zero_python: true, source: :heuristic}
    end
  catch
    :exit, _ -> %{onnx_ready: false, rust_ready: false, zero_python: true, source: :heuristic}
  end

  defp server_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp server_alive?(name), do: Process.whereis(name) != nil

  @doc "Deterministic bilingual EN/ES fallback when the ONNX model is not installed."
  @spec heuristic_match(String.t(), :say | :react) :: map()
  def heuristic_match(text, kind \\ :say) when is_binary(text) do
    lower = String.downcase(text)

    move =
      cond do
        Regex.match?(~r/\b(wow|amazing|awesome|cool|brilliant|genial|increíble|asombroso|guau|fantástico)\b/u, lower) ->
          "amazed1"

        Regex.match?(~r/\b(haha|hehe|funny|joke|lol|jaja|gracioso|chiste|divertido)\b/u, lower) ->
          "laughing1"

        Regex.match?(~r/\b(thank|gracias|love|encanta|alegra|happy|feliz|bravo|bien)\b/u, lower) ->
          "cheerful1"

        Regex.match?(~r/\b(why|how|what|wonder|curious|por qué|cómo|qué|curiosidad|experimento|mira)\b|\?/u, lower) ->
          if kind == :react, do: "curious1", else: "thoughtful2"

        Regex.match?(~r/\b(sorry|sad|upset|triste|perdón|oh no|dear|problem|ayuda)\b/u, lower) ->
          "calming1"

        true ->
          if kind == :say, do: "understanding2", else: nil
      end

    %{
      move: move,
      confidence: if(move, do: 0.65, else: 0.0),
      source: :heuristic,
      latency_ms: 0.1
    }
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    enable_onnx = Keyword.get(opts, :enable_onnx, Application.get_env(:oira, :gesture_onnx_enabled, true))
    python_bin = Keyword.get(opts, :python_bin, detect_python_bin())
    script_path = Keyword.get(opts, :script_path, default_script_path())

    state = %__MODULE__{
      python_bin: python_bin,
      script_path: script_path,
      level: Keyword.get(opts, :level, "when_sure")
    }

    if enable_onnx do
      {:ok, state, {:continue, :boot_onnx}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:boot_onnx, state) do
    # 1. Prefer zero-Python native Rust ONNX NIF on BEAM DirtyCpu schedulers!
    case safe_rust_init() do
      {:ok, info} ->
        Logger.info(
          "[GesturePolicy] Native Rust ONNX loaded (ZERO Python!) in #{info.load_ms}ms " <>
            "(say=#{info.say_labels}, react=#{info.react_labels})"
        )

        {:noreply,
         %{
           state
           | rust_ready: true,
             onnx_ready: true,
             say_labels: info.say_labels,
             react_labels: info.react_labels
         }}

      {:error, rust_reason} ->
        allow_python = System.get_env("OIRA_GESTURE_ALLOW_PYTHON_FALLBACK") in ["true", "1"]

        if allow_python and is_binary(state.python_bin) and File.exists?(state.script_path) do
          Logger.info("[GesturePolicy] Rust ONNX unavailable (#{rust_reason}); trying optional Python port fallback")

          port =
            Port.open({:spawn_executable, state.python_bin}, [
              :binary,
              :exit_status,
              {:line, 65_536},
              args: ["-u", state.script_path]
            ])

          {:noreply, %{state | port: port}}
        else
          Logger.info("[GesturePolicy] Rust ONNX unavailable (#{rust_reason}); using pure-Elixir bilingual heuristic (0 Python)")
          {:noreply, state}
        end
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    source =
      cond do
        state.rust_ready -> :rust_onnx
        state.onnx_ready -> :onnx
        true -> :heuristic
      end

    {:reply,
     %{
       onnx_ready: state.onnx_ready,
       rust_ready: state.rust_ready,
       zero_python: state.port == nil,
       source: source,
       say_labels: state.say_labels,
       react_labels: state.react_labels,
       level: state.level
     }, state}
  end

  def handle_call({:predict, text, kind, level}, _from, %{rust_ready: true} = state) do
    effective_level = level || state.level

    case GestureNif.predict(text, kind, effective_level) do
      {:ok, res} ->
        {res, next_idx} = maybe_apply_calm_fallback(res, kind, effective_level, state.calm_idx)
        {:reply, {:ok, res}, %{state | calm_idx: next_idx}}

      {:error, reason} ->
        Logger.warning("[GesturePolicy] Rust ONNX predict error: #{inspect(reason)}")
        {:reply, {:ok, heuristic_match(text, kind)}, state}
    end
  end

  def handle_call({:predict, text, kind, level}, from, %{onnx_ready: true, port: port} = state)
      when is_port(port) do
    id = state.next_id

    payload =
      Jason.encode!(%{
        "id" => id,
        "kind" => Atom.to_string(kind),
        "text" => text,
        "level" => level || state.level
      }) <> "\n"

    Port.command(port, payload)
    {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, {from, text, kind})}}
  end

  def handle_call({:predict, text, kind, level}, _from, state) do
    res = heuristic_match(text, kind)

    {res, next_idx} =
      if is_nil(res.move) and kind == :say and level == "every_sentence" do
        calm = Enum.at(@calm_moves, rem(state.calm_idx, length(@calm_moves)))
        {%{res | move: calm, confidence: 0.5}, state.calm_idx + 1}
      else
        {res, state.calm_idx}
      end

    {:reply, {:ok, res}, %{state | calm_idx: next_idx}}
  end

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    full_line = state.line_buf <> line
    state = %{state | line_buf: ""}

    case Jason.decode(full_line) do
      {:ok, %{"ready" => true} = info} ->
        Logger.info(
          "[GesturePolicy] HuggingFaceM4/reachy-gestures ONNX loaded in #{info["load_ms"]}ms " <>
            "(say=#{info["say_labels"]}, react=#{info["react_labels"]})"
        )

        {:noreply, %{state | onnx_ready: true}}

      {:ok, %{"ready" => false, "error" => err}} ->
        Logger.info("[GesturePolicy] ONNX model not cached locally (#{err}); using bilingual heuristic fallback")
        {:noreply, %{state | onnx_ready: false, port: nil}}

      {:ok, %{"id" => id} = res} when is_integer(id) ->
        case Map.pop(state.pending, id) do
          {{from, _text, kind}, rest} ->
            {move, next_idx} =
              case res["move"] do
                m when is_binary(m) and m != "" ->
                  {m, state.calm_idx}

                _ when kind == :say and state.level == "every_sentence" ->
                  {Enum.at(@calm_moves, rem(state.calm_idx, length(@calm_moves))), state.calm_idx + 1}

                _ ->
                  {nil, state.calm_idx}
              end

            reply = %{
              move: move,
              confidence: res["confidence"] || 0.0,
              none_prob: res["none_prob"] || 0.0,
              latency_ms: res["latency_ms"] || 0.0,
              source: :onnx
            }

            GenServer.reply(from, {:ok, reply})
            {:noreply, %{state | pending: rest, calm_idx: next_idx}}

          {nil, _} ->
            {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | line_buf: state.line_buf <> chunk}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.debug("[GesturePolicy] ONNX port exited (#{code}); fallback active")

    Enum.each(state.pending, fn {_id, {from, text, kind}} ->
      GenServer.reply(from, {:ok, heuristic_match(text, kind)})
    end)

    {:noreply, %{state | port: nil, onnx_ready: false, pending: %{}}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp safe_rust_init do
    GestureNif.auto_init()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    _, reason -> {:error, inspect(reason)}
  end

  defp maybe_apply_calm_fallback(res, kind, level, calm_idx) do
    if is_nil(res.move) and kind == :say and level == "every_sentence" do
      calm = Enum.at(@calm_moves, rem(calm_idx, length(@calm_moves)))
      {%{res | move: calm, confidence: max(res.confidence, 0.5)}, calm_idx + 1}
    else
      {res, calm_idx}
    end
  end

  defp detect_python_bin do
    candidates = [
      System.get_env("OIRA_GESTURE_PYTHON"),
      "/venvs/apps_venv/bin/python",
      "/venvs/mini_daemon/bin/python",
      System.find_executable("python3")
    ]

    Enum.find(candidates, fn p -> is_binary(p) and File.exists?(p) end)
  end

  defp default_script_path do
    Application.app_dir(:oira, "priv/python/organs/gesture_policy_port.py")
  rescue
    _ -> Path.expand("priv/python/organs/gesture_policy_port.py")
  end
end
