defmodule OiraWeb.AccessController do
  @moduledoc """
  Establishes verified access sessions from share links and pairing PINs.
  """

  use OiraWeb, :controller

  alias Oira.Access
  alias OiraWeb.AccessAuth

  @pin_grant_ttl_seconds 24 * 60 * 60

  def redeem_link(conn, %{"token" => raw_token} = params) do
    case Access.verify(raw_token) do
      {:ok, grant} ->
        establish_session(conn, grant, raw_token, params)

      {:error, reason} ->
        render_access_error(conn, reason)
    end
  end

  def redeem_pin(conn, params) do
    pin = get_in(params, ["access", "pin"]) || params["pin"]

    case Access.redeem_pin(pin, @pin_grant_ttl_seconds) do
      {:ok, grant, raw_token} ->
        establish_session(conn, grant, raw_token, params)

      {:error, reason} ->
        render_access_error(conn, reason)
    end
  end

  defp establish_session(conn, grant, raw_token, params) do
    return_to =
      params["return_to"] ||
        get_in(params, ["access", "return_to"]) ||
        get_session(conn, "access_return_to")

    conn
    |> put_session("access_grant_id", grant.id)
    |> put_session("access_token", raw_token)
    |> redirect(to: AccessAuth.safe_return_to(return_to))
  end

  defp render_access_error(conn, reason) do
    {status, title, message} = error_details(reason)

    body = """
    <!doctype html>
    <html lang="en">
      <head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>#{title}</title></head>
      <body style="font-family:system-ui;max-width:36rem;margin:4rem auto;padding:1.5rem;color:#172033">
        <h1>#{title}</h1>
        <p>#{message}</p>
        <p><a href="/access">Try another PIN or share link</a></p>
      </body>
    </html>
    """

    conn
    |> delete_session("access_grant_id")
    |> delete_session("access_token")
    |> put_status(status)
    |> html(body)
  end

  defp error_details(:expired) do
    {410, "Access expired",
     "This PIN or share link has expired. Ask the robot owner for a new one."}
  end

  defp error_details(:revoked) do
    {403, "Access revoked", "The robot owner revoked this share link."}
  end

  defp error_details(:rate_limited) do
    {429, "Too many attempts",
     "Please wait a minute before trying another pairing PIN."}
  end

  defp error_details(_reason) do
    {401, "Invalid access", "This PIN or share link is not valid."}
  end
end
