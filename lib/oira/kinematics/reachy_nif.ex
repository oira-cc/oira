defmodule Oira.Kinematics.ReachyNif do
  @moduledoc """
  NIF bindings to official Pollen Robotics Stewart Platform kinematics.

  This module wraps the reachy_mini_rust_kinematics library (forked with
  Rustler bindings) to provide exact-match kinematics with the Python SDK.

  ## Usage

  The module must be initialized before use:

      ReachyNif.init()

  This loads the motor configuration from priv/kinematics/motors.json and
  sets up all 6 branch transforms and parities.

  ## Constants (from upstream)

  - Motor arm length: 38mm
  - Rod length: 90mm
  - Head Z offset: 177mm

  ## Parity Pattern

  From motors.json, the solution (parity) pattern is alternating:
  - Motor 1: -1 (solution: 0)
  - Motor 2: +1 (solution: 1)
  - Motor 3: -1 (solution: 0)
  - Motor 4: +1 (solution: 1)
  - Motor 5: -1 (solution: 0)
  - Motor 6: +1 (solution: 1)
  """

  use Rustler,
    otp_app: :oira,
    crate: "reachy_kinematics_nif",
    path: "native/reachy_kinematics_nif"

  # Head Z offset from upstream (0.177m)
  @head_z_offset 0.177

  # NIF stubs - replaced at load time
  def reachy_init(_motors_json), do: :erlang.nif_error(:nif_not_loaded)
  def reachy_is_initialized(), do: :erlang.nif_error(:nif_not_loaded)
  def reachy_inverse_kinematics(_transform, _body_yaw), do: :erlang.nif_error(:nif_not_loaded)

  def reachy_inverse_kinematics_safe(_transform, _body_yaw, _max_rel, _max_body),
    do: :erlang.nif_error(:nif_not_loaded)

  def reachy_forward_kinematics(_joint_angles, _body_yaw), do: :erlang.nif_error(:nif_not_loaded)
  def reachy_reset_fk(_transform), do: :erlang.nif_error(:nif_not_loaded)
  def reachy_get_geometry(), do: :erlang.nif_error(:nif_not_loaded)
  def reachy_read_xmos_doa(), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Read Reachy Mini's onboard XMOS XVF3800 4-mic Direction-of-Arrival directly
  via pure-Rust Linux USBDEVFS ioctl (ZERO Python, ZERO libusb-dev).

  Returns `{:ok, {doa_rad, speech_detected}}` (0 = left, π/2 = front, π = right)
  or `{:error, reason}` on host/macOS or when no XMOS USB device is attached.
  """
  @spec read_xmos_doa() :: {:ok, {float(), boolean()}} | {:error, term()}
  def read_xmos_doa do
    reachy_read_xmos_doa()
  rescue
    e -> {:error, e}
  end

  @doc """
  Initialize kinematics from motors.json configuration.

  Must be called before any kinematics functions.
  Returns :ok or {:error, reason}.
  """
  @spec init() :: :ok | {:error, term()}
  def init do
    # Use kinematics_data.json (Python SDK format with geometry) as primary
    # Falls back to motors.json (legacy format) if not found
    priv_dir = :code.priv_dir(:oira)
    config_path = Path.join(priv_dir, "kinematics/kinematics_data.json")

    config_path =
      if File.exists?(config_path) do
        config_path
      else
        Path.join(priv_dir, "kinematics/motors.json")
      end

    case File.read(config_path) do
      {:ok, json} ->
        case reachy_init(json) do
          {:ok, true} -> :ok
          {:error, reason} -> {:error, reason}
          other -> {:error, {:unexpected, other}}
        end

      {:error, reason} ->
        {:error, {:config_load_failed, reason}}
    end
  end

  @doc """
  Check if kinematics is initialized.
  """
  @spec initialized?() :: boolean()
  def initialized?, do: reachy_is_initialized()

  @doc """
  Inverse kinematics: head pose → 6 Stewart joint angles.

  ## Parameters

  - `pose` - Map with :x, :y, :z (meters) and :roll, :pitch, :yaw (radians)
  - `body_yaw` - Current body yaw angle (radians), or nil for no body rotation

  ## Returns

  List of 6 joint angles in radians [s1, s2, s3, s4, s5, s6]
  """
  @spec inverse_kinematics(map(), float() | nil) :: {:ok, [float()]} | {:error, term()}
  def inverse_kinematics(pose, body_yaw \\ nil) do
    transform = pose_to_transform(pose)

    case reachy_inverse_kinematics(transform, body_yaw) do
      {:ok, angles} when is_list(angles) -> {:ok, angles}
      {:error, reason} -> {:error, reason}
      angles when is_list(angles) -> {:ok, angles}
      error -> {:error, error}
    end
  end

  @doc """
  Safe inverse kinematics with automatic body yaw adjustment.

  ## Parameters

  - `pose` - Head pose map
  - `body_yaw` - Current body yaw (radians)
  - `max_relative_yaw` - Max angle between head and body (radians), default ~65°
  - `max_body_yaw` - Max body yaw magnitude (radians), default ~160°

  ## Returns

  List of 7 values: [body_yaw, s1, s2, s3, s4, s5, s6]
  The first element is the (possibly adjusted) body yaw.
  """
  @spec inverse_kinematics_safe(map(), float(), float(), float()) ::
          {:ok, [float()]} | {:error, term()}
  def inverse_kinematics_safe(pose, body_yaw, max_relative_yaw \\ 1.13, max_body_yaw \\ 2.79) do
    transform = pose_to_transform(pose)

    case reachy_inverse_kinematics_safe(transform, body_yaw, max_relative_yaw, max_body_yaw) do
      {:ok, angles} when is_list(angles) -> {:ok, angles}
      {:error, reason} -> {:error, reason}
      angles when is_list(angles) -> {:ok, angles}
      error -> {:error, error}
    end
  end

  @doc """
  Forward kinematics: 6 Stewart joint angles → head pose.

  ## Parameters

  - `joint_angles` - List of 6 angles [s1..s6] in radians
  - `body_yaw` - Body yaw angle (radians), or nil

  ## Returns

  Pose map with :x, :y, :z, :roll, :pitch, :yaw
  """
  @spec forward_kinematics([float()], float() | nil) :: {:ok, map()} | {:error, term()}
  def forward_kinematics(joint_angles, body_yaw \\ nil) when length(joint_angles) == 6 do
    case reachy_forward_kinematics(joint_angles, body_yaw) do
      {:ok, transform} when is_list(transform) ->
        pose = transform_to_pose(transform)
        {:ok, pose}

      {:error, reason} ->
        {:error, reason}

      transform when is_list(transform) ->
        pose = transform_to_pose(transform)
        {:ok, pose}

      error ->
        {:error, error}
    end
  end

  @doc """
  Get geometry constants from upstream.

  Returns {motor_arm_length, rod_length, head_z_offset} in meters.
  """
  @spec get_geometry() :: {float(), float(), float()}
  def get_geometry, do: reachy_get_geometry()

  @doc """
  Get the head Z offset constant.
  """
  @spec head_z_offset() :: float()
  def head_z_offset, do: @head_z_offset

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Convert pose map to 4x4 transform matrix (nested list)
  defp pose_to_transform(%{x: x, y: y, z: z, roll: roll, pitch: pitch, yaw: yaw}) do
    # Apply HEAD_Z_OFFSET as upstream does
    z_with_offset = z + @head_z_offset

    # Rotation matrix from Euler angles (XYZ convention)
    cr = :math.cos(roll)
    sr = :math.sin(roll)
    cp = :math.cos(pitch)
    sp = :math.sin(pitch)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)

    # Combined rotation matrix
    r11 = cy * cp
    r12 = cy * sp * sr - sy * cr
    r13 = cy * sp * cr + sy * sr
    r21 = sy * cp
    r22 = sy * sp * sr + cy * cr
    r23 = sy * sp * cr - cy * sr
    r31 = -sp
    r32 = cp * sr
    r33 = cp * cr

    [
      [r11, r12, r13, x],
      [r21, r22, r23, y],
      [r31, r32, r33, z_with_offset],
      [0.0, 0.0, 0.0, 1.0]
    ]
  end

  # Also accept keyword list or partial pose
  defp pose_to_transform(pose) when is_map(pose) do
    full_pose = %{
      x: Map.get(pose, :x, 0.0),
      y: Map.get(pose, :y, 0.0),
      z: Map.get(pose, :z, 0.0),
      roll: Map.get(pose, :roll, 0.0),
      pitch: Map.get(pose, :pitch, 0.0),
      yaw: Map.get(pose, :yaw, 0.0)
    }

    pose_to_transform(full_pose)
  end

  # Convert 4x4 transform matrix to pose map
  defp transform_to_pose(transform) do
    [[r11, r12, _r13, x], [r21, r22, _r23, y], [r31, r32, r33, z], _] = transform

    # Extract Euler angles from rotation matrix
    pitch = :math.asin(-r31)

    {roll, yaw} =
      if abs(:math.cos(pitch)) > 1.0e-6 do
        roll = :math.atan2(r32, r33)
        yaw = :math.atan2(r21, r11)
        {roll, yaw}
      else
        # Gimbal lock
        roll = 0.0
        yaw = :math.atan2(-r12, r22)
        {roll, yaw}
      end

    %{
      x: x,
      y: y,
      # Remove offset for user-facing value
      z: z - @head_z_offset,
      roll: roll,
      pitch: pitch,
      yaw: yaw
    }
  end
end
