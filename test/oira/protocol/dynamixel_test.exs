defmodule Oira.Protocol.DynamixelTest do
  use ExUnit.Case, async: true

  alias Oira.Protocol.Dynamixel

  describe "address/1" do
    test "returns correct addresses for known registers" do
      assert Dynamixel.address(:torque_enable) == 64
      assert Dynamixel.address(:goal_position) == 116
      assert Dynamixel.address(:present_position) == 132
      assert Dynamixel.address(:present_temperature) == 146
    end

    test "returns nil for unknown register" do
      assert Dynamixel.address(:unknown_register) == nil
    end
  end

  describe "build_torque_packet/2" do
    test "builds enable packet" do
      packet = Dynamixel.build_torque_packet(10, true)
      assert is_binary(packet)
      # Header check
      assert <<0xFF, 0xFF, 0xFD, 0x00, _rest::binary>> = packet
    end

    test "builds disable packet" do
      packet = Dynamixel.build_torque_packet(10, false)
      assert is_binary(packet)
    end
  end

  describe "build_sync_goal_positions/1" do
    test "builds packet for multiple motors" do
      pairs = [{11, 0.5}, {12, 0.3}, {13, -0.2}]
      packet = Dynamixel.build_sync_goal_positions(pairs)

      assert is_binary(packet)
      # Header check for broadcast packet
      assert <<0xFF, 0xFF, 0xFD, 0x00, 0xFE, _rest::binary>> = packet
    end
  end

  describe "position_to_radians/1" do
    test "converts center position to zero radians" do
      radians = Dynamixel.position_to_radians(2048)
      # 2048 is center for XL330 (0-4095 range) = 0 radians
      assert_in_delta radians, 0.0, 0.01
    end

    test "converts zero position to negative pi radians" do
      radians = Dynamixel.position_to_radians(0)
      # 0 is minimum = -pi radians
      assert_in_delta radians, -:math.pi(), 0.01
    end

    test "converts max position to positive pi radians" do
      radians = Dynamixel.position_to_radians(4095)
      # 4095 is maximum ≈ +pi radians
      assert_in_delta radians, :math.pi(), 0.01
    end
  end

  describe "radians_to_position/1" do
    test "converts zero radians to center position" do
      position = Dynamixel.radians_to_position(0.0)
      assert position == 2048
    end

    test "converts negative pi to zero position" do
      position = Dynamixel.radians_to_position(-:math.pi())
      assert position == 0
    end

    test "converts positive pi to max position" do
      position = Dynamixel.radians_to_position(:math.pi())
      assert position == 4096
    end
  end

  describe "crc16/1" do
    test "calculates CRC for header" do
      # Simple smoke test that CRC calculation works
      data = <<0xFF, 0xFF, 0xFD, 0x00, 0x01, 0x04, 0x00>>
      crc = Dynamixel.crc16(data)
      assert is_integer(crc)
      assert crc >= 0 and crc <= 0xFFFF
    end
  end

  describe "build_ping_packet/1" do
    test "builds valid ping packet" do
      packet = Dynamixel.build_ping_packet(10)
      assert is_binary(packet)
      # Should be 10 bytes: header(4) + id(1) + length(2) + instruction(1) + crc(2)
      assert byte_size(packet) == 10
    end
  end

  describe "build_write_packet/3" do
    test "builds packet with atom address" do
      packet = Dynamixel.build_write_packet(10, :goal_position, <<1024::little-32>>)
      assert is_binary(packet)
      assert <<0xFF, 0xFF, 0xFD, 0x00, 10, _rest::binary>> = packet
    end

    test "builds packet with integer address" do
      packet = Dynamixel.build_write_packet(10, 116, <<1024::little-32>>)
      assert is_binary(packet)
    end
  end

  describe "build_read_packet/3" do
    test "builds packet to read position" do
      packet = Dynamixel.build_read_packet(10, :present_position, 4)
      assert is_binary(packet)
      # Should be 14 bytes: header(4) + id(1) + length(2) + instruction(1) + addr(2) + len(2) + crc(2)
      assert byte_size(packet) == 14
    end
  end
end
