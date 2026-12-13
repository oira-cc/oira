defmodule Oira.Bridge.StateController do
  @moduledoc """
  Controller for robot state and non-blocking concurrency diagnostics.
  """

  use Phoenix.Controller, formats: [:json]

  def index(conn, _params) do
    json(conn, Oira.status())
  end

  def head(conn, _params) do
    json(conn, %{pose: Oira.get_head_pose()})
  end

  def motors(conn, _params) do
    body_state = Oira.Body.get_state()

    json(conn, %{
      positions: body_state.positions,
      temperatures: body_state.temperatures,
      enabled: body_state.enabled
    })
  end

  def diagnostics(conn, _params) do
    concurrency = Oira.Telemetry.ConcurrencyProbe.snapshot()
    {:ok, results} = Oira.run_diagnostics()
    json(conn, %{status: "ok", diagnostics: results, concurrency: concurrency})
  end
end
