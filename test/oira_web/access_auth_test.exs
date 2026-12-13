defmodule OiraWeb.AccessAuthTest do
  use OiraWeb.LiveCase, async: false

  alias Oira.Access

  test "access entry is public and shows the PIN form" do
    conn = Phoenix.ConnTest.build_conn()
    {:ok, _view, html} = live(conn, "/access")

    assert html =~ "Pairing PIN"
    assert html =~ ~s(action="/access/pin")
    assert html =~ ~s(inputmode="numeric")
    assert html =~ ~s(maxlength="6")
    assert html =~ "Let’s connect"
    assert html =~ "Have a link?"
  end

  test "access entry presents wrong and expired PIN states differently" do
    {:ok, invalid_view, _html} = live(Phoenix.ConnTest.build_conn(), "/access?error=invalid")
    assert has_element?(invalid_view, "#pin-error", "That PIN didn’t work")
    assert render(invalid_view) =~ "Check all six numbers"

    {:ok, expired_view, _html} = live(Phoenix.ConnTest.build_conn(), "/access?error=expired")
    assert has_element?(expired_view, "#pin-error", "That PIN has expired")
    assert render(expired_view) =~ "Ask the robot owner"
  end

  test "showcase LiveView redirects without a grant and preserves return_to" do
    conn = Phoenix.ConnTest.build_conn()

    assert {:error, {:redirect, redirect}} = live(conn, "/showcase")
    assert redirect.to == "/access?return_to=%2Fshowcase"
  end

  test "valid grant enters Oira Live Showcase", %{conn: conn} do
    assert {:ok, view, _html} = live(conn, "/showcase")
    assert has_element?(view, "#oira-showcase")
  end

  test "revocation immediately kicks a connected LiveView", %{
    conn: conn,
    access_grant: access_grant
  } do
    {:ok, view, _html} = live(conn, "/showcase")

    assert :ok = Access.revoke(access_grant.id)
    assert_redirect(view, "/access")
  end
end
