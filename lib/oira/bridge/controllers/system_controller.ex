defmodule Oira.Bridge.SystemController do
  @moduledoc """
  Non-destructive OS coexistence switching and Hugging Face OAuth callback.
  """

  use OiraWeb, :controller

  alias Oira.Companion.{Coexistence, HFAuth, HFStack}

  def switch_os(conn, %{"target" => "stock"}) do
    case Coexistence.switch_to_stock_async() do
      {:ok, info} ->
        json(conn, %{
          ok: true,
          switching_to: "stock",
          redirect_url: "http://reachy-mini.local:8000",
          detail: info
        })

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{ok: false, error: to_string(reason)})
    end
  end

  def switch_os(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{ok: false, error: "unsupported_target"})
  end

  def hf_oauth_callback(conn, %{"code" => code, "state" => state}) do
    case HFAuth.exchange_code(code, state) do
      {:ok, %{username: username} = result} ->
        _ = HFStack.activate_full_hf_cloud()

        conn
        |> put_flash(:info, "Signed in to Hugging Face as @#{username}.")
        |> redirect_after_oauth(result[:return_url])

      {:error, _reason} ->
        conn
        |> put_flash(:error, "Hugging Face sign-in expired or failed. Please try again.")
        |> redirect(to: "/showcase")
    end
  end

  def hf_oauth_callback(conn, %{"error" => _error}) do
    conn
    |> put_flash(:error, "Hugging Face sign-in was cancelled.")
    |> redirect(to: "/showcase")
  end

  def hf_oauth_callback(conn, _params) do
    conn
    |> put_flash(:error, "Missing OAuth parameters.")
    |> redirect(to: "/showcase")
  end

  defp redirect_after_oauth(conn, "http://" <> _ = url), do: redirect(conn, external: url)
  defp redirect_after_oauth(conn, "https://" <> _ = url), do: redirect(conn, external: url)
  defp redirect_after_oauth(conn, "/" <> _ = path), do: redirect(conn, to: path)
  defp redirect_after_oauth(conn, _), do: redirect(conn, to: "/showcase")
end
