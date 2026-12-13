defmodule Oira.Bridge.Plugs.RequireAccessTest do
  use ExUnit.Case, async: false

  alias Oira.Access
  alias Oira.Bridge.Plugs.RequireAccess

  test "rejects a request without a bearer or verified session" do
    conn = call_plug(conn(), :viewer)

    assert conn.status == 401
    assert conn.halted
    assert Jason.decode!(conn.resp_body) == %{"error" => "unauthorized"}
  end

  test "accepts a live bearer grant" do
    {:ok, grant, token} = Access.create_grant("API viewer", :viewer, 3_600)

    conn =
      conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
      |> call_plug(:viewer)

    assert conn.status == nil
    assert conn.assigns.access_grant.id == grant.id
  end

  test "accepts a session only when id and token match" do
    {:ok, grant, token} = Access.create_grant("API session", :controller, 3_600)

    accepted =
      Plug.Test.conn(:get, "/api/state")
      |> Plug.Test.init_test_session(%{
        "access_grant_id" => grant.id,
        "access_token" => token
      })
      |> call_plug(:viewer)

    rejected =
      Plug.Test.conn(:get, "/api/state")
      |> Plug.Test.init_test_session(%{
        "access_grant_id" => "gr_wrong",
        "access_token" => token
      })
      |> call_plug(:viewer)

    assert accepted.assigns.access_grant.id == grant.id
    assert rejected.status == 401
  end

  test "expired and revoked bearer grants return 401" do
    {:ok, _expired, expired_token} = Access.create_grant("Expired API", :viewer, 0)
    {:ok, revoked, revoked_token} = Access.create_grant("Revoked API", :viewer, 3_600)
    :ok = Access.revoke(revoked.id)

    assert conn_with_bearer(expired_token) |> call_plug(:viewer) |> Map.fetch!(:status) == 401
    assert conn_with_bearer(revoked_token) |> call_plug(:viewer) |> Map.fetch!(:status) == 401
  end

  test "insufficient role returns 403" do
    {:ok, _grant, token} = Access.create_grant("Read only", :viewer, 3_600)
    conn = conn_with_bearer(token) |> call_plug(:controller)

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body) == %{"error" => "forbidden"}
  end

  test "emergency stop policy accepts any valid grant" do
    {:ok, grant, token} = Access.create_grant("Safety guest", :viewer, 3_600)
    conn = conn_with_bearer(token) |> call_plug(:valid)

    assert conn.status == nil
    assert conn.assigns.access_grant.id == grant.id
  end

  defp conn do
    Plug.Test.conn(:get, "/api/state")
    |> Plug.Test.init_test_session(%{})
  end

  defp conn_with_bearer(token) do
    conn()
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
  end

  defp call_plug(conn, role) do
    RequireAccess.call(conn, RequireAccess.init(role))
  end
end
