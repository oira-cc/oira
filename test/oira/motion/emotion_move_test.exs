defmodule Oira.Motion.EmotionMoveTest do
  use ExUnit.Case, async: true

  alias Oira.Motion.{EmotionMove, FullBodyPose, Move}

  describe "new/1" do
    test "creates emotion move with pose and duration" do
      pose = %FullBodyPose{head_pitch: 0.1, antenna_left: 0.5}

      move = EmotionMove.new(pose: pose, hold_duration: 3.0)

      assert move.pose == pose
      assert move.hold_duration == 3.0
    end

    test "uses neutral pose as default" do
      move = EmotionMove.new([])

      assert move.pose == FullBodyPose.neutral()
    end

    test "uses 2.0s as default duration" do
      move = EmotionMove.new(pose: FullBodyPose.neutral())

      assert move.hold_duration == 2.0
    end
  end

  describe "duration/1" do
    test "returns hold_duration" do
      move = %EmotionMove{
        pose: FullBodyPose.neutral(),
        hold_duration: 5.0
      }

      assert Move.duration(move) == 5.0
    end
  end

  describe "evaluate/2" do
    test "returns same pose regardless of t" do
      pose = %FullBodyPose{head_pitch: 0.2, antenna_right: 0.7}
      move = %EmotionMove{pose: pose, hold_duration: 2.0}

      assert Move.evaluate(move, 0.0) == pose
      assert Move.evaluate(move, 1.0) == pose
      assert Move.evaluate(move, 1.99) == pose
    end
  end

  describe "Inspect protocol" do
    test "shows duration" do
      move = %EmotionMove{
        pose: FullBodyPose.neutral(),
        hold_duration: 2.5
      }

      result = inspect(move)

      assert result == "#EmotionMove<2.5s>"
    end
  end
end
