defmodule Oira.SleepTest do
  use ExUnit.Case, async: false
  alias Oira.{AntennaTouchDetector, Runtime, Sleep}
  alias Oira.Motor.{Controller, StateTable}
  alias Oira.Voice.RobotConversationLoop

  test "bilingual requests are whole utterances" do
    for cmd <- [
          "Hoy now, please go to sleep.",
          "Hey Oira, could you please go to sleep now?",
          "Let’s go to sleep.",
          "Let's go to sleep.",
          "Moira, go to sleep!",
          "Oira, please go to sleep.",
          "goodnight",
          "Go to sleep please!"
        ] do
      assert RobotConversationLoop.sleep_intent(cmd) == "en"
    end

    for cmd <- [
          "Oye Oira, ¿te puedes ir a dormir ya?",
          "¡Vamos a dormir!",
          "¡Vete a dormir!",
          "Duérmete",
          "buenas noches, Oira",
          "Por favor, vete a dormir"
        ] do
      assert RobotConversationLoop.sleep_intent(cmd) == "es"
    end

    for cmd <- [
          "Oira, please don’t go to sleep",
          "say go to sleep",
          "Oira, let’s not go to sleep",
          "no vamos a dormir",
          "don't go to sleep",
          "how do owls go to sleep?",
          "no te duermas",
          ""
        ] do
      refute RobotConversationLoop.sleep_intent(cmd)
    end
  end

  test "drive preflight allows Reachy Mini Wireless 3.5V-7.8V rail and rejects real voltage or hardware faults" do
    # Normal Reachy Mini Wireless 7.4V-7.6V rail triggers XL330 hw_err bit 0 while shutdown=52 masks it
    assert :ok = Controller.drive_status(10, <<1, 0::40, 1>>, :enabled, 75)
    assert :ok = Controller.drive_status(10, <<0, 0::40, 1>>, :either, 78)
    assert :ok = Controller.drive_status(10, <<0, 0::40, 1>>, :either, 35)

    # Real out-of-range voltage (> 7.8V, < 3.5V, or unreadable voltage) is still blocked
    assert {:error, {:input_voltage, 10}} = Controller.drive_status(10, <<0, 0::40, 1>>, :either, 79)
    assert {:error, {:input_voltage, 10}} = Controller.drive_status(10, <<0, 0::40, 1>>, :either, 34)
    assert {:error, {:input_voltage, 10}} = Controller.drive_status(10, <<0, 0::40, 1>>, :either)

    # Other hardware faults (e.g. overheating bit 2) are ALWAYS rejected even when voltage is 7.5V
    assert {:error, {:motor_fault, 10, 4}} = Controller.drive_status(10, <<1, 0::40, 5>>, :enabled, 75)
    assert {:error, {:motor_fault, 10, 4}} = Controller.drive_status(10, <<1, 0::40, 4>>, :enabled)
    assert {:error, {:torque_off, 10}} = Controller.drive_status(10, <<0::56>>, :enabled)
    assert {:error, {:invalid_drive_status, 10}} = Controller.drive_status(10, <<>>, :enabled)
    assert :ok = Controller.drive_status(10, <<1, 0::48>>, :enabled)
  end

  test "either antenna triggers once and both must release" do
    {false, d} = AntennaTouchDetector.update(%AntennaTouchDetector{}, {0.0, 0.0})
    assert {false, d} == AntennaTouchDetector.update(d, nil)
    assert {false, d} == AntennaTouchDetector.update(d, {0.249, -0.249})
    {true, d} = AntennaTouchDetector.update(d, {-0.25, 0.0})
    {false, d} = AntennaTouchDetector.update(d, {0.0, 0.101})
    {false, d} = AntennaTouchDetector.update(d, {0.0, 0.30})
    {false, d} = AntennaTouchDetector.update(d, {0.1, -0.1})
    {true, _} = AntennaTouchDetector.update(d, {0.0, 0.25})
  end


  defmodule MisheardNameSTT do
    def transcribe(_, _),
      do:
        {:ok,
         %Oira.Voice.STT.Transcript{text: "Hoy now, please go to sleep.", provider: :fixture}}
  end

  describe "simulated controller" do
    setup do
      :ok = Oira.Kinematics.ReachyNif.init()
      start_supervised!({Oira.Motor.Supervisor, port: :simulation})
      start_supervised!(Runtime)
      Phoenix.PubSub.subscribe(Oira.PubSub, "body:state")
      on_exit(fn -> Sleep.remember_neutral(Oira.Config.HomePositions.all()) end)
      :ok = Runtime.arm()
      :ok
    end

    test "the very first FK read recovers the Cartesian sleep target from tick quantization" do
      {:ok, [{ticks, _}]} = Sleep.targets(:sleep)
      joints = Enum.map(11..16, &Oira.Motor.Math.ticks_to_radians(ticks[&1]))
      assert {:ok, measured} = Oira.Kinematics.ReachyNif.forward_kinematics(joints, 0.0)

      for {field, target} <- [x: -0.021, y: 0.001, z: -0.044, pitch: 0.425] do
        assert_in_delta measured[field], target, 0.001
      end
    end

    test "a natural transcribed command transitions from hands-free audio into sleep" do
      loop =
        start_supervised!(
          {RobotConversationLoop, name: nil, auto_start: false, stt_adapter: MisheardNameSTT}
        )

      RobotConversationLoop.feed_pcm(loop, :binary.copy(<<4000::little-signed-16>>, 9600))
      RobotConversationLoop.feed_pcm(loop, :binary.copy(<<0, 0>>, 16000))
      assert_receive {:sleep_phase, :falling_asleep, "en"}, 2000
      assert_receive {:sleep_phase, :sleeping, "en"}, 3200
      assert RobotConversationLoop.status(loop).phase == :sleeping
      :ok = Runtime.disarm()
    end

    test "settles, releases every motor, ignores speech, wakes on a real encoder delta" do
      :ok = Sleep.sleep("es")
      assert {:error, :sleep_in_progress} = Controller.write_positions(%{17 => 1300})
      assert_receive {:sleep_phase, :sleeping, "es"}, 3300
      refute Runtime.armed?()
      refute Enum.any?(10..18, &StateTable.enabled?/1)
      assert {:ok, %{17 => 60, 18 => 4036} = pose} = Sleep.present()
      assert {:ok, [{^pose, 1900}]} = Sleep.targets(:sleep)
      assert {:error, :sleep_in_progress} = Runtime.arm()
      loop = start_supervised!({RobotConversationLoop, name: nil, auto_start: false})
      RobotConversationLoop.feed_pcm(loop, :binary.copy(<<0, 120>>, 3000))
      refute RobotConversationLoop.active?(loop)
      stop_supervised!(RobotConversationLoop)
      Process.sleep(550)
      {:ok, bus} = Controller.get_bus()
      # Change the simulated encoder, never a serial port.
      :sys.replace_state(bus, fn state -> put_in(state.sim_positions[18], 3800) end)
      assert_receive {:sleep_phase, :waking, "es"}, 800
      assert_receive {:sleep_phase, :greeting, "es"}, 3300
      assert_receive {:sleep_phase, :awake, "es"}
      assert Enum.all?(10..18, &StateTable.enabled?/1)
      assert {:ok, %{17 => 2048, 18 => 2048} = neutral} = Sleep.present()
      assert Oira.Behaviors.ConversationProsody.pose_to_positions(%{}) == neutral
    end

    test "stop invalidates pending animation and cannot be undone by wake" do
      assert :ok = Sleep.sleep()
      assert :ok = Runtime.disarm()
      refute Runtime.armed?()
      assert {:error, :not_sleeping} = Sleep.wake()
      refute_receive {:sleep_phase, :waking, _}, 250
    end

    test "explicit wake_up smoothly lifts from cold-boot or disarmed slumped pose to awake neutral" do
      :ok = Runtime.disarm()
      refute Runtime.armed?()

      # Park simulated encoders at the slumped sleep pose (60-175 deg below neutral)
      {:ok, [{sleep_pose, _}]} = Sleep.targets(:sleep)
      {:ok, bus} = Controller.get_bus()
      :sys.replace_state(bus, fn state -> %{state | sim_positions: sleep_pose} end)

      assert :ok = Sleep.wake_up()
      assert_receive {:sleep_phase, :waking, _}, 500
      assert_receive {:sleep_phase, :greeting, _}, 3300
      assert_receive {:sleep_phase, :awake, _}, 500
      assert Runtime.armed?()
      assert Enum.all?(10..18, &StateTable.enabled?/1)
      assert {:ok, %{17 => 2048, 18 => 2048}} = Sleep.present()
    end

    test "Motion.Manager slew_limit_ticks prevents instant brownout step jumps" do
      target = %{11 => 2456, 12 => 1640, 17 => 2048}
      slumped = %{11 => 1812, 12 => 2601, 17 => 60}

      {step1, true} = Oira.Motion.Manager.slew_limit_ticks(target, slumped, 65)
      assert step1 == %{11 => 1877, 12 => 2536, 17 => 125}

      # Small normal breathing deltas pass through untouched without slewing
      near = %{11 => 2440, 12 => 1650, 17 => 2030}
      {step2, false} = Oira.Motion.Manager.slew_limit_ticks(target, near, 65)
      assert step2 == target
    end

    test "failed arming rolls back the motors already enabled" do
      :ok = Runtime.disarm()
      :ok = Oira.Motor.Supervisor.stop_actuator(14)
      assert {:error, {:motor, 14, _}} = Runtime.arm()
      refute Runtime.armed?()
      refute Enum.any?(10..18, &StateTable.enabled?/1)
    end
  end
end
