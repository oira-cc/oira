defmodule Oira.Access.Grant do
  @moduledoc """
  An expiring, revocable authorization grant.

  The raw bearer token is deliberately absent from this structure. Only its
  SHA-256 hash is retained by the access store.
  """

  @derive {Jason.Encoder, except: [:token_hash]}
  defstruct [
    :id,
    :token_hash,
    :label,
    :role,
    :created_at,
    :expires_at,
    :revoked_at,
    :last_used_at
  ]

  @type role :: :admin | :controller | :viewer

  @type t :: %__MODULE__{
          id: String.t(),
          token_hash: binary(),
          label: String.t(),
          role: role(),
          created_at: DateTime.t(),
          expires_at: DateTime.t() | nil,
          revoked_at: DateTime.t() | nil,
          last_used_at: DateTime.t() | nil
        }

  @roles [:admin, :controller, :viewer]

  @spec roles() :: [role()]
  def roles, do: @roles

  @spec expired?(t(), DateTime.t()) :: boolean()
  def expired?(%__MODULE__{expires_at: nil}, _now), do: false

  def expired?(%__MODULE__{expires_at: expires_at}, now) do
    expired_at?(DateTime.to_unix(expires_at, :microsecond), DateTime.to_unix(now, :microsecond))
  end

  @doc """
  Pure integer-timestamp expiration check.
  """
  @spec expired_at?(integer() | nil, integer()) :: boolean()
  def expired_at?(nil, _now_ts), do: false

  def expired_at?(expires_at_ts, now_ts)
      when is_integer(expires_at_ts) and is_integer(now_ts) do
    now_ts >= expires_at_ts
  end

  @spec live?(t(), DateTime.t()) :: boolean()
  def live?(%__MODULE__{revoked_at: nil} = grant, now), do: not expired?(grant, now)
  def live?(%__MODULE__{}, _now), do: false

  @doc """
  Pure integer-timestamp liveness check: a grant is live iff it has not been
  revoked (`revoked_at == nil`) and has not expired at `now_ts`.
  """
  @spec live_at?(integer() | nil, integer() | nil, integer()) :: boolean()
  def live_at?(nil, expires_at_ts, now_ts) when is_integer(now_ts) do
    not expired_at?(expires_at_ts, now_ts)
  end

  def live_at?(_revoked_at_ts, _expires_at_ts, _now_ts), do: false

  @spec role_allows?(role(), role()) :: boolean()
  def role_allows?(actual, required) when actual in @roles and required in @roles do
    role_level(actual) >= role_level(required)
  end

  @doc """
  Pure role authorization check including the `:valid` emergency-stop level.
  """
  @spec role_permits?(term(), term()) :: boolean()
  def role_permits?(actual, :valid) when actual in @roles, do: true

  def role_permits?(actual, required) when actual in @roles and required in @roles do
    role_level(actual) >= role_level(required)
  end

  def role_permits?(_actual, _required), do: false

  @doc """
  Pure full grant authorization decision at integer timestamp `now_ts`.
  """
  @spec permits_at?(term(), integer() | nil, integer() | nil, integer(), term()) :: boolean()
  def permits_at?(role, revoked_at_ts, expires_at_ts, now_ts, required_role) do
    live_at?(revoked_at_ts, expires_at_ts, now_ts) and role_permits?(role, required_role)
  end

  defp role_level(:viewer), do: 0
  defp role_level(:controller), do: 1
  defp role_level(:admin), do: 2
end
