defmodule Oira.Bridge.MotionController do
  @moduledoc """
  Controller for motion commands.
  """

  use Phoenix.Controller, formats: [:json]

  @doc """
  Move head to a pose.

  ## Request Body
  ```json
  {
    "pose": {"pitch": 0.2, "yaw": 0.1, ...},
    "duration": 0.5
  }
  ```
  """
  def head(conn, params) do
    pose = parse_pose(params["pose"] || %{})
    duration = params["duration"] || 0.5

    case Oira.set_head_pose(pose, duration: duration) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{status: "error", reason: inspect(reason)})
    end
  end

  @doc """
  Look at a point in world coordinates.

  ## Request Body
  ```json
  {
    "target": {"x": 0.5, "y": 0.1, "z": 0.3},
    "duration": 0.5
  }
  ```
  """
  def look_at(conn, params) do
    target = params["target"] || %{}
    x = target["x"] || 0.5
    y = target["y"] || 0.0
    z = target["z"] || 0.15
    duration = params["duration"] || 0.5

    case Oira.look_at({x, y, z}, duration: duration) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{status: "error", reason: inspect(reason)})
    end
  end

  @doc """
  Set body yaw angle.

  ## Request Body
  ```json
  {
    "yaw": 0.5,
    "duration": 0.5
  }
  ```
  """
  def body(conn, params) do
    yaw = params["yaw"] || 0.0
    duration = params["duration"] || 0.5

    case Oira.set_body_yaw(yaw, duration: duration) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{status: "error", reason: inspect(reason)})
    end
  end

  @doc """
  Set antenna positions.

  ## Request Body
  ```json
  {
    "right": -0.2,
    "left": 0.2,
    "duration": 0.3
  }
  ```
  """
  def antennas(conn, params) do
    right = params["right"] || 0.0
    left = params["left"] || 0.0
    duration = params["duration"] || 0.3

    case Oira.set_antennas(right, left, duration: duration) do
      :ok ->
        json(conn, %{status: "ok"})

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{status: "error", reason: inspect(reason)})
    end
  end

  @doc """
  Center head and body.
  """
  def center(conn, params) do
    duration = params["duration"] || 0.5

    Oira.center_head(duration: duration)
    Oira.set_body_yaw(0.0, duration: duration)

    json(conn, %{status: "ok"})
  end

  # Parse pose from request params
  defp parse_pose(params) do
    %{
      x: params["x"] || 0.0,
      y: params["y"] || 0.0,
      z: params["z"] || 0.0,
      roll: params["roll"] || 0.0,
      pitch: params["pitch"] || 0.0,
      yaw: params["yaw"] || 0.0
    }
  end
end
