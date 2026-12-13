defmodule Oira.Access do
  @moduledoc """
  Central store for expiring grants and single-use pairing PINs.

  A GenServer serializes mutations, owns the ETS table, and persists grant
  events to an append-only JSONL log. Raw tokens and PINs are returned to the
  caller only when created and are never written to ETS or disk.
  """

  use GenServer

  require Logger

  alias Oira.Access.{Grant, SpokenPin}

  @admin_ttl_seconds 24 * 60 * 60
  @organ_ttl_seconds 30 * 24 * 60 * 60
  @default_pin_ttl_seconds 5 * 60
  @spoken_pin_cooldown_seconds 30
  @max_failed_pin_attempts 5
  @failed_pin_window_ms 60_000
  @default_purge_interval_ms 60 * 60 * 1_000
  @touch_interval_seconds 60
  @organ_label "Local transport organs"

  @type error_reason :: :invalid | :expired | :revoked | :rate_limited

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec create_grant(String.t(), Grant.role(), non_neg_integer() | :infinity | nil) ::
          {:ok, Grant.t(), String.t()} | {:error, term()}
  def create_grant(label, role, ttl), do: create_grant(__MODULE__, label, role, ttl)

  @doc false
  def create_grant(server, label, role, ttl) do
    GenServer.call(server, {:create_grant, label, role, ttl})
  end

  @spec verify(String.t()) :: {:ok, Grant.t()} | {:error, error_reason()}
  def verify(raw_token), do: verify(__MODULE__, raw_token)

  @doc false
  def verify(server, raw_token), do: GenServer.call(server, {:verify, raw_token})

  @spec revoke(String.t()) :: :ok
  def revoke(grant_id), do: revoke(__MODULE__, grant_id)

  @doc false
  def revoke(server, grant_id), do: GenServer.call(server, {:revoke, grant_id})

  @spec list() :: [Grant.t()]
  def list, do: list(__MODULE__)

  @doc false
  def list(server), do: GenServer.call(server, :list)

  @spec purge_expired() :: :ok
  def purge_expired, do: purge_expired(__MODULE__)

  @doc false
  def purge_expired(server), do: GenServer.call(server, :purge_expired)

  @spec create_pin(String.t(), Grant.role()) :: String.t() | {:error, term()}
  def create_pin(label, role), do: create_pin(label, role, @default_pin_ttl_seconds)

  @spec create_pin(String.t(), Grant.role(), non_neg_integer()) ::
          String.t() | {:error, term()}
  def create_pin(label, role, ttl), do: create_pin(__MODULE__, label, role, ttl)

  @doc false
  def create_pin(server, label, role, ttl) do
    GenServer.call(server, {:create_pin, label, role, ttl})
  end

  @spec redeem_pin(String.t(), non_neg_integer() | :infinity | nil) ::
          {:ok, Grant.t(), String.t()} | {:error, error_reason() | term()}
  def redeem_pin(pin, grant_ttl), do: redeem_pin(__MODULE__, pin, grant_ttl)

  @doc false
  def redeem_pin(server, pin, grant_ttl) do
    GenServer.call(server, {:redeem_pin, pin, grant_ttl})
  end

  @doc """
  Mint a single-use 6-digit physical-presence pairing PIN and announce it ONLY
  through Reachy Mini's physical speaker in the room (never returned to the
  browser or written to logs).

  Enforces a 30-second cooldown and replaces any prior unredeemed spoken PIN.
  """
  @spec request_spoken_pin(keyword()) ::
          {:ok, %{expires_in_seconds: pos_integer(), cooldown_seconds: pos_integer()}}
          | {:error, {:cooldown, pos_integer()}}
  def request_spoken_pin(opts \\ []), do: request_spoken_pin(__MODULE__, opts)

  @doc false
  def request_spoken_pin(server, opts) when is_list(opts) do
    GenServer.call(server, {:request_spoken_pin, opts})
  end

  @doc """
  Creates a fresh 24-hour administrator link for use from IEx.
  """
  @spec admin_link() :: String.t()
  def admin_link, do: admin_link(__MODULE__)

  @doc false
  def admin_link(server), do: GenServer.call(server, :admin_link)

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:oira, __MODULE__, []), opts)
    data_dir = Keyword.get(config, :data_dir, default_data_dir()) |> Path.expand()
    path = Path.join(data_dir, "grants.jsonl")

    File.mkdir_p!(data_dir)
    ensure_log!(path)

    table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
    replay!(table, path)

    state = %{
      table: table,
      path: path,
      purge_interval_ms: Keyword.get(config, :purge_interval_ms, @default_purge_interval_ms),
      spoken_pin_cooldown_seconds:
        Keyword.get(config, :spoken_pin_cooldown_seconds, @spoken_pin_cooldown_seconds),
      spoken_pin_cooldown_until_ms: nil,
      failed_pin_attempts: [],
      speak_fn: Keyword.get(config, :speak_fn)
    }

    state =
      if Keyword.get(config, :bootstrap, true) do
        bootstrap_admin(state)
      else
        state
      end

    state = consume_launcher_bootstrap_hash(state, config)

    state =
      if Keyword.get(config, :provision_transport, true) do
        provision_transport_grant(state)
      else
        state
      end

    schedule_purge(state.purge_interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:create_grant, label, role, ttl}, _from, state) do
    case validate_grant_input(label, role, ttl) do
      :ok ->
        {grant, raw_token, state} = create_grant!(state, label, role, ttl)
        {:reply, {:ok, grant, raw_token}, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:verify, raw_token}, _from, state) when is_binary(raw_token) do
    now = DateTime.utc_now()
    token_hash = hash(raw_token)

    case lookup_by_hash(state.table, token_hash) do
      nil ->
        {:reply, {:error, :invalid}, state}

      %Grant{revoked_at: revoked_at} when not is_nil(revoked_at) ->
        {:reply, {:error, :revoked}, state}

      %Grant{} = grant ->
        if Grant.expired?(grant, now) do
          {:reply, {:error, :expired}, state}
        else
          {grant, state} = maybe_touch(state, grant, now)
          {:reply, {:ok, grant}, state}
        end
    end
  end

  def handle_call({:verify, _raw_token}, _from, state) do
    {:reply, {:error, :invalid}, state}
  end

  def handle_call({:revoke, grant_id}, _from, state) do
    {:reply, :ok, revoke_grant(state, grant_id, DateTime.utc_now())}
  end

  def handle_call(:list, _from, state) do
    grants =
      state.table
      |> grants()
      |> Enum.sort_by(& &1.created_at, {:desc, DateTime})

    {:reply, grants, state}
  end

  def handle_call(:purge_expired, _from, state) do
    {:reply, :ok, purge_expired_grants(state, DateTime.utc_now())}
  end

  def handle_call({:create_pin, label, role, ttl}, _from, state) do
    case validate_pin_input(label, role, ttl) do
      :ok ->
        now = DateTime.utc_now()
        pin = unique_pin(state.table)
        pin_hash = hash(pin)

        record = %{
          label: label,
          role: role,
          created_at: now,
          expires_at: DateTime.add(now, ttl, :second)
        }

        true = :ets.insert(state.table, {{:pin_hash, pin_hash}, record})
        {:reply, pin, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:request_spoken_pin, opts}, _from, state) do
    now_mono = System.monotonic_time(:millisecond)
    cooldown_s = Keyword.get(opts, :cooldown_seconds, state.spoken_pin_cooldown_seconds)
    ttl = Keyword.get(opts, :ttl_seconds, @default_pin_ttl_seconds)
    lang = if Keyword.get(opts, :language) == "es", do: "es", else: "en"

    if is_integer(state.spoken_pin_cooldown_until_ms) and now_mono < state.spoken_pin_cooldown_until_ms do
      remaining_s = max(div(state.spoken_pin_cooldown_until_ms - now_mono + 999, 1_000), 1)
      {:reply, {:error, {:cooldown, remaining_s}}, state}
    else
      # At most one active spoken PIN at any time to prevent stacking valid codes
      delete_spoken_pins(state.table)

      now_utc = DateTime.utc_now()
      pin = unique_pin(state.table)
      pin_hash = hash(pin)

      record = %{
        label: "In-room pairing",
        role: :admin,
        source: :spoken_pin,
        created_at: now_utc,
        expires_at: DateTime.add(now_utc, ttl, :second)
      }

      true = :ets.insert(state.table, {{:pin_hash, pin_hash}, record})
      Logger.info("[Access] Spoken physical-presence pairing PIN announced in room (expires in #{ttl}s)")

      dispatch_spoken_pin(pin, lang, Keyword.get(opts, :speak_fn, state.speak_fn))

      next_state = %{
        state
        | spoken_pin_cooldown_until_ms: now_mono + cooldown_s * 1_000
      }

      {:reply, {:ok, %{expires_in_seconds: ttl, cooldown_seconds: cooldown_s}}, next_state}
    end
  end

  def handle_call({:redeem_pin, pin, grant_ttl}, _from, state) when is_binary(pin) do
    now_mono = System.monotonic_time(:millisecond)
    recent_failures = prune_failed_attempts(state.failed_pin_attempts, now_mono)

    if length(recent_failures) >= @max_failed_pin_attempts do
      {:reply, {:error, :rate_limited}, %{state | failed_pin_attempts: recent_failures}}
    else
      pin_hash = hash(String.trim(pin))

      case :ets.take(state.table, {:pin_hash, pin_hash}) do
        [] ->
          {:reply, {:error, :invalid}, %{state | failed_pin_attempts: [now_mono | recent_failures]}}

        [{{:pin_hash, ^pin_hash}, pin_record}] ->
          now = DateTime.utc_now()

          cond do
            DateTime.compare(now, pin_record.expires_at) in [:eq, :gt] ->
              {:reply, {:error, :expired}, %{state | failed_pin_attempts: [now_mono | recent_failures]}}

            true ->
              case validate_grant_input(pin_record.label, pin_record.role, grant_ttl) do
                :ok ->
                  {grant, raw_token, state} =
                    create_grant!(state, pin_record.label, pin_record.role, grant_ttl)

                  {:reply, {:ok, grant, raw_token}, %{state | failed_pin_attempts: []}}

                {:error, _reason} = error ->
                  {:reply, error, %{state | failed_pin_attempts: recent_failures}}
              end
          end
      end
    end
  end

  def handle_call({:redeem_pin, _pin, _grant_ttl}, _from, state) do
    now_mono = System.monotonic_time(:millisecond)
    recent_failures = prune_failed_attempts(state.failed_pin_attempts, now_mono)

    if length(recent_failures) >= @max_failed_pin_attempts do
      {:reply, {:error, :rate_limited}, %{state | failed_pin_attempts: recent_failures}}
    else
      {:reply, {:error, :invalid}, %{state | failed_pin_attempts: [now_mono | recent_failures]}}
    end
  end

  def handle_call(:admin_link, _from, state) do
    {_grant, raw_token, state} =
      create_grant!(state, "Console administrator", :admin, @admin_ttl_seconds)

    link = share_link(raw_token)
    log_admin_link(link)
    {:reply, link, state}
  end

  @impl true
  def handle_info(:purge_expired, state) do
    state = purge_expired_grants(state, DateTime.utc_now())
    schedule_purge(state.purge_interval_ms)
    {:noreply, state}
  end

  defp bootstrap_admin(state) do
    now = DateTime.utc_now()

    if Enum.any?(grants(state.table), &(&1.role == :admin and Grant.live?(&1, now))) do
      state
    else
      {_grant, raw_token, state} =
        create_grant!(state, "Boot administrator", :admin, @admin_ttl_seconds)

      raw_token
      |> share_link()
      |> log_admin_link()

      state
    end
  end

  defp provision_transport_grant(state) do
    now = DateTime.utc_now()

    state =
      state.table
      |> grants()
      |> Enum.filter(&(&1.label == @organ_label and Grant.live?(&1, now)))
      |> Enum.reduce(state, fn grant, acc -> revoke_grant(acc, grant.id, now) end)

    {_grant, raw_token, state} =
      create_grant!(state, @organ_label, :controller, @organ_ttl_seconds)

    put_transport_token(raw_token)
    state
  end

  defp create_grant!(state, label, role, ttl) do
    now = DateTime.utc_now()
    raw_token = random_token()

    grant = %Grant{
      id: "gr_" <> random_id(),
      token_hash: hash(raw_token),
      label: label,
      role: role,
      created_at: now,
      expires_at: expires_at(now, ttl),
      revoked_at: nil,
      last_used_at: nil
    }

    append_event!(state.path, create_event(grant))
    put_grant(state.table, grant)
    {grant, raw_token, state}
  end

  defp consume_launcher_bootstrap_hash(state, config) do
    hash_file =
      Keyword.get(config, :bootstrap_hash_file) ||
        System.get_env("OIRA_BOOTSTRAP_HASH_FILE")

    with true <- is_binary(hash_file) and hash_file != "",
         true <- File.regular?(hash_file),
         {:ok, raw} <- File.read(hash_file),
         hex = String.trim(raw),
         true <- Regex.match?(~r/^[0-9a-fA-F]{64}$/, hex),
         {:ok, token_hash} <- Base.decode16(hex, case: :mixed) do
      _ = File.rm(hash_file)
      now = DateTime.utc_now()

      grant = %Grant{
        id: "gr_" <> random_id(),
        token_hash: token_hash,
        label: "Reachy Mini Launcher",
        role: :admin,
        created_at: now,
        expires_at: expires_at(now, @admin_ttl_seconds),
        revoked_at: nil,
        last_used_at: nil
      }

      append_event!(state.path, create_event(grant))
      put_grant(state.table, grant)
      Logger.info("[Access] Registered single-use Launcher bootstrap admin grant #{grant.id}")
      state
    else
      _ ->
        if is_binary(hash_file) and File.regular?(hash_file), do: _ = File.rm(hash_file)
        state
    end
  end

  defp revoke_grant(state, grant_id, now) when is_binary(grant_id) do
    case lookup_by_id(state.table, grant_id) do
      %Grant{revoked_at: nil} = grant ->
        revoked = %{grant | revoked_at: now}

        append_event!(state.path, %{
          "event" => "revoke",
          "grant_id" => grant.id,
          "revoked_at" => DateTime.to_iso8601(now)
        })

        put_grant(state.table, revoked)
        :ok = Phoenix.PubSub.broadcast(Oira.PubSub, "access:revoked", {:revoked, grant.id})

        socket_topic = "access_socket:#{grant.id}"

        :ok =
          Phoenix.PubSub.broadcast(
            Oira.PubSub,
            socket_topic,
            %Phoenix.Socket.Broadcast{topic: socket_topic, event: "disconnect", payload: %{}}
          )

        state

      %Grant{} ->
        state

      nil ->
        state
    end
  end

  defp revoke_grant(state, _grant_id, _now), do: state

  defp maybe_touch(state, grant, now) do
    should_touch =
      is_nil(grant.last_used_at) or
        DateTime.diff(now, grant.last_used_at, :second) >= @touch_interval_seconds

    if should_touch do
      touched = %{grant | last_used_at: now}

      append_event!(state.path, %{
        "event" => "touch",
        "grant_id" => grant.id,
        "last_used_at" => DateTime.to_iso8601(now)
      })

      put_grant(state.table, touched)
      {touched, state}
    else
      {grant, state}
    end
  end

  defp purge_expired_grants(state, now) do
    Enum.each(grants(state.table), fn grant ->
      if Grant.expired?(grant, now), do: delete_grant(state.table, grant)
    end)

    state.table
    |> :ets.match_object({{:pin_hash, :_}, :_})
    |> Enum.each(fn {{:pin_hash, pin_hash}, pin_record} ->
      if DateTime.compare(now, pin_record.expires_at) in [:eq, :gt] do
        true = :ets.delete(state.table, {:pin_hash, pin_hash})
      end
    end)

    compact_log!(state.path, grants(state.table))
    state
  end

  defp validate_grant_input(label, role, ttl) do
    cond do
      not is_binary(label) or String.trim(label) == "" -> {:error, :invalid_label}
      role not in Grant.roles() -> {:error, :invalid_role}
      is_integer(ttl) and ttl >= 0 -> :ok
      role == :admin and ttl in [nil, :infinity] -> :ok
      ttl in [nil, :infinity] -> {:error, :expiration_required}
      true -> {:error, :invalid_ttl}
    end
  end

  defp validate_pin_input(label, role, ttl) do
    cond do
      not is_binary(label) or String.trim(label) == "" -> {:error, :invalid_label}
      role not in Grant.roles() -> {:error, :invalid_role}
      not is_integer(ttl) or ttl < 0 -> {:error, :invalid_ttl}
      true -> :ok
    end
  end

  defp expires_at(_now, ttl) when ttl in [nil, :infinity], do: nil
  defp expires_at(now, ttl), do: DateTime.add(now, ttl, :second)

  defp put_grant(table, grant) do
    true =
      :ets.insert(table, [
        {{:grant_id, grant.id}, grant},
        {{:token_hash, grant.token_hash}, grant.id}
      ])

    :ok
  end

  defp delete_grant(table, grant) do
    true = :ets.delete(table, {:grant_id, grant.id})
    true = :ets.delete(table, {:token_hash, grant.token_hash})
    :ok
  end

  defp lookup_by_id(table, grant_id) do
    case :ets.lookup(table, {:grant_id, grant_id}) do
      [{{:grant_id, ^grant_id}, grant}] -> grant
      [] -> nil
    end
  end

  defp lookup_by_hash(table, token_hash) do
    case :ets.lookup(table, {:token_hash, token_hash}) do
      [{{:token_hash, ^token_hash}, grant_id}] -> lookup_by_id(table, grant_id)
      [] -> nil
    end
  end

  defp grants(table) do
    table
    |> :ets.match_object({{:grant_id, :_}, :_})
    |> Enum.map(fn {{:grant_id, _id}, grant} -> grant end)
  end

  defp ensure_log!(path) do
    unless File.exists?(path), do: File.write!(path, "")
  end

  defp replay!(table, path) do
    path
    |> File.stream!(:line)
    |> Enum.each(fn line ->
      case String.trim(line) do
        "" -> :ok
        json -> json |> Jason.decode!() |> replay_event!(table)
      end
    end)
  end

  defp replay_event!(%{"event" => "create", "grant" => encoded}, table) do
    put_grant(table, decode_grant!(encoded))
  end

  defp replay_event!(
         %{
           "event" => "revoke",
           "grant_id" => grant_id,
           "revoked_at" => revoked_at
         },
         table
       ) do
    grant = fetch_grant!(table, grant_id)
    put_grant(table, %{grant | revoked_at: decode_datetime!(revoked_at)})
  end

  defp replay_event!(
         %{
           "event" => "touch",
           "grant_id" => grant_id,
           "last_used_at" => last_used_at
         },
         table
       ) do
    grant = fetch_grant!(table, grant_id)
    put_grant(table, %{grant | last_used_at: decode_datetime!(last_used_at)})
  end

  defp replay_event!(event, _table) do
    raise ArgumentError, "unknown access event: #{inspect(event)}"
  end

  defp fetch_grant!(table, grant_id) do
    case lookup_by_id(table, grant_id) do
      nil -> raise ArgumentError, "access event references unknown grant #{inspect(grant_id)}"
      grant -> grant
    end
  end

  defp create_event(grant) do
    %{"event" => "create", "grant" => encode_grant(grant)}
  end

  defp encode_grant(grant) do
    %{
      "id" => grant.id,
      "token_hash" => Base.url_encode64(grant.token_hash, padding: false),
      "label" => grant.label,
      "role" => Atom.to_string(grant.role),
      "created_at" => DateTime.to_iso8601(grant.created_at),
      "expires_at" => encode_datetime(grant.expires_at),
      "revoked_at" => encode_datetime(grant.revoked_at),
      "last_used_at" => encode_datetime(grant.last_used_at)
    }
  end

  defp decode_grant!(encoded) do
    %Grant{
      id: Map.fetch!(encoded, "id"),
      token_hash: encoded |> Map.fetch!("token_hash") |> Base.url_decode64!(padding: false),
      label: Map.fetch!(encoded, "label"),
      role: encoded |> Map.fetch!("role") |> decode_role!(),
      created_at: encoded |> Map.fetch!("created_at") |> decode_datetime!(),
      expires_at: encoded |> Map.get("expires_at") |> decode_datetime(),
      revoked_at: encoded |> Map.get("revoked_at") |> decode_datetime(),
      last_used_at: encoded |> Map.get("last_used_at") |> decode_datetime()
    }
  end

  defp decode_role!("admin"), do: :admin
  defp decode_role!("controller"), do: :controller
  defp decode_role!("viewer"), do: :viewer
  defp decode_role!(role), do: raise(ArgumentError, "unknown access role: #{inspect(role)}")

  defp encode_datetime(nil), do: nil
  defp encode_datetime(datetime), do: DateTime.to_iso8601(datetime)

  defp decode_datetime(nil), do: nil
  defp decode_datetime(value), do: decode_datetime!(value)

  defp decode_datetime!(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, reason} -> raise ArgumentError, "invalid access datetime: #{inspect(reason)}"
    end
  end

  defp append_event!(path, event) do
    File.write!(path, Jason.encode!(event) <> "\n", [:append])
  end

  defp compact_log!(path, current_grants) do
    temporary = path <> ".tmp"

    contents =
      current_grants
      |> Enum.sort_by(& &1.created_at, DateTime)
      |> Enum.map_join("", fn grant -> Jason.encode!(create_event(grant)) <> "\n" end)

    File.write!(temporary, contents)
    File.rename!(temporary, path)
  end

  defp delete_spoken_pins(table) do
    table
    |> :ets.match_object({{:pin_hash, :_}, :_})
    |> Enum.each(fn
      {{:pin_hash, pin_hash}, %{source: :spoken_pin}} -> :ets.delete(table, {:pin_hash, pin_hash})
      _ -> :ok
    end)
  end

  defp prune_failed_attempts(attempts, now_mono) do
    Enum.filter(attempts, fn ts -> now_mono - ts < @failed_pin_window_ms end)
  end

  defp dispatch_spoken_pin(pin, lang, speak_fn) when is_function(speak_fn, 2) do
    speak_fn.(pin, lang)
    :ok
  end

  defp dispatch_spoken_pin(pin, lang, _speak_fn) do
    fun = fn -> SpokenPin.announce(pin, language: lang) end

    if Process.whereis(Oira.IOTasks) do
      Task.Supervisor.start_child(Oira.IOTasks, fun)
    else
      Task.start(fun)
    end

    :ok
  end

  defp unique_pin(table) do
    pin =
      :crypto.strong_rand_bytes(4)
      |> :binary.decode_unsigned()
      |> rem(1_000_000)
      |> Integer.to_string()
      |> String.pad_leading(6, "0")

    if :ets.member(table, {:pin_hash, hash(pin)}), do: unique_pin(table), else: pin
  end

  defp random_token do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp random_id do
    12
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp hash(value), do: :crypto.hash(:sha256, value)

  defp share_link(raw_token) do
    url_config = Application.get_env(:oira, Oira.Bridge.Endpoint, [])[:url] || []
    host = Keyword.get(url_config, :host, "localhost")
    port = Keyword.get(url_config, :port)
    authority = if port in [nil, 443], do: host, else: "#{host}:#{port}"
    "https://#{authority}/access/link/#{raw_token}"
  end

  defp log_admin_link(link) do
    Logger.info("[Access] Admin link: #{link} (expires 24h)")
  end

  defp put_transport_token(raw_token) do
    transport_cfg = Application.get_env(:oira, :transport_auth, [])
    transport = transport_cfg |> Keyword.get(:transport, []) |> Keyword.put(:token, raw_token)

    Application.put_env(:oira, :transport_auth, Keyword.put(transport_cfg, :transport, transport))
    System.put_env("OIRA_TRANSPORT_TOKEN", raw_token)
  end

  defp schedule_purge(interval_ms) when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :purge_expired, interval_ms)
  end

  defp schedule_purge(_interval_ms), do: :ok

  defp default_data_dir do
    :oira
    |> :code.priv_dir()
    |> to_string()
    |> Path.join("access")
  end
end
