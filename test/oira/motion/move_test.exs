defmodule Oira.Motion.MoveTest do
  use ExUnit.Case, async: true

  alias Oira.Motion.{Move, FullBodyPose, EmotionMove, BreathingMove}

  describe "duration/1" do
    test "returns duration for finite moves" do
      move = %EmotionMove{
        pose: FullBodyPose.neutral(),
        hold_duration: 2.0
      }

      assert Move.duration(move) == 2.0
    end

    test "returns :infinity for infinite moves" do
      move = %BreathingMove{start_pose: FullBodyPose.neutral()}

      assert Move.duration(move) == :infinity
    end
  end

  describe "complete?/2" do
    test "returns true when t >= duration" do
      move = %EmotionMove{
        pose: FullBodyPose.neutral(),
        hold_duration: 2.0
      }

      refute Move.complete?(move, 1.0)
      assert Move.complete?(move, 2.0)
      assert Move.complete?(move, 3.0)
    end

    test "returns false for infinite moves" do
      move = %BreathingMove{start_pose: FullBodyPose.neutral()}

      refute Move.complete?(move, 0.0)
      refute Move.complete?(move, 1000.0)
    end
  end

  describe "evaluate/2" do
    test "delegates to move module" do
      pose = %FullBodyPose{head_pitch: 0.1}
      move = %EmotionMove{pose: pose, hold_duration: 2.0}

      result = Move.evaluate(move, 0.5)

      assert result.head_pitch == 0.1
    end
  end
end
