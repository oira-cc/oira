defmodule Oira.Companion.HFAuth do
  @moduledoc """
  Native Elixir/OTP Hugging Face authentication manager supporting:

  1. **1-Click RFC 8628 Device Code OAuth** (zero redirect URI setup — works on
     every LAN IP, Tailscale address, phone, and Mac just like `hf auth login`
     and Pollen Robotics' official app, with automatic `refresh_token` renewal).
  2. **OAuth 2.0 + PKCE (`S256`)** redirect flow when `OIRA_HF_OAUTH_CLIENT_ID`
     is configured.
  3. **Direct Hugging Face Access Token (`hf_...`)** fallback validated live
     against `https://huggingface.co/api/whoami-v2`.

  ## Coexistence & Security Guarantees
  - Stored owner-only (`0600`) at `Path.join(Oira.Storage.memory_dir(), "hf_oauth.json")`,
    completely isolated from Pollen Robotics' stock daemon credentials.
  - Raw access tokens, refresh tokens, and `device_code` secrets are NEVER
    emitted in `status/0`, logs, LiveView assigns, or PubSub broadcasts.
  """

  use GenServer
  require Logger

  alias Oira.Storage
  alias Phoenix.PubSub

  @topic "companion:hf_auth"
  @hf_authorize_url "https://huggingface.co/oauth/authorize"
  @hf_device_url "https://huggingface.co/oauth/device"
  @hf_token_url "https://huggingface.co/oauth/token"
  @hf_whoami_url "https://huggingface.co/api/whoami-v2"
  @device_grant_type "urn:ietf:params:oauth:grant-type:device_code"
  # Official first-party Hugging Face public Device OAuth client ID (same as `huggingface_hub` CLI)
  @default_device_client_id "26be6b09-91c5-47da-9861-d2d2bb7a7e36"
  # Public PKCE OAuth 2.0 client ID for Oira Live (no client secret; redirects back to reachy-mini.local:6767 / localhost:6767)
  @default_oauth_client_id "67cbe1f7-e4e8-4a52-b3a3-4f2ebfb0dbc4"
  @default_scopes "openid profile read-repos inference-api"
  @pending_ttl_seconds 600
  @refresh_margin_seconds 300

  defstruct [
    :path,
    :token,
    :refresh_token,
    :expires_at,
    :username,
    :fullname,
    :avatar_url,
    :source,
    :updated_at,
    device_session: nil,
    pending_oauth: %{},
    allow_env: true,
    http_get: nil,
    http_post: nil
  ]

  # ===========================================================================
  # Public API
  # ===========================================================================

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Return safe redacted Hugging Face authentication status (including any pending device-login UI info)."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil ->
        %{
          authenticated: false,
          username: nil,
          fullname: nil,
          avatar_url: nil,
          source: :none,
          oauth_configured: oauth_client_id() != nil,
          token_preview: nil,
          updated_at: nil,
          device_login: nil
        }

      pid ->
        GenServer.call(pid, :status)
    end
  end

  @doc "Return true when a valid Hugging Face token is available."
  @spec authenticated?(GenServer.server()) :: boolean()
  def authenticated?(server \\ __MODULE__) do
    is_binary(get_token(server))
  end

  @doc "Return the active Hugging Face bearer token for internal callers (auto-refreshing near expiry), or `nil`."
  @spec get_token(GenServer.server()) :: String.t() | nil
  def get_token(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> env_token()
      pid -> GenServer.call(pid, :get_token, 12_000)
    end
  end

  @doc """
  Start a 1-click **RFC 8628 Device Code OAuth** browser sign-in with Hugging Face.

  Works on any LAN IP, Tailscale address, or hostname with zero redirect-URI
  configuration. Returns a short `user_code` and `verification_uri_complete`
  to open in the browser while Oira polls Hugging Face non-blockingly in the
  background and broadcasts `{:hf_auth_updated, status}` the moment the user
  approves!
  """
  @spec start_device_login(keyword(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def start_device_login(opts \\ [], server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> {:error, :hf_auth_not_running}
      pid -> GenServer.call(pid, {:start_device_login, opts}, 15_000)
    end
  end

  @doc "Cancel any in-progress Hugging Face Device Code sign-in."
  @spec cancel_device_login(GenServer.server()) :: :ok
  def cancel_device_login(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.call(pid, :cancel_device_login)
    end
  end

  @doc "Validate a Hugging Face access token via `whoami-v2` and persist it `0600`."
  @spec save_token(String.t(), keyword(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def save_token(raw_token, opts \\ [], server \\ __MODULE__) when is_binary(raw_token) do
    trimmed = String.trim(raw_token)

    cond do
      trimmed == "" ->
        {:error, :empty_token}

      byte_size(trimmed) < 8 ->
        {:error, :invalid_token_format}

      true ->
        case GenServer.whereis(server) do
          nil -> {:error, :hf_auth_not_running}
          pid -> GenServer.call(pid, {:save_token, trimmed, opts}, 15_000)
        end
    end
  end

  @doc """
  Create a single-use OAuth 2.0 + PKCE (`S256`) authorization URL for Hugging Face.

  Requires `OIRA_HF_OAUTH_CLIENT_ID` (or `:client_id` option / app config).
  """
  @spec create_oauth_session(String.t(), keyword(), GenServer.server()) ::
          {:ok, %{authorize_url: String.t(), state: String.t()}} | {:error, term()}
  def create_oauth_session(redirect_uri, opts \\ [], server \\ __MODULE__)
      when is_binary(redirect_uri) do
    case GenServer.whereis(server) do
      nil -> {:error, :hf_auth_not_running}
      pid -> GenServer.call(pid, {:create_oauth_session, redirect_uri, opts})
    end
  end

  @doc "Exchange a Hugging Face OAuth authorization code + PKCE state for an access token."
  @spec exchange_code(String.t(), String.t(), keyword(), GenServer.server()) ::
          {:ok, map()} | {:error, term()}
  def exchange_code(code, oauth_state, opts \\ [], server \\ __MODULE__)
      when is_binary(code) and is_binary(oauth_state) do
    case GenServer.whereis(server) do
      nil -> {:error, :hf_auth_not_running}
      pid -> GenServer.call(pid, {:exchange_code, code, oauth_state, opts}, 15_000)
    end
  end

  @doc "Sign out of Hugging Face and delete the local `0600` credential file."
  @spec sign_out(GenServer.server()) :: :ok
  def sign_out(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil -> :ok
      pid -> GenServer.call(pid, :sign_out)
    end
  end

  @doc "Compute an RFC 7636 `S256` PKCE code challenge from a verifier."
  @spec pkce_challenge(String.t()) :: String.t()
  def pkce_challenge(verifier) when is_binary(verifier) do
    :crypto.hash(:sha256, verifier)
    |> Base.url_encode64(padding: false)
  end

  @doc "Return the configured Hugging Face redirect OAuth Client ID (defaults to Oira's public PKCE client)."
  @spec oauth_client_id(keyword()) :: String.t() | nil
  def oauth_client_id(opts \\ []) do
    raw =
      if Keyword.has_key?(opts, :client_id) do
        Keyword.get(opts, :client_id)
      else
        (Application.get_env(:oira, __MODULE__, []) |> Keyword.get(:client_id)) ||
          System.get_env("OIRA_HF_OAUTH_CLIENT_ID") ||
          @default_oauth_client_id
      end

    case raw do
      s when is_binary(s) ->
        trimmed = String.trim(s)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  @doc "Return the registered OAuth 2.0 callback URI for this Reachy Mini or localhost."
  @spec default_redirect_uri(String.t() | nil) :: String.t()
  def default_redirect_uri(host \\ nil) do
    port = System.get_env("PORT") || "6767"
    callback_host = if host in ["localhost", "127.0.0.1"], do: "localhost", else: "reachy-mini.local"
    "http://#{callback_host}:#{port}/api/hf-auth/oauth/callback"
  end

  @doc "Return the RFC 8628 Device Code OAuth Client ID."
  @spec device_client_id(keyword()) :: String.t()
  def device_client_id(opts \\ []) do
    raw =
      Keyword.get(opts, :device_client_id) ||
        Application.get_env(:oira, __MODULE__, []) |> Keyword.get(:device_client_id) ||
        System.get_env("OIRA_HF_DEVICE_CLIENT_ID") ||
        @default_device_client_id

    String.trim(to_string(raw))
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    data_dir =
      opts
      |> Keyword.get(:data_dir, Storage.memory_dir())
      |> Path.expand()

    File.mkdir_p!(data_dir)
    path = Path.join(data_dir, "hf_oauth.json")

    state = %__MODULE__{
      path: path,
      allow_env: Keyword.get(opts, :allow_env, true),
      http_get: Keyword.get(opts, :http_get, &default_http_get/2),
      http_post: Keyword.get(opts, :http_post, &default_http_post/3)
    }

    state =
      case load_stored(path) do
        {:ok, stored} ->
          %{
            state
            | token: stored.token,
              refresh_token: stored.refresh_token,
              expires_at: stored.expires_at,
              username: stored.username,
              fullname: stored.fullname,
              avatar_url: stored.avatar_url,
              source: normalize_source(stored.source),
              updated_at: stored.updated_at
          }

        :none ->
          state
      end

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, public_status(state), state}
  end

  def handle_call(:get_token, _from, state) do
    {token, new_state} = resolve_usable_token(state)
    {:reply, token, new_state}
  end

  def handle_call({:start_device_login, opts}, _from, state) do
    state = cancel_existing_device_timer(state)
    http_post = Keyword.get(opts, :http_post, state.http_post)
    client_id = device_client_id(opts)
    scopes = Keyword.get(opts, :scopes, @default_scopes)

    form = %{
      "client_id" => client_id,
      "scope" => scopes
    }

    case http_post.(@hf_device_url, [{"accept", "application/json"}], {:form, form}) do
      {:ok, status, %{"device_code" => device_code, "user_code" => user_code, "verification_uri" => uri} = body}
      when status in 200..299 and is_binary(device_code) and is_binary(user_code) ->
        interval = parse_positive_int(body["interval"], 5)
        expires_in = parse_positive_int(body["expires_in"], 300)
        session_id = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)

        complete_uri =
          case body["verification_uri_complete"] do
            u when is_binary(u) and u != "" -> u
            _ -> "#{uri}?user_code=#{URI.encode_www_form(user_code)}"
          end

        poll_ms = Keyword.get(opts, :poll_interval_ms, interval * 1_000)

        timer_ref =
          if Keyword.get(opts, :auto_poll, true) do
            Process.send_after(self(), {:poll_device_login, session_id}, poll_ms)
          end

        session = %{
          session_id: session_id,
          status: :pending,
          device_code: device_code,
          user_code: user_code,
          verification_uri: uri,
          verification_uri_complete: complete_uri,
          client_id: client_id,
          interval_ms: poll_ms,
          expires_mono: System.monotonic_time(:second) + expires_in,
          expires_in: expires_in,
          timer_ref: timer_ref,
          error: nil
        }

        new_state = %{state | device_session: session}
        Logger.info("[Companion.HFAuth] Started Hugging Face Device OAuth (user_code=#{user_code})")
        broadcast(new_state)
        {:reply, {:ok, public_device_session(session)}, new_state}

      {:ok, status, _body} ->
        {:reply, {:error, {:device_oauth_http_error, status}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:cancel_device_login, _from, state) do
    new_state = state |> cancel_existing_device_timer() |> Map.put(:device_session, nil)
    broadcast(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:save_token, raw_token, opts}, _from, state) do
    http_get = Keyword.get(opts, :http_get, state.http_get)

    case fetch_whoami(raw_token, http_get) do
      {:ok, profile} ->
        now = DateTime.utc_now() |> DateTime.to_iso8601()

        record = %{
          token: raw_token,
          refresh_token: nil,
          expires_at: nil,
          username: profile.username,
          fullname: profile.fullname,
          avatar_url: profile.avatar_url,
          source: "token",
          updated_at: now
        }

        case persist_stored(state.path, record) do
          :ok ->
            new_state =
              state
              |> cancel_existing_device_timer()
              |> Map.put(:device_session, nil)
              |> apply_record(record)

            Logger.info("[Companion.HFAuth] Signed in to Hugging Face as @#{profile.username} (token)")
            broadcast(new_state)
            {:reply, {:ok, public_status(new_state)}, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:create_oauth_session, redirect_uri, opts}, _from, state) do
    case oauth_client_id(opts) do
      nil ->
        {:reply, {:error, :oauth_client_id_not_configured}, state}

      client_id ->
        verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        challenge = pkce_challenge(verifier)
        oauth_state = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
        scopes = Keyword.get(opts, :scopes, @default_scopes)

        query =
          URI.encode_query(%{
            "client_id" => client_id,
            "redirect_uri" => redirect_uri,
            "response_type" => "code",
            "scope" => scopes,
            "state" => oauth_state,
            "code_challenge" => challenge,
            "code_challenge_method" => "S256"
          })

        authorize_url = "#{@hf_authorize_url}?#{query}"
        expires_at = System.monotonic_time(:second) + @pending_ttl_seconds

        pending =
          state.pending_oauth
          |> prune_pending()
          |> Map.put(oauth_state, %{
            verifier: verifier,
            redirect_uri: redirect_uri,
            client_id: client_id,
            return_url: sanitize_return_url(Keyword.get(opts, :return_url)),
            expires_at: expires_at
          })

        {:reply, {:ok, %{authorize_url: authorize_url, state: oauth_state}},
         %{state | pending_oauth: pending}}
    end
  end

  def handle_call({:exchange_code, code, oauth_state, opts}, _from, state) do
    pending = prune_pending(state.pending_oauth)

    case Map.pop(pending, oauth_state) do
      {nil, cleaned} ->
        {:reply, {:error, :invalid_or_expired_state}, %{state | pending_oauth: cleaned}}

      {session, remaining} ->
        http_post = Keyword.get(opts, :http_post, state.http_post)
        http_get = Keyword.get(opts, :http_get, state.http_get)

        form = %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => session.redirect_uri,
          "client_id" => session.client_id,
          "code_verifier" => session.verifier
        }

        with {:ok, %{"access_token" => access_token} = token_body}
             when is_binary(access_token) and access_token != "" <-
               exchange_oauth_token(form, http_post),
             {:ok, profile} <- fetch_whoami(access_token, http_get) do
          now = DateTime.utc_now() |> DateTime.to_iso8601()

          record = %{
            token: access_token,
            refresh_token: token_body["refresh_token"],
            expires_at: compute_expires_at(token_body["expires_in"]),
            username: profile.username,
            fullname: profile.fullname,
            avatar_url: profile.avatar_url,
            source: "oauth",
            updated_at: now
          }

          case persist_stored(state.path, record) do
            :ok ->
              new_state =
                state
                |> cancel_existing_device_timer()
                |> Map.put(:device_session, nil)
                |> Map.put(:pending_oauth, remaining)
                |> apply_record(record)

              Logger.info("[Companion.HFAuth] Signed in to Hugging Face as @#{profile.username} (oauth)")
              broadcast(new_state)
              {:reply, {:ok, Map.put(public_status(new_state), :return_url, session[:return_url])}, new_state}

            {:error, reason} ->
              {:reply, {:error, reason}, %{state | pending_oauth: remaining}}
          end
        else
          {:error, reason} ->
            {:reply, {:error, reason}, %{state | pending_oauth: remaining}}

          _ ->
            {:reply, {:error, :oauth_exchange_failed}, %{state | pending_oauth: remaining}}
        end
    end
  end

  def handle_call(:sign_out, _from, state) do
    File.rm(state.path)

    new_state =
      state
      |> cancel_existing_device_timer()
      |> Map.merge(%{
        token: nil,
        refresh_token: nil,
        expires_at: nil,
        username: nil,
        fullname: nil,
        avatar_url: nil,
        source: nil,
        updated_at: nil,
        device_session: nil
      })

    Logger.info("[Companion.HFAuth] Signed out of Hugging Face")
    broadcast(new_state)
    {:reply, :ok, new_state}
  end

  # ===========================================================================
  # Async Device Code Polling (Non-Blocking OTP Pattern)
  # ===========================================================================

  @impl true
  def handle_info({:poll_device_login, sid}, %{device_session: %{session_id: sid, status: :pending} = sess} = state) do
    if System.monotonic_time(:second) >= sess.expires_mono do
      expired = %{sess | status: :expired, timer_ref: nil, error: "Sign-in code expired. Click Sign in again."}
      new_state = %{state | device_session: expired}
      broadcast(new_state)
      {:noreply, new_state}
    else
      parent = self()
      http_post = state.http_post
      http_get = state.http_get

      spawn_io(fn ->
        result = poll_device_once(sess, http_post, http_get)
        send(parent, {:device_poll_result, sid, result})
      end)

      {:noreply, %{state | device_session: %{sess | timer_ref: nil}}}
    end
  end

  def handle_info({:device_poll_result, sid, result}, %{device_session: %{session_id: sid, status: :pending} = sess} = state) do
    case result do
      {:authorized, token_body, profile} ->
        now = DateTime.utc_now() |> DateTime.to_iso8601()

        record = %{
          token: token_body["access_token"],
          refresh_token: token_body["refresh_token"],
          expires_at: compute_expires_at(token_body["expires_in"]),
          username: profile.username,
          fullname: profile.fullname,
          avatar_url: profile.avatar_url,
          source: "device_oauth",
          updated_at: now
        }

        case persist_stored(state.path, record) do
          :ok ->
            new_state =
              state
              |> Map.put(:device_session, nil)
              |> apply_record(record)

            Logger.info("[Companion.HFAuth] Signed in to Hugging Face as @#{profile.username} (device_oauth)")
            broadcast(new_state)
            {:noreply, new_state}

          {:error, reason} ->
            failed = %{sess | status: :error, error: "Could not save credentials: #{inspect(reason)}"}
            new_state = %{state | device_session: failed}
            broadcast(new_state)
            {:noreply, new_state}
        end

      :pending ->
        ref = Process.send_after(self(), {:poll_device_login, sid}, sess.interval_ms)
        {:noreply, %{state | device_session: %{sess | timer_ref: ref}}}

      :slow_down ->
        next_ms = sess.interval_ms + 5_000
        ref = Process.send_after(self(), {:poll_device_login, sid}, next_ms)
        {:noreply, %{state | device_session: %{sess | interval_ms: next_ms, timer_ref: ref}}}

      :expired ->
        expired = %{sess | status: :expired, error: "Sign-in code expired. Click Sign in again."}
        new_state = %{state | device_session: expired}
        broadcast(new_state)
        {:noreply, new_state}

      :denied ->
        denied = %{sess | status: :error, error: "Authorization was denied on Hugging Face."}
        new_state = %{state | device_session: denied}
        broadcast(new_state)
        {:noreply, new_state}

      {:error, reason} ->
        Logger.warning("[Companion.HFAuth] Device OAuth failed: #{inspect(reason)}")
        failed = %{sess | status: :error, error: "Hugging Face sign-in error. Please try again."}
        new_state = %{state | device_session: failed}
        broadcast(new_state)
        {:noreply, new_state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ===========================================================================
  # HTTP, Token Refresh & Persistence Helpers
  # ===========================================================================

  defp poll_device_once(sess, http_post, http_get) do
    form = %{
      "grant_type" => @device_grant_type,
      "device_code" => sess.device_code,
      "client_id" => sess.client_id
    }

    case http_post.(@hf_token_url, [{"accept", "application/json"}], {:form, form}) do
      {:ok, status, %{"access_token" => access_token} = body}
      when status in 200..299 and is_binary(access_token) and access_token != "" ->
        case fetch_whoami(access_token, http_get) do
          {:ok, profile} -> {:authorized, body, profile}
          {:error, reason} -> {:error, reason}
        end

      {:ok, _status, %{"error" => "authorization_pending"}} ->
        :pending

      {:ok, _status, %{"error" => "slow_down"}} ->
        :slow_down

      {:ok, _status, %{"error" => "expired_token"}} ->
        :expired

      {:ok, _status, %{"error" => "access_denied"}} ->
        :denied

      {:ok, status, _body} when status >= 500 ->
        :pending

      {:ok, status, body} ->
        {:error, {:oauth_device_error, status, body}}

      {:error, _transient} ->
        :pending
    end
  end

  defp resolve_usable_token(state) do
    now = System.os_time(:second)
    needs_refresh = is_integer(state.expires_at) and state.expires_at <= now + @refresh_margin_seconds

    cond do
      is_binary(state.token) and state.token != "" and needs_refresh and is_binary(state.refresh_token) ->
        refresh_stored_token(state)

      is_binary(state.token) and state.token != "" ->
        if is_integer(state.expires_at) and state.expires_at <= now do
          {nil, state}
        else
          {state.token, state}
        end

      state.allow_env ->
        {env_token(), state}

      true ->
        {nil, state}
    end
  end

  defp refresh_stored_token(state) do
    form = %{
      "grant_type" => "refresh_token",
      "refresh_token" => state.refresh_token,
      "client_id" => device_client_id()
    }

    case exchange_oauth_token(form, state.http_post) do
      {:ok, %{"access_token" => access_token} = body} when is_binary(access_token) and access_token != "" ->
        now_iso = DateTime.utc_now() |> DateTime.to_iso8601()

        record = %{
          token: access_token,
          refresh_token: body["refresh_token"] || state.refresh_token,
          expires_at: compute_expires_at(body["expires_in"]),
          username: state.username,
          fullname: state.fullname,
          avatar_url: state.avatar_url,
          source: to_string(state.source || :device_oauth),
          updated_at: now_iso
        }

        _ = persist_stored(state.path, record)
        new_state = apply_record(state, record)
        {access_token, new_state}

      _ ->
        # Fall back to existing token if not yet expired
        if is_integer(state.expires_at) and state.expires_at > System.os_time(:second) do
          {state.token, state}
        else
          {nil, state}
        end
    end
  end

  defp fetch_whoami(token, http_get) do
    headers = [{"authorization", "Bearer #{token}"}]

    case http_get.(@hf_whoami_url, headers) do
      {:ok, 200, %{"name" => name} = body} when is_binary(name) and name != "" ->
        {:ok,
         %{
           username: name,
           fullname: body["fullname"] || name,
           avatar_url: body["avatarUrl"]
         }}

      {:ok, status, _body} when status in [401, 403] ->
        {:error, :unauthorized}

      {:ok, status, _body} ->
        {:error, {:http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp exchange_oauth_token(form, http_post) do
    headers = [{"accept", "application/json"}]

    case http_post.(@hf_token_url, headers, {:form, form}) do
      {:ok, status, body} when status in 200..299 and is_map(body) ->
        {:ok, body}

      {:ok, status, _body} ->
        {:error, {:oauth_http_error, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp default_http_get(url, headers) do
    case Req.get(url, headers: headers, receive_timeout: 8_000, retry: false) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, reason}
    end
  end

  defp default_http_post(url, headers, {:form, form}) do
    case Req.post(url, headers: headers, form: form, receive_timeout: 10_000, retry: false) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      {:error, reason} -> {:error, reason}
    end
  end

  defp spawn_io(fun) do
    if Process.whereis(Oira.IOTasks) do
      Task.Supervisor.start_child(Oira.IOTasks, fun)
    else
      Task.start(fun)
    end
  end

  defp cancel_existing_device_timer(%{device_session: %{timer_ref: ref}} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | device_session: %{state.device_session | timer_ref: nil}}
  end

  defp cancel_existing_device_timer(state), do: state

  defp persist_stored(path, record) do
    tmp = path <> ".tmp"
    payload = Jason.encode!(record, pretty: true)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, payload),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path) do
      :ok
    end
  end

  defp load_stored(path) do
    with true <- File.regular?(path),
         {:ok, raw} <- File.read(path),
         {:ok, %{"token" => token} = decoded} when is_binary(token) and token != "" <-
           Jason.decode(raw) do
      {:ok,
       %{
         token: token,
         refresh_token: decoded["refresh_token"],
         expires_at: decoded["expires_at"],
         username: decoded["username"],
         fullname: decoded["fullname"],
         avatar_url: decoded["avatar_url"],
         source: decoded["source"] || "token",
         updated_at: decoded["updated_at"]
       }}
    else
      _ -> :none
    end
  end

  defp apply_record(state, record) do
    %{
      state
      | token: record.token,
        refresh_token: record.refresh_token,
        expires_at: record.expires_at,
        username: record.username,
        fullname: record.fullname,
        avatar_url: record.avatar_url,
        source: normalize_source(record.source),
        updated_at: record.updated_at
    }
  end

  defp normalize_source("device_oauth"), do: :device_oauth
  defp normalize_source(:device_oauth), do: :device_oauth
  defp normalize_source("oauth"), do: :oauth
  defp normalize_source(:oauth), do: :oauth
  defp normalize_source("token"), do: :token
  defp normalize_source(:token), do: :token
  defp normalize_source(_), do: :token

  defp compute_expires_at(n) when is_integer(n) and n > 0, do: System.os_time(:second) + n
  defp compute_expires_at(_), do: nil

  defp parse_positive_int(n, _default) when is_integer(n) and n > 0, do: n
  defp parse_positive_int(_, default), do: default

  defp prune_pending(pending) do
    now = System.monotonic_time(:second)
    Map.filter(pending, fn {_k, %{expires_at: exp}} -> exp > now end)
  end

  defp env_token do
    raw = System.get_env("HF_TOKEN") || System.get_env("HUGGING_FACE_HUB_TOKEN")

    case raw do
      s when is_binary(s) ->
        trimmed = String.trim(s)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp token_preview(token) when is_binary(token) and byte_size(token) >= 8 do
    prefix = String.slice(token, 0, 5)
    suffix = String.slice(token, -3, 3)
    "#{prefix}...#{suffix}"
  end

  defp token_preview(_), do: nil

  defp public_device_session(nil), do: nil

  defp public_device_session(sess) do
    %{
      session_id: sess.session_id,
      status: sess.status,
      user_code: sess.user_code,
      verification_uri: sess.verification_uri,
      verification_uri_complete: sess.verification_uri_complete,
      expires_in: sess.expires_in,
      error: sess.error
    }
  end

  defp public_status(state) do
    env = if state.allow_env, do: env_token(), else: nil
    dev = public_device_session(state.device_session)

    cond do
      is_binary(state.token) and state.token != "" ->
        %{
          authenticated: true,
          username: state.username,
          fullname: state.fullname,
          avatar_url: state.avatar_url,
          source: state.source || :token,
          oauth_configured: oauth_client_id() != nil,
          token_preview: token_preview(state.token),
          updated_at: state.updated_at,
          device_login: dev
        }

      is_binary(env) ->
        %{
          authenticated: true,
          username: "env-token",
          fullname: "Environment HF_TOKEN",
          avatar_url: nil,
          source: :env,
          oauth_configured: oauth_client_id() != nil,
          token_preview: token_preview(env),
          updated_at: nil,
          device_login: dev
        }

      true ->
        %{
          authenticated: false,
          username: nil,
          fullname: nil,
          avatar_url: nil,
          source: :none,
          oauth_configured: oauth_client_id() != nil,
          token_preview: nil,
          updated_at: nil,
          device_login: dev
        }
    end
  end

  defp broadcast(state) do
    if Process.whereis(Oira.PubSub) do
      PubSub.broadcast(Oira.PubSub, @topic, {:hf_auth_updated, public_status(state)})
    end
  end

  defp sanitize_return_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      String.starts_with?(trimmed, "/") and not String.starts_with?(trimmed, "//") ->
        trimmed

      String.starts_with?(trimmed, "http://") or String.starts_with?(trimmed, "https://") ->
        case URI.parse(trimmed) do
          %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
            if local_return_host?(host), do: trimmed, else: nil

          _ ->
            nil
        end

      true ->
        nil
    end
  end

  defp sanitize_return_url(_), do: nil

  defp local_return_host?(host) do
    down = String.downcase(host)

    down in ["localhost", "127.0.0.1"] or
      String.ends_with?(down, ".local") or
      private_ipv4?(down)
  end

  defp private_ipv4?(host) do
    case :inet.parse_ipv4strict_address(String.to_charlist(host)) do
      {:ok, {10, _, _, _}} -> true
      {:ok, {127, _, _, _}} -> true
      {:ok, {192, 168, _, _}} -> true
      {:ok, {172, b, _, _}} when b in 16..31 -> true
      {:ok, {100, b, _, _}} when b in 64..127 -> true
      _ -> false
    end
  end
end
