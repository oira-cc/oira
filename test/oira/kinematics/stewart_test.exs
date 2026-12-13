defmodule Oira.Kinematics.StewartTest do
  use ExUnit.Case, async: true

  alias Oira.Kinematics.Stewart

  describe "neutral_pose/0" do
    test "returns zeroed pose" do
      pose = Stewart.neutral_pose()

      assert pose.x == 0.0
      assert pose.y == 0.0
      assert pose.z == 0.0
      assert pose.roll == 0.0
      assert pose.pitch == 0.0
      assert pose.yaw == 0.0
    end
  end

  describe "apply_limits/1" do
    test "clamps translation within limits" do
      pose = %{x: 0.05, y: -0.05, z: 0.05, roll: 0, pitch: 0, yaw: 0}
      clamped = Stewart.apply_limits(pose)

      assert clamped.x == 0.02
      assert clamped.y == -0.02
      assert clamped.z == 0.02
    end

    test "clamps rotation within limits" do
      pose = %{x: 0, y: 0, z: 0, roll: 1.5, pitch: -1.5, yaw: 5.0}
      clamped = Stewart.apply_limits(pose)

      assert clamped.roll == 0.70
      assert clamped.pitch == -0.70
      assert_in_delta clamped.yaw, 3.14159, 0.001
    end
  end

  describe "interpolate/3" do
    test "returns from pose at t=0" do
      from = %{x: 0, y: 0, z: 0, roll: 0, pitch: 0, yaw: 0}
      to = %{x: 1, y: 1, z: 1, roll: 1, pitch: 1, yaw: 1}

      result = Stewart.interpolate(from, to, 0.0)

      assert result.x == 0
      assert result.y == 0
      assert result.z == 0
    end

    test "returns to pose at t=1" do
      from = %{x: 0, y: 0, z: 0, roll: 0, pitch: 0, yaw: 0}
      to = %{x: 1, y: 1, z: 1, roll: 1, pitch: 1, yaw: 1}

      result = Stewart.interpolate(from, to, 1.0)

      assert result.x == 1
      assert result.y == 1
      assert result.z == 1
    end

    test "interpolates at midpoint" do
      from = %{x: 0, y: 0, z: 0, roll: 0, pitch: 0, yaw: 0}
      to = %{x: 1, y: 2, z: 3, roll: 0.2, pitch: 0.4, yaw: 0.6}

      result = Stewart.interpolate(from, to, 0.5)

      assert_in_delta result.x, 0.5, 0.001
      assert_in_delta result.y, 1.0, 0.001
      assert_in_delta result.z, 1.5, 0.001
    end
  end

  describe "look_at/2" do
    test "returns valid pose for target in front" do
      target = {0.5, 0.0, 0.15}
      pose = Stewart.look_at(target, 0.0)

      assert is_map(pose)
      assert Map.has_key?(pose, :pitch)
      assert Map.has_key?(pose, :yaw)
    end

    test "accounts for body yaw" do
      target = {0.5, 0.0, 0.15}

      pose1 = Stewart.look_at(target, 0.0)
      pose2 = Stewart.look_at(target, 0.5)

      refute pose1.yaw == pose2.yaw
    end
  end
end
