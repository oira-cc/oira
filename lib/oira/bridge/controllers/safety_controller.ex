defmodule Oira.Bridge.SafetyController do
  @moduledoc """
  Controller for safety commands.
  """

  use Phoenix.Controller, formats: [:json]

  def arm(conn, _params) do
    case Oira.arm() do
      :ok ->
        json(conn, %{status: "ok", state: "armed"})

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{status: "error", reason: inspect(reason)})
    end
  end

  def disarm(conn, _params) do
    respond(conn, Oira.disarm(), "disarmed")
  end

  def emergency_stop(conn, _params) do
    respond(conn, Oira.emergency_stop(), "emergency_stopped")
  end

  defp respond(conn, :ok, state), do: json(conn, %{status: "ok", state: state})
  defp respond(conn, {:error, _}, _state) do
    conn |> put_status(503) |> json(%{status: "error", reason: "Torque release unconfirmed"})
  end
end
