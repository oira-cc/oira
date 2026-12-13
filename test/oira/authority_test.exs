defmodule Oira.AuthorityTest do
  use ExUnit.Case, async: true

  alias Oira.Access.Grant
  alias Oira.Authority

  describe "check/2 safety invariants" do
    test "every known actor can invoke :emergency_stop" do
      for actor <- Authority.actors() do
        assert Authority.check(actor, :emergency_stop) == :allow
        assert Authority.allows?(actor, :emergency_stop)
      end
    end

    test "autonomous actors and :kid can never invoke privileged capabilities" do
      for actor <- [:kid | Authority.autonomous_actors()],
          cap <- Authority.privileged_capabilities() do
        assert Authority.check(actor, cap) == {:deny, :not_permitted}
        refute Authority.allows?(actor, cap)
      end
    end

    test "default-deny rejects unknown actors and unknown capabilities" do
      assert Authority.check(:intruder, :speak) == {:deny, :unknown_actor}
      assert Authority.check(:intruder, :emergency_stop) == {:deny, :unknown_actor}

      for actor <- Authority.actors() do
        assert Authority.check(actor, :reboot_pi) == {:deny, :unknown_capability}
        refute Authority.allows?(actor, :reboot_pi)
      end
    end

    test ":human is allowed all known capabilities" do
      for cap <- Authority.capabilities() do
        assert Authority.check(:human, cap) == :allow
      end
    end

    test ":teacher_ai can speak, express, snapshot on demand, and emergency stop only" do
      assert Authority.allows?(:teacher_ai, :speak)
      assert Authority.allows?(:teacher_ai, :express)
      assert Authority.allows?(:teacher_ai, :snapshot_on_demand)
      assert Authority.allows?(:teacher_ai, :emergency_stop)
      refute Authority.allows?(:teacher_ai, :move_head)
      refute Authority.allows?(:teacher_ai, :arm)
    end
  end

  describe "authorize/3 telemetry" do
    setup do
      {:ok, _} = Application.ensure_all_started(:telemetry)
      :ok
    end

    test "emits [:oira, :authority, :denied] telemetry on denial" do
      handler_id = "authority-test-#{System.unique_integer([:positive])}"
      parent = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:oira, :authority, :denied],
          &__MODULE__.forward_telemetry/4,
          parent
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Authority.authorize(:teacher_ai, :speak)
      assert {:error, {:denied, :not_permitted}} =
               Authority.authorize(:teacher_ai, :arm, %{source: :test})

      assert_receive {:telemetry, [:oira, :authority, :denied], %{count: 1},
                      %{actor: :teacher_ai, capability: :arm, reason: :not_permitted, source: :test}}
    end
  end

  def forward_telemetry(event, measurements, metadata, parent) do
    send(parent, {:telemetry, event, measurements, metadata})
  end

  describe "actor_for_grant/1" do
    test "maps Access.Grant roles conservatively" do
      assert Authority.actor_for_grant(%Grant{role: :admin}) == :human
      assert Authority.actor_for_grant(%Grant{role: :controller}) == :mcp_agent
      assert Authority.actor_for_grant(%Grant{role: :viewer}) == :viewer
    end
  end
end
