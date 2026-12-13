defmodule OiraWeb.AccessControllerTest do
  use OiraWeb.LiveCase, async: false

  alias Oira.Access

  test "valid share link stores the verified grant and redirects", %{conn: conn} do
    {:ok, grant, token} = Access.create_grant("Shared tablet", :viewer, 3_600)

    conn = get(conn, "/access/link/#{token}?return_to=%2Flitestudio")

    assert redirected_to(conn) == "/litestudio"
    assert Plug.Conn.get_session(conn, "access_grant_id") == grant.id
    assert Plug.Conn.get_session(conn, "access_token") == token
  end

  test "invalid, expired, and revoked links show honest errors", %{conn: conn} do
    invalid = get(conn, "/access/link/not-valid")
    assert invalid.status == 401
    assert invalid.resp_body =~ "Invalid access"

    {:ok, _expired, expired_token} = Access.create_grant("Expired", :viewer, 0)
    expired = Phoenix.ConnTest.build_conn() |> get("/access/link/#{expired_token}")
    assert expired.status == 410
    assert expired.resp_body =~ "Access expired"

    {:ok, revoked_grant, revoked_token} = Access.create_grant("Revoked", :viewer, 3_600)
    :ok = Access.revoke(revoked_grant.id)
    revoked = Phoenix.ConnTest.build_conn() |> get("/access/link/#{revoked_token}")
    assert revoked.status == 403
    assert revoked.resp_body =~ "Access revoked"
  end

  test "PIN POST redeems once and establishes a session", %{conn: conn} do
    pin = Access.create_pin("PIN guest", :viewer, 300)

    conn =
      post(conn, "/access/pin", %{
        "access" => %{"pin" => pin, "return_to" => "/apps"}
      })

    assert redirected_to(conn) == "/apps"
    grant_id = Plug.Conn.get_session(conn, "access_grant_id")
    token = Plug.Conn.get_session(conn, "access_token")
    assert {:ok, grant} = Access.verify(token)
    assert grant.id == grant_id

    reused =
      Phoenix.ConnTest.build_conn()
      |> post("/access/pin", %{"access" => %{"pin" => pin}})

    assert reused.status == 401
    assert reused.resp_body =~ "Invalid access"
  end

  test "share link rejects an external return target", %{conn: conn} do
    {:ok, _grant, token} = Access.create_grant("Safe redirect", :viewer, 3_600)
    conn = get(conn, "/access/link/#{token}?return_to=https%3A%2F%2Fevil.example")
    assert redirected_to(conn) == "/showcase"
  end
end
