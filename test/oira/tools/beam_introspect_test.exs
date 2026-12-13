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
      assert ctx =~ "LIVE BEAM VM SNAPSHOT"
      refute ctx =~ "SECRET_KEY_BASE"
      refute ctx =~ "cookie"
    end

    test "detects EN & ES introspection questions and is registered in RealtimeProtocol tools" do
      assert BeamIntrospect.introspection_requested?("Can you explore your own supervision tree?")
      assert BeamIntrospect.introspection_requested?("How many Elixir processes are running right now?")
      assert BeamIntrospect.introspection_requested?("¿Cómo funciona tu árbol de supervisión en OTP?")
      refute BeamIntrospect.introspection_requested?("What is the weather in Madrid?")

      session_update = RealtimeProtocol.encode_session_update(language: "en") |> Jason.decode!()
      tool_names = Enum.map(session_update["session"]["tools"], & &1["name"])
      assert "inspect_beam_runtime" in tool_names
      assert "look_at_camera" in tool_names
    end
  end
end
