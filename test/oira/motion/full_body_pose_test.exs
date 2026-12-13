defmodule Oira.Motion.FullBodyPoseTest do
  use ExUnit.Case, async: true

  alias Oira.Motion.FullBodyPose

  describe "neutral/0" do
    test "returns all zeros" do
      pose = FullBodyPose.neutral()

      assert pose.head_x == 0.0
      assert pose.head_y == 0.0
      assert pose.head_z == 0.0
      assert pose.head_roll == 0.0
      assert pose.head_pitch == 0.0
      assert pose.head_yaw == 0.0
      assert pose.antenna_left == 0.0
      assert pose.antenna_right == 0.0
      assert pose.body_yaw == 0.0
    end
  end

  describe "compose/2" do
    test "adds two poses together" do
      base = %FullBodyPose{head_pitch: 0.1, antenna_left: 0.5}
      offset = %FullBodyPose{head_pitch: 0.05, antenna_right: 0.3}

      result = FullBodyPose.compose(base, offset)

      assert_in_delta result.head_pitch, 0.15, 0.001
      assert_in_delta result.antenna_left, 0.5, 0.001
      assert_in_delta result.antenna_right, 0.3, 0.001
    end

    test "composes with neutral is identity" do
      pose = %FullBodyPose{head_pitch: 0.1, head_yaw: 0.2}
      neutral = FullBodyPose.neutral()

      assert FullBodyPose.compose(pose, neutral) == pose
      assert FullBodyPose.compose(neutral, pose) == pose
    end
  end

  describe "interpolate/3" do
    test "returns from pose at t=0" do
      from = %FullBodyPose{head_pitch: 0.0}
      to = %FullBodyPose{head_pitch: 1.0}

      result = FullBodyPose.interpolate(from, to, 0.0)

      assert_in_delta result.head_pitch, 0.0, 0.001
    end

    test "returns to pose at t=1" do
      from = %FullBodyPose{head_pitch: 0.0}
      to = %FullBodyPose{head_pitch: 1.0}

      result = FullBodyPose.interpolate(from, to, 1.0)

      assert_in_delta result.head_pitch, 1.0, 0.001
    end

    test "returns midpoint at t=0.5" do
      from = %FullBodyPose{head_pitch: 0.0, antenna_left: 1.0}
      to = %FullBodyPose{head_pitch: 1.0, antenna_left: 0.0}

      result = FullBodyPose.interpolate(from, to, 0.5)

      assert_in_delta result.head_pitch, 0.5, 0.001
      assert_in_delta result.antenna_left, 0.5, 0.001
    end

    test "clamps t to [0, 1]" do
      from = %FullBodyPose{head_pitch: 0.0}
      to = %FullBodyPose{head_pitch: 1.0}

      assert FullBodyPose.interpolate(from, to, -0.5).head_pitch == 0.0
      assert FullBodyPose.interpolate(from, to, 1.5).head_pitch == 1.0
    end
  end

  describe "scale/2" do
    test "scales all values by factor" do
      pose = %FullBodyPose{
        head_pitch: 0.1,
        head_yaw: 0.2,
        antenna_left: 0.5,
        antenna_right: -0.5
      }

      result = FullBodyPose.scale(pose, 2.0)

      assert_in_delta result.head_pitch, 0.2, 0.001
      assert_in_delta result.head_yaw, 0.4, 0.001
      assert_in_delta result.antenna_left, 1.0, 0.001
      assert_in_delta result.antenna_right, -1.0, 0.001
    end

    test "scale by 0 returns neutral" do
      pose = %FullBodyPose{head_pitch: 0.1, head_yaw: 0.2}
      result = FullBodyPose.scale(pose, 0.0)

      assert result == FullBodyPose.neutral()
    end
  end

  describe "to_stewart_pose/1" do
    test "extracts stewart platform fields" do
      pose = %FullBodyPose{
        head_x: 0.01,
        head_y: 0.02,
        head_z: 0.03,
        head_roll: 0.1,
        head_pitch: 0.2,
        head_yaw: 0.3,
        antenna_left: 0.5
      }

      stewart = FullBodyPose.to_stewart_pose(pose)

      assert stewart.x == 0.01
      assert stewart.y == 0.02
      assert stewart.z == 0.03
      assert stewart.roll == 0.1
      assert stewart.pitch == 0.2
      assert stewart.yaw == 0.3
    end
  end

  describe "Inspect protocol" do
    test "shows compact representation" do
      pose = %FullBodyPose{head_pitch: 0.1, antenna_left: 0.5}
      result = inspect(pose)

      assert result =~ "#FullBodyPose"
      # Format includes head position, rotation, antenna, and body
      assert result =~ "head="
      assert result =~ "ant="
    end
  end
end
