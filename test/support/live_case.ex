defmodule OiraWeb.LiveCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint Oira.Bridge.Endpoint
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      @moduletag :tmp_dir
    end
  end

  setup _context do
    Application.put_env(:oira, :backend, :mock)

    start_unless_running!(:telemetry_sup, %{
      id: :telemetry_sup,
      start: {:telemetry_sup, :start_link, []}
    })

    start_unless_running!(Plug.Crypto.Application, %{
      id: Plug.Crypto.Application,
      start: {Plug.Crypto.Application, :start, [:normal, []]}
    })

    start_unless_running!(Plug.Application, %{
      id: Plug.Application,
      start: {Plug.Application, :start, [:normal, []]}
    })

    start_unless_running!(Phoenix.PubSub, %{
      id: Phoenix.PubSub.PG,
      start: {:pg, :start_link, [Phoenix.PubSub]}
    })

    start_unless_running!(Oira.PubSub, {Phoenix.PubSub, name: Oira.PubSub})
    start_unless_running!(Oira.Access, Oira.Access)
    start_unless_running!(Oira.Bridge.Endpoint, Oira.Bridge.Endpoint)

    {:ok, access_grant, access_token} =
      Oira.Access.create_grant("LiveView test", :controller, 60 * 60)

    conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Test.init_test_session(%{
        "access_grant_id" => access_grant.id,
        "access_token" => access_token
      })

    {:ok, conn: conn, access_grant: access_grant, access_token: access_token}
  end

  defp start_unless_running!(name, child_spec) do
    case Process.whereis(name) do
      nil -> start_supervised!(child_spec)
      _pid -> :ok
    end
  end
end
