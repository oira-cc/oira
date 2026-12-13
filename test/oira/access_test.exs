defmodule Oira.AccessTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Oira.Access
  alias Oira.Access.Grant

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    pid = start_access(tmp_dir)
    {:ok, access: pid, data_dir: tmp_dir}
  end

  test "grant lifecycle verifies a live hashed token", %{access: access} do
    assert {:ok, grant, raw_token} =
             Access.create_grant(access, "Class tablet", :controller, 3_600)

    assert grant.id =~ "gr_"
    assert grant.role == :controller
    assert byte_size(grant.token_hash) == 32
    refute grant.token_hash == raw_token

    assert {:ok, verified} = Access.verify(access, raw_token)
    assert verified.id == grant.id
    assert %DateTime{} = verified.last_used_at
    assert {:error, :invalid} = Access.verify(access, "not-a-token")
  end

  test "expiry is checked on every verification", %{access: access} do
    assert {:ok, _grant, raw_token} = Access.create_grant(access, "Brief view", :viewer, 0)
    assert {:error, :expired} = Access.verify(access, raw_token)
  end

  test "revocation is authoritative and broadcast", %{access: access} do
    :ok = Phoenix.PubSub.subscribe(Oira.PubSub, "access:revoked")
    {:ok, grant, raw_token} = Access.create_grant(access, "Family", :viewer, 3_600)

    assert :ok = Access.revoke(access, grant.id)
    assert_receive {:revoked, grant_id}
    assert grant_id == grant.id
    assert {:error, :revoked} = Access.verify(access, raw_token)
    assert :ok = Access.revoke(access, grant.id)
  end

  test "pairing PIN is six digits, hashed, and single-use", %{access: access} do
    pin = Access.create_pin(access, "Guest", :viewer, 300)

    assert pin =~ ~r/^\d{6}$/
    refute inspect(:ets.tab2list(:sys.get_state(access).table)) =~ pin

    assert {:ok, grant, raw_token} = Access.redeem_pin(access, pin, 3_600)
    assert grant.role == :viewer
    assert {:ok, %Grant{id: id}} = Access.verify(access, raw_token)
    assert id == grant.id
    assert {:error, :invalid} = Access.redeem_pin(access, pin, 3_600)
  end

  test "expired PIN dies on redemption", %{access: access} do
    pin = Access.create_pin(access, "Late guest", :viewer, 0)
    assert {:error, :expired} = Access.redeem_pin(access, pin, 3_600)
    assert {:error, :invalid} = Access.redeem_pin(access, pin, 3_600)
  end

  test "raw tokens never enter ETS, JSON encoding, or JSONL", %{
    access: access,
    data_dir: data_dir
  } do
    {:ok, grant, raw_token} = Access.create_grant(access, "Hash only", :viewer, 3_600)
    table_dump = inspect(:ets.tab2list(:sys.get_state(access).table))
    log = File.read!(Path.join(data_dir, "grants.jsonl"))
    encoded = Jason.encode!(grant)

    refute table_dump =~ raw_token
    refute log =~ raw_token
    refute encoded =~ raw_token
    refute encoded =~ "token_hash"
    assert log =~ Base.url_encode64(grant.token_hash, padding: false)
  end

  test "JSONL replay restores create, touch, and revoke events", %{
    access: access,
    data_dir: data_dir
  } do
    {:ok, live_grant, live_token} = Access.create_grant(access, "Replay live", :viewer, 3_600)
    {:ok, touched_grant} = Access.verify(access, live_token)

    {:ok, revoked_grant, revoked_token} =
      Access.create_grant(access, "Replay revoked", :controller, 3_600)

    :ok = Access.revoke(access, revoked_grant.id)
    :ok = stop_supervised(Access)

    replayed = start_access(data_dir)

    assert {:ok, restored} = Access.verify(replayed, live_token)
    assert restored.id == live_grant.id
    assert restored.last_used_at == touched_grant.last_used_at
    assert {:error, :revoked} = Access.verify(replayed, revoked_token)
  end

  test "purge removes expired grants and compacts replay state", %{
    access: access,
    data_dir: data_dir
  } do
    {:ok, expired, _expired_token} = Access.create_grant(access, "Expired", :viewer, 0)
    {:ok, live, live_token} = Access.create_grant(access, "Live", :viewer, 3_600)

    assert :ok = Access.purge_expired(access)
    assert Enum.map(Access.list(access), & &1.id) == [live.id]
    refute File.read!(Path.join(data_dir, "grants.jsonl")) =~ expired.id

    :ok = stop_supervised(Access)
    replayed = start_access(data_dir)
    assert {:ok, %Grant{id: id}} = Access.verify(replayed, live_token)
    assert id == live.id
  end

  test "only administrators may be non-expiring", %{access: access} do
    assert {:error, :expiration_required} =
             Access.create_grant(access, "Unsafe", :controller, :infinity)

    assert {:ok, %Grant{expires_at: nil}, _raw_token} =
             Access.create_grant(access, "Console owner", :admin, :infinity)
  end

  test "bootstraps an admin link when no live administrator exists", %{tmp_dir: tmp_dir} do
    :ok = stop_supervised(Access)

    log =
      capture_log([level: :info], fn ->
        start_supervised!(
          {Access,
           name: nil,
           data_dir: tmp_dir,
           bootstrap: true,
           provision_transport: false,
           purge_interval_ms: 0}
        )
      end)

    assert log =~ "[Access] Admin link: https://localhost/access/link/"
    assert log =~ "(expires 24h)"
  end

  test "application boot token is a real controller grant" do
    auth_cfg = Application.fetch_env!(:oira, :transport_auth)
    raw_token = auth_cfg |> Keyword.fetch!(:transport) |> Keyword.fetch!(:token)

    assert System.fetch_env!("OIRA_TRANSPORT_TOKEN") == raw_token

    assert {:ok, %Grant{role: :controller, label: "Local transport organs"}} =
             Access.verify(raw_token)
  end

  defp start_access(data_dir) do
    start_supervised!(
      {Access,
       name: nil,
       data_dir: data_dir,
       bootstrap: false,
       provision_transport: false,
       purge_interval_ms: 0}
    )
  end
end
