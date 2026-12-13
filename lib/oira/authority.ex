defmodule Oira.Authority do
  @moduledoc """
  Pure default-deny capability authority for Oira actors.

  Authorization model (`Authority` as pure data + pure `check/2`):
  no GenServer, no I/O in `check/2`, default-deny for all autonomous and AI
  roles, and unconditional safety stop permission for every known actor.

  ## Actor Roles

  - `:human` — Parent / administrator (full robot & access control)
  - `:kid` — Child companion session (conversational, expressive, on-demand snapshot)
  - `:teacher_ai` — Conversational AI brain (speech, expression, on-demand snapshot)
  - `:mcp_agent` — External MCP agent (motion, expression, observation; never arm/disarm/grants/ssh)
  - `:behavior` — Internal behavior runtime (motion, expression, speech)
  - `:organ` — Local/remote organ (speech, listening, expression)

  ## Safety Invariants

  1. `:emergency_stop` is ALWAYS allowed for every known actor role.
  2. Autonomous/AI roles (`:teacher_ai`, `:mcp_agent`, `:behavior`, `:organ`) and
     `:kid` can NEVER invoke privileged capabilities (`:arm`, `:disarm`, `:ssh`,
     `:grant_create`, `:grant_revoke`, `:install_app`).
  3. Any unknown actor or unknown capability is DENIED (default-deny).
  """

  require Logger

  alias Oira.Access.Grant

  @type actor :: :human | :kid | :teacher_ai | :mcp_agent | :behavior | :organ
  @type capability ::
          :speak
          | :listen
          | :express
          | :move_head
          | :move_body
          | :move_antennas
          | :snapshot_on_demand
          | :arm
          | :disarm
          | :emergency_stop
          | :grant_create
          | :grant_revoke
          | :ssh
          | :install_app

  @type deny_reason :: :unknown_actor | :unknown_capability | :not_permitted
  @type decision :: :allow | {:deny, deny_reason()}

  @actors [:human, :kid, :teacher_ai, :mcp_agent, :behavior, :organ]

  @capabilities [
    :speak,
    :listen,
    :express,
    :move_head,
    :move_body,
    :move_antennas,
    :snapshot_on_demand,
    :arm,
    :disarm,
    :emergency_stop,
    :grant_create,
    :grant_revoke,
    :ssh,
    :install_app
  ]

  @privileged_capabilities [
    :arm,
    :disarm,
    :grant_create,
    :grant_revoke,
    :ssh,
    :install_app
  ]

  @autonomous_actors [:teacher_ai, :mcp_agent, :behavior, :organ]

  @spec actors() :: [actor()]
  def actors, do: @actors

  @spec capabilities() :: [capability()]
  def capabilities, do: @capabilities

  @spec privileged_capabilities() :: [capability()]
  def privileged_capabilities, do: @privileged_capabilities

  @spec autonomous_actors() :: [actor()]
  def autonomous_actors, do: @autonomous_actors

  @doc """
  Pure policy check returning `:allow` or `{:deny, reason}`.

  Every unknown actor or unknown capability is refused by default.
  """
  @spec check(term(), term()) :: decision()
  def check(actor, capability) do
    cond do
      not known_actor?(actor) ->
        {:deny, :unknown_actor}

      not known_capability?(capability) ->
        {:deny, :unknown_capability}

      capability == :emergency_stop ->
        :allow

      permitted?(actor, capability) ->
        :allow

      true ->
        {:deny, :not_permitted}
    end
  end

  @doc """
  Pure boolean helper for `check(actor, capability) == :allow`.
  """
  @spec allows?(term(), term()) :: boolean()
  def allows?(actor, capability), do: check(actor, capability) == :allow

  @doc """
  Check authorization and emit structured telemetry + warning log on refusal.
  """
  @spec authorize(term(), term(), map()) :: :ok | {:error, {:denied, deny_reason()}}
  def authorize(actor, capability, metadata \\ %{}) when is_map(metadata) do
    case check(actor, capability) do
      :allow ->
        :ok

      {:deny, reason} ->
        Logger.warning(
          "[Authority] Denied #{inspect(capability)} for actor #{inspect(actor)} (reason=#{reason})"
        )

        :telemetry.execute(
          [:oira, :authority, :denied],
          %{count: 1},
          Map.merge(metadata, %{actor: actor, capability: capability, reason: reason})
        )

        {:error, {:denied, reason}}
    end
  end

  @doc """
  Map a `Oira.Access.Grant` to a conservative default actor role.
  """
  @spec actor_for_grant(Grant.t()) :: actor() | :viewer
  def actor_for_grant(%Grant{role: :admin}), do: :human
  def actor_for_grant(%Grant{role: :controller}), do: :mcp_agent
  def actor_for_grant(%Grant{role: :viewer}), do: :viewer

  defp known_actor?(:human), do: true
  defp known_actor?(:kid), do: true
  defp known_actor?(:teacher_ai), do: true
  defp known_actor?(:mcp_agent), do: true
  defp known_actor?(:behavior), do: true
  defp known_actor?(:organ), do: true
  defp known_actor?(_), do: false

  defp known_capability?(:speak), do: true
  defp known_capability?(:listen), do: true
  defp known_capability?(:express), do: true
  defp known_capability?(:move_head), do: true
  defp known_capability?(:move_body), do: true
  defp known_capability?(:move_antennas), do: true
  defp known_capability?(:snapshot_on_demand), do: true
  defp known_capability?(:arm), do: true
  defp known_capability?(:disarm), do: true
  defp known_capability?(:emergency_stop), do: true
  defp known_capability?(:grant_create), do: true
  defp known_capability?(:grant_revoke), do: true
  defp known_capability?(:ssh), do: true
  defp known_capability?(:install_app), do: true
  defp known_capability?(_), do: false

  # :human (parent/admin) may invoke any known capability
  defp permitted?(:human, _capability), do: true

  # :kid companion session: conversation, expression, on-demand snapshot
  defp permitted?(:kid, :speak), do: true
  defp permitted?(:kid, :listen), do: true
  defp permitted?(:kid, :express), do: true
  defp permitted?(:kid, :snapshot_on_demand), do: true
  defp permitted?(:kid, _), do: false

  # :teacher_ai: Conversational speech, expressive prosody, explicit on-demand snapshot
  defp permitted?(:teacher_ai, :speak), do: true
  defp permitted?(:teacher_ai, :express), do: true
  defp permitted?(:teacher_ai, :snapshot_on_demand), do: true
  defp permitted?(:teacher_ai, _), do: false

  # :mcp_agent: bounded motion, expression, speech, on-demand snapshot (never arm/disarm/grants/ssh)
  defp permitted?(:mcp_agent, :speak), do: true
  defp permitted?(:mcp_agent, :express), do: true
  defp permitted?(:mcp_agent, :move_head), do: true
  defp permitted?(:mcp_agent, :move_body), do: true
  defp permitted?(:mcp_agent, :move_antennas), do: true
  defp permitted?(:mcp_agent, :snapshot_on_demand), do: true
  defp permitted?(:mcp_agent, _), do: false

  # :behavior: motion, expression, speech (never arm/disarm/grants/ssh/snapshot)
  defp permitted?(:behavior, :speak), do: true
  defp permitted?(:behavior, :express), do: true
  defp permitted?(:behavior, :move_head), do: true
  defp permitted?(:behavior, :move_body), do: true
  defp permitted?(:behavior, :move_antennas), do: true
  defp permitted?(:behavior, _), do: false

  # :organ: voice/hearing/expression organs (never raw motor or admin)
  defp permitted?(:organ, :speak), do: true
  defp permitted?(:organ, :listen), do: true
  defp permitted?(:organ, :express), do: true
  defp permitted?(:organ, _), do: false
end
