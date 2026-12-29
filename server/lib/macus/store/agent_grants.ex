defmodule Macus.Store.AgentGrants do
  @moduledoc """
  What each agent may do at exOS, and what of it exOS has confirmed
  (`Macus.Store.AgentGrant`). `Macus.ExOS.AgentAccess` brings exOS's owner
  grants in line with it.

  An agent has up to two grants: `look`, the instance reads, and `changes`,
  what the owner agreed it may ask for. Whether it still needs them follows
  from its tokens and the route. `refresh/2` compares them in the same
  transaction in which a token or the route changes, so an agent never loses
  access without a record that exOS has to be told.

  Until exOS confirms that a withdrawn grant is gone, `outstanding?/1` is
  true for the agent and Macus signs nothing for it.

  The same holds when the owner closes a project of a grant. The grant stays
  `active` and the agreement to the other projects with it, but the agent waits
  in all of them until exOS confirms that it has the closed one no more. Only
  then the record gets fewer projects (`narrow!/2`). So `closed/2`, what a grant
  has beyond the agent projects, says what exOS still has to confirm.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, AgentClient, AgentGrant, AgentProjects, Governed, WorkloadRoutes}

  @operations %{
    "look" => ~w(incus_instance_get incus_instance_list incus_instance_state_get),
    "changes" => ~w(incus_instance_create)
  }
  @closed ["refused", "withdrawn"]

  @doc "The grants that exOS has or may have, oldest first."
  @spec open() :: [AgentGrant.t()]
  def open,
    do: Repo.all(from g in AgentGrant, where: g.current_state not in @closed, order_by: g.id)

  @doc "Whether exOS has to confirm anything."
  @spec unsettled?() :: boolean()
  def unsettled?, do: any_unsettled?(open(), ["active"])

  @doc """
  Whether exOS has not confirmed yet that access of `principal` ended,
  altogether or in a project that the owner closed.
  """
  @spec outstanding?(String.t()) :: boolean()
  def outstanding?(principal) do
    open =
      Repo.all(
        from g in AgentGrant,
          where: g.principal == ^principal and g.current_state not in @closed
      )

    any_unsettled?(open, ["requested", "active", "unanswered"])
  end

  # Whether one of the `open` grants is in another state or has a closed project.
  defp any_unsettled?([], _states), do: false

  defp any_unsettled?(open, states) do
    projects = AgentProjects.list()
    Enum.any?(open, &(&1.current_state not in states or closed(&1, projects) != []))
  end

  @doc "What `grant` has beyond `projects`, those that agents may use now."
  @spec closed(AgentGrant.t(), [String.t()]) :: [String.t()]
  def closed(grant, projects), do: grant.projects -- projects

  @doc "The projects that the owner closed and exOS may still have in a grant, sorted."
  @spec closing() :: [String.t()]
  def closing do
    projects = AgentProjects.list()
    open() |> Enum.flat_map(&closed(&1, projects)) |> Enum.uniq() |> Enum.sort()
  end

  @doc "Whether exOS has in force what the owner agreed to for `principal` on this route."
  @spec agreed?(String.t()) :: boolean()
  def agreed?(principal) do
    count = WorkloadRoutes.count()

    Repo.exists?(
      from g in AgentGrant,
        where:
          g.principal == ^principal and g.access == "changes" and g.current_state == "active" and
            g.route_count == ^count
    )
  end

  defp in_state?(principal, states) do
    Repo.exists?(
      from g in AgentGrant, where: g.principal == ^principal and g.current_state in ^states
    )
  end

  @doc """
  Starts to withdraw, as `actor`, each grant whose agent has no token for it
  any more, or that has no open project left. An agreement that is still being
  made has no token yet.
  """
  @spec refresh!(Actor.t(), DateTime.t()) :: :ok
  def refresh!(actor, now) do
    # No agent has a grant before the first switch.
    with [_ | _] = open <- open() do
      access = entitled(now)
      projects = AgentProjects.list()

      for %{current_state: state} = grant <- open,
          state != "withdrawing",
          closed(grant, projects) == grant.projects or lost?(grant, access[grant.principal]),
          do: move!(grant, actor, "withdraw")
    end

    :ok
  end

  defp lost?(%{current_state: "requested", access: "changes"}, _access), do: false
  # The owner was told that it failed. It is taken back in any case.
  defp lost?(%{current_state: "unanswered"}, access), do: is_nil(access)
  defp lost?(%{access: "look"}, access), do: is_nil(access)

  defp lost?(%{access: "changes"} = grant, access),
    do: access != :changes or grant.route_count != WorkloadRoutes.count()

  # The access that each agent has through a valid token of its client.
  defp entitled(now) do
    count = WorkloadRoutes.count()

    tokens =
      if WorkloadRoutes.current() == "exos" do
        Repo.all(
          from c in AgentClient,
            join: t in assoc(c, :bearer_token),
            where: c.current_state == "active" and t.current_state == "active",
            where: is_nil(t.expires_at) or t.expires_at > ^now,
            select: t
        )
      else
        []
      end

    Enum.reduce(tokens, %{}, fn token, access ->
      if "incus.write" in token.scopes and token.route_count == count,
        do: Map.put(access, token.principal, :changes),
        else: Map.put_new(access, token.principal, :look_only)
    end)
  end

  @doc """
  Prepares a new comparison with exOS: withdraws what no agent has a token
  for, gives up agreements that a stopped process left behind, and asks for
  the reads of each connected agent without them.
  """
  @spec prepare!(DateTime.t()) :: :ok
  def prepare!(now) do
    system = Actor.system()
    refresh!(system, now)

    for %{current_state: "requested", access: "changes"} = grant <- open(),
        do: move!(grant, system, "lose")

    projects = AgentProjects.list()

    for {principal, _access} <- entitled(now),
        projects != [] and not in_state?(principal, ["withdrawing"]),
        do: ensure!(principal, "look", system)

    :ok
  end

  @doc """
  Records that the owner of `uid` agrees to changes by `principal`, in the
  agent projects and with the operations that Macus offers now. Returns
  `:active` when exOS already has exactly that in force and `:requested` when
  it has to be asked. It is `:outstanding`, and nothing is recorded, while an
  earlier grant is not confirmed as gone, or a closed project of one. An active
  one with other operations is withdrawn first. Without an agent project there
  is nothing to agree to.
  """
  @spec agree!(non_neg_integer(), String.t()) ::
          {:ok, :active | :requested | :outstanding} | {:error, term()}
  def agree!(uid, principal) do
    with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
         "exos" <- WorkloadRoutes.current(),
         [_ | _] <- AgentProjects.list(),
         false <- outstanding?(principal) or in_state?(principal, ["unanswered"]) do
      ensure!(principal, "look", Actor.system())
      grant = ensure!(principal, "changes", owner)

      cond do
        grant.current_state == "requested" ->
          {:ok, :requested}

        Enum.sort(grant.operations) == Enum.sort(@operations["changes"]) and agreed?(principal) ->
          {:ok, :active}

        true ->
          move!(grant, owner, "withdraw")
          {:ok, :outstanding}
      end
    else
      "direct" -> {:error, :state_changed}
      [] -> {:error, :no_agent_projects}
      true -> {:ok, :outstanding}
      error -> error
    end
  end

  @doc "What became of the last agreement to changes by `principal`."
  @spec agreement(String.t()) :: :ok | {:error, :state_changed | {:refused, String.t()}}
  def agreement(principal) do
    last =
      from g in AgentGrant,
        where: g.principal == ^principal and g.access == "changes",
        order_by: [desc: g.id],
        limit: 1

    cond do
      agreed?(principal) -> :ok
      Repo.one(last).current_state == "refused" -> {:error, {:refused, "policy_outside_baseline"}}
      true -> {:error, :state_changed}
    end
  end

  @doc "The grant that Macus asks exOS for when `principal` gets this access. It is not stored."
  @spec wanted(String.t(), String.t()) :: AgentGrant.t()
  def wanted(principal, access) do
    %AgentGrant{
      principal: principal,
      access: access,
      operations: @operations[access],
      projects: AgentProjects.list(),
      route_count: WorkloadRoutes.count()
    }
  end

  # The open grant of this kind, or a new one.
  defp ensure!(principal, access, actor) do
    open =
      from g in AgentGrant,
        where: g.principal == ^principal and g.access == ^access,
        where: g.current_state not in @closed

    with nil <- Repo.one(open) do
      grant = Repo.insert!(wanted(principal, access))

      {:ok, _} =
        Governed.created(AgentGrant.Event, grant, actor, "request")

      grant
    end
  end

  @doc "Moves `grant` by `event`, with exOS's code as the comment if there is one."
  @spec move!(AgentGrant.t(), Actor.t(), String.t(), String.t() | nil) :: AgentGrant.t()
  def move!(grant, actor, event, code \\ nil) do
    {:ok, grant} = Governed.transition(grant, actor, event, %{}, comment: code)
    grant
  end

  @doc """
  Takes the projects that the owner closed out of `grant`, now that exOS has
  none of them for it. It keeps its state.
  """
  @spec narrow!(AgentGrant.t(), [String.t()]) :: AgentGrant.t()
  def narrow!(grant, projects) do
    case closed(grant, projects) do
      [] ->
        grant

      closed ->
        fields = %{projects: grant.projects -- closed}
        {:ok, grant} = Governed.transition(grant, Actor.system(), "narrow", fields)
        grant
    end
  end

  @doc "The record as the control socket shows it."
  @spec to_map(AgentGrant.t()) :: map()
  def to_map(%AgentGrant{} = grant) do
    %{
      "id" => grant.id,
      "principal" => grant.principal,
      "access" => grant.access,
      "operations" => grant.operations,
      "projects" => grant.projects,
      "state" => grant.current_state,
      "since" => DateTime.to_iso8601(grant.updated_at)
    }
  end
end
