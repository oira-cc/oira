defmodule Oira.Motion.BreathingMoveTest do
  use ExUnit.Case, async: true

  alias Oira.Motion.{BreathingMove, FullBodyPose, Move}

  describe "new/1" do
    test "creates breathing move with defaults" do
      start = %FullBodyPose{head_pitch: 0.1}
      move = BreathingMove.new(start_pose: start)

      assert move.start_pose == start
      assert move.interpolation_duration == 1.0
      assert move.breathing_frequency == 0.1
    end

    test "allows custom parameters" do
      move = BreathingMove.new(
        start_pose: FullBodyPose.neutral(),
        breathing_z_amplitude: 0.01,
        breathing_frequency: 0.2
      )

      assert move.breathing_z_amplitude == 0.01
      assert move.breathing_frequency == 0.2
    end
  end

  describe "duration/1" do
    test "returns :infinity" do
      move = %BreathingMove{start_pose: FullBodyPose.neutral()}

      assert Move.duration(move) == :infinity
    end
  end

  describe "evaluate/2" do
    test "returns start_pose at t=0" do
      start = %FullBodyPose{head_pitch: 0.5}
      move = BreathingMove.new(start_pose: start)

      result = Move.evaluate(move, 0.0)

      # At t=0, should be at start_pose (beginning of interpolation)
      assert_in_delta result.head_pitch, 0.5, 0.001
    end

    test "reaches neutral after interpolation_duration" do
      start = %FullBodyPose{head_pitch: 0.5}
      move = BreathingMove.new(start_pose: start, interpolation_duration: 1.0)

      result = Move.evaluate(move, 1.0)

      # At t=1.0, should be at neutral (end of interpolation, before breathing)
      assert_in_delta result.head_pitch, 0.0, 0.001
    end

    test "oscillates z position during breathing phase" do
      move = BreathingMove.new(
        start_pose: FullBodyPose.neutral(),
        interpolation_duration: 0.0,
        breathing_z_amplitude: 0.01,
        breathing_frequency: 1.0
      )

      # Sample at different phases
      pose_0 = Move.evaluate(move, 0.0)
      pose_quarter = Move.evaluate(move, 0.25)
      pose_half = Move.evaluate(move, 0.5)

      # Z should oscillate (using sine wave)
      # At t=0: sin(0) = 0, so z = 0
      # At t=0.25: sin(pi/2) = 1, so z = amplitude
      # At t=0.5: sin(pi) = 0, so z = 0

      assert_in_delta pose_0.head_z, 0.0, 0.001
      assert_in_delta pose_quarter.head_z, 0.01, 0.002
      assert_in_delta pose_half.head_z, 0.0, 0.002
    end
  end

  describe "Inspect protocol" do
    test "shows parameters" do
      move = BreathingMove.new(
        start_pose: FullBodyPose.neutral(),
        breathing_frequency: 0.15
      )

      result = inspect(move)

      assert result =~ "#BreathingMove"
      assert result =~ "0.15Hz"
    end
  end
end
