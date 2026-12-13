defmodule Oira.Sleep do
  @moduledoc """
  Sleep choreography owned by Oira.Runtime. Pollen's Cartesian SLEEP_HEAD_POSE
  is relative to INIT_HEAD_POSE. Solve the full matrix with the installed
  geometry rather than using the separate simulation joint seed as an offset.
  """
  alias Oira.Kinematics.ReachyNif
  alias Oira.Motor.{Config, Controller, Math}

  @sleep_head_pose [
    [0.911, 0.004, 0.413, -0.021],
    [-0.004, 1.0, -0.001, 0.001],
    [-0.413, -0.001, 0.911, -0.044],
    [0.0, 0.0, 0.0, 1.0]
  ]

  def awake_home do
    :persistent_term.get({__MODULE__, :neutral}, Oira.Config.HomePositions.all())
  end

  def remember_neutral(ticks) do
    :persistent_term.put({__MODULE__, :neutral}, ticks)
  end

  def phase do
    if Process.whereis(Oira.Runtime),
      do: GenServer.call(Oira.Runtime, :sleep_phase),
      else: :unavailable
  end

  def sleep(lang \\ "en") when lang in ["en", "es"], do: request({:sleep, lang})
  def wake, do: request(:wake)

  @doc """
  Explicit user-initiated wake-up from any disarmed state (`:sleeping` or
  post-boot/disarm `:awake`). Always smoothly interpolates from actual
  measured encoder positions up to awake neutral before releasing to
  50 Hz Motion.Manager breathing.
  """
  def wake_up, do: request(:wake_up)

  defp request(cmd) do
    cond do
      Application.get_env(:oira, :backend) == :reachy_daemon -> {:error, :unsupported_backend}
      not Oira.Body.ready?() -> {:error, :unavailable}
      true -> GenServer.call(Oira.Runtime, cmd)
    end
  end

  def targets(:sleep) do
    {_, _, z} = ReachyNif.reachy_get_geometry()
    matrix = update_in(@sleep_head_pose, [Access.at(2), Access.at(3)], &(&1 + z))

    with {:ok, ticks} <- solve(ReachyNif.reachy_inverse_kinematics(matrix, 0.0), -3.05, 3.05) do
      {:ok, [{ticks, 1900}]}
    end
  end

  def targets(:wake) do
    with {:ok, neutral} <- solve(ReachyNif.inverse_kinematics(%{}, 0.0), 0.0, 0.0),
         {:ok, tilt} <-
           solve(ReachyNif.inverse_kinematics(%{roll: :math.pi() / 9}, 0.0), 0.0, 0.0) do
      {:ok, [{neutral, 1500}, {tilt, 200}, {neutral, 200}]}
    end
  end

  defp solve({:ok, joints}, right, left) when length(joints) == 6 do
    ticks =
      Enum.zip(10..18, [0.0 | joints] ++ [right, left])
      |> Map.new(fn {id, rad} -> {id, Math.radians_to_ticks(rad)} end)

    validate(ticks)
  end

  defp solve(_, _, _), do: {:error, :ik_failed}

  def present do
    with {:ok, positions} <- Controller.read_positions(Config.all_ids()), do: validate(positions)
  end

  defp validate(ticks) do
    if Enum.all?(Config.all(), fn c ->
         p = ticks[c.id]
         is_integer(p) and p == Math.clamp_to_config(p, c)
       end), do: {:ok, ticks}, else: {:error, :invalid_pose}
  end

  def touch(detector) do
    case Controller.read_positions([17, 18]) do
      {:ok, %{17 => r, 18 => l}} when r in 0..4095 and l in 0..4095 ->
        Oira.AntennaTouchDetector.update(
          detector,
          {Math.ticks_to_radians(r), Math.ticks_to_radians(l)}
        )

      _ ->
        {false, detector}
    end
  end

  def frame(from, target, t) do
    blend = t * t * t * (10 + t * (-15 + 6 * t))
    Map.new(target, fn {id, goal} -> {id, round(from[id] + (goal - from[id]) * blend)} end)
  end
end
