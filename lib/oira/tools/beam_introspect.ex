defmodule Oira.Tools.BeamIntrospect do
  @moduledoc """
  Safe, strictly **read-only** live BEAM / OTP introspection tool **and**
  allowlisted Pollen ONNX emotion demonstrator for Oira.

  Lets a human learner talk directly to Reachy Mini to explore Elixir, OTP
  supervision trees, the Actor Model, schedulers, mailboxes, reductions,
  distributed Erlang, active AI models, and its trained Rust ONNX emotion
  catalog in real time — **without ever exposing secrets, state, environment
  variables, raw PIDs, cookies, or arbitrary write/kill capabilities**.

  ## Security Invariants (Defense in Depth)
  1. **Zero dynamic atom creation**: process lookups match a strict compile-time
     allowlist of Oira OTP module names (never `String.to_atom/1`).
  2. **Zero state or secret inspection**: never calls `:sys.get_state/1`,
     `Process.info(pid, :dictionary)`, `System.get_env/0`, `Application.get_all_env/1`,
     or `:ets.tab2list/1`.
  3. **Strict allowlist for emotion playback**: `play_emotion` ONLY plays names
     present in `Oira.Motion.EmotionCatalog.list_moves()`, capped at 5 moves per
     request, only when the body is armed and awake, strictly through the 50 Hz
     `Oira.Motion.Manager` safety-slew queue.
  """

  alias Oira.Body
  alias Oira.Companion.HFStack
  alias Oira.Motion.{EmotionCatalog, Manager}
  alias Oira.Sleep
  alias Oira.Telemetry.ConcurrencyProbe
  alias Oira.Voice.{GestureDirector, GestureNif, GesturePolicy, RealtimeConfig, RealtimeSession, TurnTelemetry}

  @tool_name "inspect_beam_runtime"
  @play_tool_name "play_emotion"
  @max_demo_moves 5

  # Strict compile-time allowlist of inspectable OTP processes (zero dynamic atoms!)
  @allowed_processes %{
    "Oira.Supervisor" => Oira.Supervisor,
    "Oira.Motion.Manager" => Oira.Motion.Manager,
    "Oira.Runtime" => Oira.Runtime,
    "Oira.Motor.Controller" => Oira.Motor.Controller,
    "Oira.Motor.Supervisor" => Oira.Motor.Supervisor,
    "Oira.Voice.RobotConversationLoop" => Oira.Voice.RobotConversationLoop,
    "Oira.Voice.RealtimeSession" => Oira.Voice.RealtimeSession,
    "Oira.Voice.TurnTelemetry" => Oira.Voice.TurnTelemetry,
    "Oira.Telemetry.ConcurrencyProbe" => Oira.Telemetry.ConcurrencyProbe,
    "Oira.Access" => Oira.Access,
    "Oira.Companion.HFAuth" => Oira.Companion.HFAuth,
    "Oira.MCP.ToolSpaces" => Oira.MCP.ToolSpaces,
    "Oira.PubSub" => Oira.PubSub,
    "Oira.Bridge.Endpoint" => Oira.Bridge.Endpoint,
    "Oira.IOTasks" => Oira.IOTasks
  }

  @introspect_intent_regex ~r/\b(supervis\w*|process(?:es|ors?|os)?|beam|otp|erlang|elixir|actor\s*model|mailbox|buz[oó]n|scheduler|planificador|reductions?|genserver|under\s+the\s+hood|por\s+dentro|how\s+many\s+processes|cu[aá]ntos\s+procesos|distributed|distribuido|vm|memory|memoria|onnx|emotions?|emociones?|gestures?|gestos?|dances?|bailes?|models?|modelos?|stt|tts|latency|latencia|internal\w*|intern[oa]s?)\b/iu

  @demo_intent_regex ~r/\b(show\s+me|demonstrate|demo|perform|run|play|act|do\s+(?:a|an|the|some)|go\s+through|cycle|try|mu[eé]strame|ense[nñ]ame|haz(?:me)?|demuestra|pon(?:me)?|reproduce)\b/iu

  @emotion_word_aliases %{
    "happy" => "cheerful1",
    "feliz" => "cheerful1",
    "alegre" => "cheerful1",
    "cheerful" => "cheerful1",
    "curious" => "curious1",
    "curioso" => "curious1",
    "amazed" => "amazed1",
    "asombrado" => "amazed1",
    "surprised" => "surprised1",
    "sorprendido" => "surprised1",
    "laugh" => "laughing2",
    "laughing" => "laughing2",
    "risa" => "laughing2",
    "grateful" => "grateful1",
    "agradecido" => "grateful1",
    "loving" => "loving1",
    "warm" => "loving1",
    "cariñoso" => "loving1",
    "thoughtful" => "thoughtful2",
    "pensativo" => "thoughtful2",
    "sad" => "downcast1",
    "triste" => "downcast1",
    "fear" => "fear1",
    "miedo" => "fear1",
    "angry" => "irritated1",
    "enfadado" => "irritated1",
    "confused" => "confused1",
    "confundido" => "confused1",
    "proud" => "proud1",
    "orgulloso" => "proud1",
    "dance" => "dance1",
    "baila" => "dance1",
    "baile" => "dance1",
    "nod" => "yes1",
    "welcoming" => "welcoming2",
    "calming" => "calming1",
    "relief" => "relief1",
    "success" => "success1"
  }

  @doc "Canonical introspection function-calling tool name."
  @spec tool_name() :: String.t()
  def tool_name, do: @tool_name

  @doc "Canonical safe emotion demonstration tool name."
  @spec play_tool_name() :: String.t()
  def play_tool_name, do: @play_tool_name

  @doc "True when a spoken utterance asks about Oira's live BEAM/OTP internals, models, or ONNX emotions."
  @spec introspection_requested?(String.t()) :: boolean()
  def introspection_requested?(text) when is_binary(text) do
    Regex.match?(@introspect_intent_regex, text)
  end

  def introspection_requested?(_), do: false

  @doc "OpenAI Realtime API tool schema for `inspect_beam_runtime`."
  @spec realtime_tool_spec() :: map()
  def realtime_tool_spec do
    %{
      "type" => "function",
      "name" => @tool_name,
      "description" =>
        "Safely introspect Oira's own live Elixir/OTP BEAM VM, active AI models, and Rust ONNX emotion catalog in real time (read-only). Use when the user asks about Oira's supervision tree, processes, actor model, schedulers, mailboxes, memory, models, latencies, or what emotions/gestures Oira can run.",
      "parameters" => parameters_schema()
    }
  end

  @doc "OpenAI Chat Completions tool schema for `inspect_beam_runtime`."
  @spec chat_tool_spec() :: map()
  def chat_tool_spec do
    %{
      "type" => "function",
      "function" => %{
        "name" => @tool_name,
        "description" =>
          "Safely introspect Oira's own live Elixir/OTP BEAM VM, active AI models, and Rust ONNX emotion catalog in real time (read-only). Use when the user asks about Oira's supervision tree, processes, actor model, schedulers, mailboxes, memory, models, latencies, or what emotions/gestures Oira can run.",
        "parameters" => parameters_schema()
      }
    }
  end

  @doc "OpenAI Realtime API tool schema for `play_emotion`."
  @spec play_emotion_realtime_tool_spec() :: map()
  def play_emotion_realtime_tool_spec do
    %{
      "type" => "function",
      "name" => @play_tool_name,
      "description" =>
        "Physically perform 1 to 5 allowlisted Pollen recorded emotions or dances in smooth sequence on Reachy Mini's 50 Hz Motion.Manager (e.g. amazed1, laughing2, curious1, thoughtful2, dance1). Always check available names with inspect_beam_runtime(scope: 'emotions') if unsure.",
      "parameters" => play_parameters_schema()
    }
  end

  @doc "OpenAI Chat Completions tool schema for `play_emotion`."
  @spec play_emotion_chat_tool_spec() :: map()
  def play_emotion_chat_tool_spec do
    %{
      "type" => "function",
      "function" => %{
        "name" => @play_tool_name,
        "description" =>
          "Physically perform 1 to 5 allowlisted Pollen recorded emotions or dances in smooth sequence on Reachy Mini's 50 Hz Motion.Manager (e.g. amazed1, laughing2, curious1, thoughtful2, dance1). Always check available names with inspect_beam_runtime(scope: 'emotions') if unsure.",
        "parameters" => play_parameters_schema()
      }
    }
  end

  @doc """
  Execute a safe read-only introspection query from JSON args or a map.

  Supported scopes:
  - `"overview"` (default)
  - `"supervision_tree"`
  - `"process"` (requires allowlisted `"process_name"`)
  - `"top_processes"`
  - `"body"`
  - `"distributed"`
  - `"emotions"` (optional `"query"` filter — live Rust ONNX say/react labels + 128 Pollen catalog moves)
  - `"models"` (active AI stack, zero-Python hardware engines, and recent measured latencies)
  """
  @spec execute(String.t() | map()) :: {:ok, map()}
  def execute(args_json) when is_binary(args_json) do
    case Jason.decode(args_json) do
      {:ok, map} when is_map(map) -> execute(map)
      _ -> execute(%{})
    end
  end

  def execute(args) when is_map(args) do
    scope = Map.get(args, "scope") || Map.get(args, :scope) || "overview"
    proc_name = Map.get(args, "process_name") || Map.get(args, :process_name)
    query = Map.get(args, "query") || Map.get(args, :query)

    result =
      case to_string(scope) do
        "supervision_tree" -> supervision_tree()
        "process" -> inspect_process(proc_name)
        "top_processes" -> top_processes()
        "body" -> body_summary()
        "distributed" -> distributed_summary()
        "emotions" -> emotions_summary(query)
        "models" -> models_summary()
        _ -> overview()
      end

    {:ok, result}
  end

  def execute(_), do: {:ok, overview()}

  @doc """
  Safely queue 1..5 allowlisted Pollen emotions/dances through `Oira.Motion.Manager`.
  Never accesses raw motors, never overrides sleep/disarm safety.
  """
  @spec play_emotions(String.t() | map(), keyword()) :: {:ok, map()}
  def play_emotions(args_json, opts \\ [])

  def play_emotions(args_json, opts) when is_binary(args_json) do
    case Jason.decode(args_json) do
      {:ok, map} when is_map(map) -> play_emotions(map, opts)
      _ -> {:ok, %{ok: false, reason: "invalid_arguments"}}
    end
  end

  def play_emotions(args, opts) when is_map(args) do
    raw_moves =
      cond do
        is_list(args["moves"] || args[:moves]) -> args["moves"] || args[:moves]
        is_binary(args["move"] || args[:move]) -> [args["move"] || args[:move]]
        true -> []
      end

    catalog = Keyword.get(opts, :catalog, EmotionCatalog.list_moves())
    catalog_set = MapSet.new(catalog)

    requested =
      raw_moves
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&normalize_emotion_request(&1, catalog_set))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.take(@max_demo_moves)

    armed? = Keyword.get(opts, :armed?, safe_call(fn -> Body.armed_ready?() end, false))
    awake? = Keyword.get(opts, :awake?, safe_call(fn -> Sleep.phase() == :awake end, false))

    cond do
      requested == [] ->
        {:ok,
         %{
           ok: false,
           reason: "no_matching_catalog_emotion",
           sample_available: Enum.take(catalog, 20)
         }}

      not (armed? and awake?) ->
        {:ok,
         %{
           ok: false,
           reason: "robot_is_resting_wake_first",
           requested: requested
         }}

      true ->
        played = queue_catalog_moves(requested, opts)

        if played != [] and not Keyword.has_key?(opts, :play_fn) do
          GestureDirector.broadcast_live_gesture(List.first(played), :demo, %{source: :demo, latency_ms: 0})
        end

        {:ok,
         %{
           ok: played != [],
           queued_moves: played,
           count: length(played),
           note: "Playing smoothly in sequence at 50 Hz; continuous breathing resumes automatically afterward."
         }}
    end
  end

  def play_emotions(_, _opts), do: {:ok, %{ok: false, reason: "invalid_arguments"}}

  @doc """
  Detect when a human explicitly asks Oira over streaming voice to demonstrate
  one or more emotions/dances, returning up to 3 allowlisted catalog move names.
  """
  @spec extract_demo_emotions(String.t(), [String.t()]) :: [String.t()]
  def extract_demo_emotions(text, catalog \\ EmotionCatalog.list_moves())

  def extract_demo_emotions(text, catalog) when is_binary(text) and is_list(catalog) do
    if Regex.match?(@demo_intent_regex, text) do
      down = String.downcase(text)
      catalog_set = MapSet.new(catalog)

      exact =
        catalog
        |> Enum.filter(fn name ->
          String.length(name) >= 4 and Regex.match?(~r/\b#{Regex.escape(String.downcase(name))}\b/u, down)
        end)

      aliased =
        @emotion_word_aliases
        |> Enum.flat_map(fn {word, move} ->
          if Regex.match?(~r/\b#{Regex.escape(word)}\b/u, down) and MapSet.member?(catalog_set, move) do
            [move]
          else
            []
          end
        end)

      found = (exact ++ aliased) |> Enum.uniq() |> Enum.take(3)

      cond do
        found != [] ->
          found

        Regex.match?(~r/\b(emotions?|emociones?|gestures?|gestos?|moves?|movimientos?)\b/iu, down) ->
          ["amazed1", "laughing2", "thoughtful2"]
          |> Enum.filter(&MapSet.member?(catalog_set, &1))

        true ->
          []
      end
    else
      []
    end
  end

  def extract_demo_emotions(_, _), do: []

  @doc """
  Build a compact (<1 ms) live BEAM, models, and ONNX emotion context string
  for streaming voice replies whenever the human asks about Oira's internals.
  """
  @spec live_voice_context(String.t()) :: String.t()
  def live_voice_context(user_text \\ "") do
    ov = overview()
    tree = supervision_tree()
    em = emotions_summary(nil)
    md = models_summary()
    children_names = tree.children |> Enum.map_join(", ", & &1.name)
    say_list = Enum.join(em.onnx_say_emotions, ", ")
    react_list = Enum.join(em.onnx_react_emotions, ", ")
    sample_catalog = em.catalog_sample |> Enum.take(14) |> Enum.join(", ")

    base =
      "LIVE INTERNAL SELF-INTROSPECTION (read-only, measured right now): " <>
        "Elixir #{ov.elixir_version} on Erlang/OTP #{ov.otp_release}, " <>
        "#{ov.actor_processes} live actor processes across #{ov.schedulers_online} CPU schedulers, " <>
        "run_queue=#{ov.scheduler_run_queue}, RAM=#{ov.memory_mb.total} MB " <>
        "(processes=#{ov.memory_mb.processes} MB, ets=#{ov.memory_mb.ets} MB), " <>
        "50 Hz Stewart IK p50=#{ov.motion_p50_ms} ms / p99=#{ov.motion_p99_ms} ms, " <>
        "zero_python=#{ov.zero_python_on_robot}. " <>
        "Oira.Supervisor guards #{tree.child_count} supervised children (#{children_names}). " <>
        "ACTIVE MODELS: mode=#{md.voice_mode}, stt=#{md.stt_model}, brain=#{md.brain_model}, " <>
        "tts=#{md.tts_model} (voice #{md.tts_voice}), gesture_onnx=#{md.gesture_model} (#{md.gesture_engine})."

    if Regex.match?(~r/\b(onnx|emotions?|emociones?|gestures?|gestos?|dances?|bailes?|feelings?|sentimientos?)\b/iu, user_text) do
      base <>
        " TRAINED ONNX EMOTIONS: say head (#{length(em.onnx_say_emotions)}): #{say_list}; " <>
        "react head (#{length(em.onnx_react_emotions)}): #{react_list}. " <>
        "POLLEN MOTION CATALOG: #{em.catalog_total} cached 50 Hz motions/dances (including #{sample_catalog})."
    else
      base
    end
  end

  @doc "Return the static list of allowlisted process names."
  @spec allowed_process_names() :: [String.t()]
  def allowed_process_names, do: @allowed_processes |> Map.keys() |> Enum.sort()

  # ===========================================================================
  # Strictly Read-Only Collectors (Zero Secrets, Zero Dynamic Atoms)
  # ===========================================================================

  defp overview do
    mem = :erlang.memory()
    probe = safe_probe()
    {wall_ms, _} = :erlang.statistics(:wall_clock)

    %{
      scope: "overview",
      elixir_version: System.version(),
      otp_release: to_string(:erlang.system_info(:otp_release)),
      schedulers_online: :erlang.system_info(:schedulers_online),
      actor_processes: :erlang.system_info(:process_count),
      process_limit: :erlang.system_info(:process_limit),
      scheduler_run_queue: :erlang.statistics(:total_run_queue_lengths),
      uptime_seconds: div(wall_ms, 1_000),
      memory_mb: %{
        total: bytes_to_mb(mem[:total]),
        processes: bytes_to_mb(mem[:processes]),
        ets: bytes_to_mb(mem[:ets]),
        binary: bytes_to_mb(mem[:binary])
      },
      motion_p50_ms: probe[:p50_tick_ms],
      motion_p99_ms: probe[:p99_tick_ms],
      motion_max_jitter_ms: probe[:max_jitter_ms],
      non_blocking_ok: probe[:non_blocking_ok],
      gesture_engine: to_string(probe[:gesture_engine] || "rust_onnx"),
      zero_python_on_robot: probe[:zero_python_on_robot] == true
    }
  end

  defp supervision_tree do
    top_children = list_supervisor_children(Oira.Supervisor)
    motor_children = list_supervisor_children(Oira.Motor.Supervisor)

    %{
      scope: "supervision_tree",
      root_supervisor: "Oira.Supervisor",
      strategy: "one_for_one (isolated crash recovery per subsystem)",
      child_count: length(top_children),
      children: top_children,
      motor_supervisor: %{
        name: "Oira.Motor.Supervisor",
        child_count: length(motor_children),
        alive_count: Enum.count(motor_children, & &1.alive)
      }
    }
  end

  defp inspect_process(name) when is_binary(name) do
    trimmed = String.trim(name)

    case Map.fetch(@allowed_processes, trimmed) do
      {:ok, mod} ->
        case Process.whereis(mod) do
          pid when is_pid(pid) ->
            Map.merge(%{scope: "process", name: trimmed, found: true}, safe_process_metrics(pid))

          nil ->
            %{scope: "process", name: trimmed, found: false, alive: false}
        end

      :error ->
        %{
          scope: "process",
          name: trimmed,
          found: false,
          reason: "Only allowlisted Oira OTP processes can be inspected.",
          allowed_processes: allowed_process_names()
        }
    end
  end

  defp inspect_process(_),
    do: %{scope: "process", found: false, allowed_processes: allowed_process_names()}

  defp top_processes do
    ranked =
      @allowed_processes
      |> Enum.flat_map(fn {name, mod} ->
        case Process.whereis(mod) do
          pid when is_pid(pid) ->
            metrics = safe_process_metrics(pid)
            [Map.put(metrics, :name, name)]

          nil ->
            []
        end
      end)
      |> Enum.sort_by(& &1.reductions, :desc)
      |> Enum.take(8)

    %{
      scope: "top_processes",
      sorted_by: "reductions (BEAM preemptive work units)",
      processes: ranked
    }
  end

  defp emotions_summary(query) do
    gp = safe_call(fn -> GesturePolicy.status() end, %{source: :heuristic, onnx_ready: false})
    {say_labels, react_labels} = load_onnx_gesture_labels()
    catalog = safe_call(fn -> EmotionCatalog.list_moves() end, [])

    filtered =
      if is_binary(query) and String.trim(query) != "" do
        q = String.downcase(String.trim(query))
        Enum.filter(catalog, &String.contains?(String.downcase(&1), q))
      else
        catalog
      end

    dances = Enum.filter(catalog, &String.contains?(&1, "dance"))

    %{
      scope: "emotions",
      onnx_model: "HuggingFaceM4/reachy-gestures (INT8 multilingual MiniLM in pure Rust NIF)",
      onnx_ready: gp[:onnx_ready] == true,
      gesture_engine: to_string(gp[:source] || "rust_onnx"),
      onnx_say_emotions: say_labels,
      onnx_react_emotions: react_labels,
      catalog_total: length(catalog),
      matching_moves: Enum.take(filtered, 36),
      catalog_sample: Enum.take(catalog, 24),
      dances: dances,
      tip: "Call play_emotion with 1 to 5 move names from onnx_say_emotions or matching_moves to physically demonstrate them."
    }
  end

  defp models_summary do
    hf = safe_call(fn -> HFStack.status() end, %{})
    rt_cfg = safe_call(fn -> RealtimeConfig.public_status() end, %{mode: :hf_router})
    rt_st = safe_call(fn -> RealtimeSession.status() end, %{connected?: false})
    gp = safe_call(fn -> GesturePolicy.status() end, %{source: :rust_onnx, onnx_ready: false})
    tel = safe_call(fn -> TurnTelemetry.summary() end, %{})

    %{
      scope: "models",
      voice_mode: to_string(rt_cfg[:mode] || :hf_router),
      realtime_ws_connected: rt_st[:connected?] == true,
      realtime_model: rt_st[:model_label] || rt_cfg[:active_model_label],
      realtime_voice: rt_st[:voice] || rt_cfg[:active_voice],
      stt_model: hf[:stt_model] || "Qwen/Qwen3-ASR-1.7B",
      brain_model: hf[:brain_model] || "google/gemma-4-26B-A4B-it",
      tts_model: hf[:tts_model] || "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice",
      tts_voice: hf[:tts_voice] || "Aiden",
      gesture_model: "HuggingFaceM4/reachy-gestures",
      gesture_engine: to_string(gp[:source] || "rust_onnx"),
      kinematics_engine: "Rust Stewart 6-DOF IK NIF (50 Hz)",
      audio_doa: "XMOS XVF3800 4-mic hardware DOA",
      camera_pipeline: "Membrane WebRTC 30 fps H.264",
      recent_p50_ms: %{
        stt: tel[:p50_stt_ms],
        ttft: tel[:p50_ttft_ms],
        ttfa: tel[:p50_ttfa_ms],
        tts: tel[:p50_tts_ms]
      }
    }
  end

  defp body_summary do
    rt_cfg = safe_call(fn -> RealtimeConfig.public_status() end, %{mode: :hf_router})
    rt_st = safe_call(fn -> RealtimeSession.status() end, %{connected?: false})
    probe = safe_probe()

    %{
      scope: "body",
      armed: safe_call(fn -> Body.armed?() end, false),
      sleep_phase: to_string(safe_call(fn -> Sleep.phase() end, :unknown)),
      motion_manager_active: safe_call(fn -> Manager.playing?() end, false),
      motor_count: 9,
      motion_hz_target: 50,
      motion_p50_ms: probe[:p50_tick_ms],
      motion_p99_ms: probe[:p99_tick_ms],
      gesture_engine: to_string(probe[:gesture_engine] || "rust_onnx"),
      voice_mode: to_string(rt_cfg[:mode] || :hf_router),
      realtime_ws_connected: rt_st[:connected?] == true
    }
  end

  defp distributed_summary do
    %{
      scope: "distributed",
      distributed_erlang_alive: Node.alive?(),
      connected_peer_nodes: length(Node.list()),
      schedulers_online: :erlang.system_info(:schedulers_online),
      actor_processes: :erlang.system_info(:process_count),
      note:
        "BEAM actors communicate solely by immutable message passing (no shared mutable memory), whether on one Pi CM4 or clustered across nodes."
    }
  end

  defp load_onnx_gesture_labels do
    with {:ok, %{labels_path: path}} <- safe_call(fn -> GestureNif.discover_assets() end, :error),
         {:ok, raw} <- File.read(path),
         {:ok, %{"say" => say, "react" => react}} when is_list(say) and is_list(react) <- Jason.decode(raw) do
      {Enum.reject(say, &(&1 == "none")), Enum.reject(react, &(&1 == "none"))}
    else
      _ ->
        {
          ~w(success1 laughing2 grateful1 loving1 surprised1 amazed1 downcast1 fear1 disgusted1 irritated1 rage1 no1 yes1 understanding2 thoughtful2 uncertain1 welcoming2 helpful1 relief1 calming1 resigned1 success2),
          ~w(success1 laughing2 grateful1 loving1 surprised1 amazed1 downcast1 fear1 disgusted1 irritated1 thoughtful2 welcoming2 helpful1 relief1 calming1)
        }
    end
  end

  defp normalize_emotion_request(raw, catalog_set) do
    trimmed = raw |> String.trim()
    down = String.downcase(trimmed)

    cond do
      MapSet.member?(catalog_set, trimmed) -> trimmed
      MapSet.member?(catalog_set, down) -> down
      Map.has_key?(@emotion_word_aliases, down) and MapSet.member?(catalog_set, @emotion_word_aliases[down]) ->
        @emotion_word_aliases[down]
      true -> nil
    end
  end

  defp queue_catalog_moves(names, opts) do
    play_fn = Keyword.get(opts, :play_fn)
    queue_fn = Keyword.get(opts, :queue_fn)
    load_fn = Keyword.get(opts, :load_fn, fn name -> EmotionCatalog.load_move(name, max_duration_s: 3.0) end)

    names
    |> Enum.reduce([], fn name, acc ->
      first? = acc == []

      case load_fn.(name) do
        {:ok, move} ->
          cond do
            is_function(play_fn, 1) and first? ->
              play_fn.(move)
              [name | acc]

            is_function(queue_fn, 1) ->
              queue_fn.(move)
              [name | acc]

            Process.whereis(Manager) != nil ->
              if first?, do: Manager.play_move(move), else: Manager.queue_move(move)
              [name | acc]

            true ->
              acc
          end

        _ ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  defp list_supervisor_children(sup_mod) do
    case Process.whereis(sup_mod) do
      pid when is_pid(pid) ->
        pid
        |> Supervisor.which_children()
        |> Enum.take(32)
        |> Enum.map(fn {id, child_pid, type, _mods} ->
          %{
            name: format_child_id(id),
            type: to_string(type),
            alive: is_pid(child_pid) and Process.alive?(child_pid)
          }
        end)

      nil ->
        []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # NEVER reads :dictionary, :backtrace, or GenServer state — strictly safe VM stats only
  defp safe_process_metrics(pid) do
    info =
      Process.info(pid, [
        :status,
        :message_queue_len,
        :memory,
        :reductions,
        :current_function,
        :links,
        :monitored_by
      ])

    case info do
      kw when is_list(kw) ->
        {m, f, a} = Keyword.get(kw, :current_function, {:unknown, :unknown, 0})

        %{
          alive: true,
          status: to_string(Keyword.get(kw, :status, :unknown)),
          mailbox_len: Keyword.get(kw, :message_queue_len, 0),
          memory_kb: Float.round(Keyword.get(kw, :memory, 0) / 1024.0, 1),
          reductions: Keyword.get(kw, :reductions, 0),
          links_count: length(Keyword.get(kw, :links, [])),
          monitored_by_count: length(Keyword.get(kw, :monitored_by, [])),
          current_function: "#{inspect(m)}.#{f}/#{a}"
        }

      _ ->
        %{alive: false}
    end
  end

  defp format_child_id(mod) when is_atom(mod) do
    mod |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
  end

  defp format_child_id({mod, detail}) when is_atom(mod) do
    "#{format_child_id(mod)}(#{inspect(detail)})"
  end

  defp format_child_id(other), do: inspect(other)

  defp bytes_to_mb(bytes) when is_integer(bytes), do: Float.round(bytes / 1_048_576.0, 1)
  defp bytes_to_mb(_), do: 0.0

  defp safe_probe do
    safe_call(fn -> ConcurrencyProbe.snapshot() end, %{})
  end

  defp safe_call(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  catch
    _, _ -> fallback
  end

  defp parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "scope" => %{
          "type" => "string",
          "enum" => ["overview", "supervision_tree", "process", "top_processes", "body", "distributed", "emotions", "models"],
          "description" => "Which read-only internal BEAM/OTP, AI model, or emotion catalog view to inspect."
        },
        "process_name" => %{
          "type" => "string",
          "description" =>
            "Optional allowlisted Oira process name when scope is 'process' (e.g. Oira.Motion.Manager, Oira.Runtime, Oira.Motor.Controller, Oira.Voice.RealtimeSession)."
        },
        "query" => %{
          "type" => "string",
          "description" => "Optional search keyword when scope is 'emotions' (e.g. 'dance', 'happy', 'curious', 'surprised')."
        }
      },
      "required" => ["scope"]
    }
  end

  defp play_parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "moves" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "minItems" => 1,
          "maxItems" => 5,
          "description" => "1 to 5 allowlisted Pollen emotion or dance names to perform smoothly in sequence (e.g. ['amazed1', 'laughing2', 'thoughtful2'])."
        }
      },
      "required" => ["moves"]
    }
  end
end
