defmodule Oira.Tools.BeamIntrospectTest do
  use ExUnit.Case, async: true

  alias Oira.Tools.BeamIntrospect
  alias Oira.Voice.RealtimeProtocol

  describe "read-only BEAM/OTP introspection" do
    test "returns live VM overview, supervision tree, top processes, body, and distributed views" do
      assert {:ok, ov} = BeamIntrospect.execute(%{"scope" => "overview"})
      assert ov.scope == "overview"
      assert is_integer(ov.actor_processes) and ov.actor_processes > 10
      assert is_integer(ov.schedulers_online) and ov.schedulers_online >= 1
      assert is_float(ov.memory_mb.total) and ov.memory_mb.total > 0

      assert {:ok, tree} = BeamIntrospect.execute(%{"scope" => "supervision_tree"})
      assert tree.root_supervisor == "Oira.Supervisor"
      assert is_list(tree.children)

      assert {:ok, top} = BeamIntrospect.execute(%{"scope" => "top_processes"})
      assert is_list(top.processes)

      assert {:ok, body} = BeamIntrospect.execute(%{"scope" => "body"})
      assert body.motor_count == 9
      assert body.motion_hz_target == 50

      assert {:ok, dist} = BeamIntrospect.execute(%{"scope" => "distributed"})
      assert is_boolean(dist.distributed_erlang_alive)
      assert is_integer(dist.connected_peer_nodes)
    end

    test "security: blocks arbitrary process names, never creates dynamic atoms, and never leaks secrets" do
      evil_name = "NonExistentEvilModule_#{System.unique_integer([:positive])}"

      assert {:ok, res} = BeamIntrospect.execute(%{"scope" => "process", "process_name" => evil_name})
      assert res.found == false
      assert is_list(res.allowed_processes)
      assert "Oira.Motion.Manager" in res.allowed_processes

      # Zero dynamic atoms created from untrusted LLM/user input (deterministic even under async: true)
      assert_raise ArgumentError, fn -> String.to_existing_atom(evil_name) end
      assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> evil_name) end

      # Live voice context stays compact and leak-free
      ctx = BeamIntrospect.live_voice_context()
      assert ctx =~ "LIVE INTERNAL SELF-INTROSPECTION"
      refute ctx =~ "SECRET_KEY_BASE"
      refute ctx =~ "cookie"
    end

    test "returns live emotions & active models introspection views" do
      assert {:ok, em} = BeamIntrospect.execute(%{"scope" => "emotions"})
      assert em.scope == "emotions"
      assert is_list(em.onnx_say_emotions) and length(em.onnx_say_emotions) >= 15
      assert is_list(em.onnx_react_emotions) and length(em.onnx_react_emotions) >= 10
      assert "amazed1" in em.onnx_say_emotions
      assert is_integer(em.catalog_total)

      assert {:ok, filtered} = BeamIntrospect.execute(%{"scope" => "emotions", "query" => "dance"})
      assert Enum.all?(filtered.matching_moves, &String.contains?(String.downcase(&1), "dance"))

      assert {:ok, md} = BeamIntrospect.execute(%{"scope" => "models"})
      assert md.scope == "models"
      assert is_binary(md.stt_model) and md.stt_model != ""
      assert is_binary(md.brain_model) and md.brain_model != ""
      assert is_binary(md.tts_model) and md.tts_model != ""
      assert md.gesture_model == "HuggingFaceM4/reachy-gestures"
      assert is_map(md.recent_p50_ms)
    end

    test "play_emotions enforces strict catalog allowlist, max-5 cap, and armed+awake safety guard" do
      catalog = ~w(amazed1 cheerful1 curious1 laughing2 thoughtful2 dance1 welcoming2)
      parent = self()

      opts = [
        catalog: catalog,
        armed?: true,
        awake?: true,
        load_fn: fn name -> {:ok, {:mock_move, name}} end,
        play_fn: fn move -> send(parent, {:played, move}) end,
        queue_fn: fn move -> send(parent, {:queued, move}) end
      ]

      # Unknown/injection entries are dropped, aliases resolve safely, and max 5 moves play
      assert {:ok, res} =
               BeamIntrospect.play_emotions(
                 %{
                   "moves" => [
                     "rm -rf /",
                     "happy",
                     "amazed1",
                     "curious",
                     "laughing2",
                     "thoughtful2",
                     "dance1",
                     "welcoming2"
                   ]
                 },
                 opts
               )

      assert res.ok == true
      assert res.count == 5
      assert res.queued_moves == ["cheerful1", "amazed1", "curious1", "laughing2", "thoughtful2"]

      assert_received {:played, {:mock_move, "cheerful1"}}
      assert_received {:queued, {:mock_move, "amazed1"}}
      assert_received {:queued, {:mock_move, "curious1"}}
      assert_received {:queued, {:mock_move, "laughing2"}}
      assert_received {:queued, {:mock_move, "thoughtful2"}}
      refute_received {:queued, {:mock_move, "dance1"}}

      # Refuses when resting/disarmed
      assert {:ok, rest_res} =
               BeamIntrospect.play_emotions(
                 %{"moves" => ["amazed1"]},
                 Keyword.put(opts, :awake?, false)
               )

      assert rest_res.ok == false
      assert rest_res.reason == "robot_is_resting_wake_first"

      # Refuses when no requested move exists in catalog
      assert {:ok, bad_res} =
               BeamIntrospect.play_emotions(%{"moves" => ["arbitrary_shell_cmd"]}, opts)

      assert bad_res.ok == false
      assert bad_res.reason == "no_matching_catalog_emotion"

      # If first move fails to load, the first successfully loaded move uses play_fn (interrupting breathing)
      assert {:ok, partial_res} =
               BeamIntrospect.play_emotions(
                 %{"moves" => ["amazed1", "dance1"]},
                 Keyword.put(opts, :load_fn, fn
                   "amazed1" -> {:error, :missing}
                   name -> {:ok, {:mock_move, name}}
                 end)
               )

      assert partial_res.ok == true
      assert partial_res.queued_moves == ["dance1"]
      assert_received {:played, {:mock_move, "dance1"}}
    end

    test "detects EN & ES introspection + emotion demo requests and registers tools in RealtimeProtocol" do
      assert BeamIntrospect.introspection_requested?("Can you explore your own supervision tree?")
      assert BeamIntrospect.introspection_requested?("How many Elixir processes are running right now?")
      assert BeamIntrospect.introspection_requested?("What emotions can your ONNX model run?")
      assert BeamIntrospect.introspection_requested?("¿Cómo funciona tu árbol de supervisión en OTP?")
      refute BeamIntrospect.introspection_requested?("What is the weather in Madrid?")

      catalog = ~w(amazed1 cheerful1 curious1 laughing2 thoughtful2 dance1)
      assert ["amazed1", "dance1"] == BeamIntrospect.extract_demo_emotions("Show me amazed1 and dance1!", catalog)
      assert ["amazed1", "laughing2", "thoughtful2"] == BeamIntrospect.extract_demo_emotions("Muéstrame tus emociones", catalog)
      assert [] == BeamIntrospect.extract_demo_emotions("What is the weather in Madrid?", catalog)

      ctx = BeamIntrospect.live_voice_context("What emotions can your ONNX model run?")
      assert ctx =~ "ACTIVE MODELS:"
      assert ctx =~ "TRAINED ONNX EMOTIONS:"

      session_update = RealtimeProtocol.encode_session_update(language: "en") |> Jason.decode!()
      tool_names = Enum.map(session_update["session"]["tools"], & &1["name"])
      assert "inspect_beam_runtime" in tool_names
      assert "play_emotion" in tool_names
      assert "look_at_camera" in tool_names
    end
  end
end
