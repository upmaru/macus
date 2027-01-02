defmodule Macus.Access.Grants do
  @moduledoc """
  What each agent may do at exOS, and what of it exOS has confirmed
  (`Macus.Access.Grant`). `Macus.ExOS.OwnerGrantsDelivery` brings exOS's owner
  grants in line with it.

  An agent has up to two grants: `look`, the instance reads, and `changes`,
  what the owner agreed it may ask for. Whether it still needs them follows
  from its tokens and the route. `refresh/2` compares them in the same
  transaction in which a token or the route changes, so an agent never loses
  access without a record that exOS has to be told.

  Until exOS confirms that a withdrawn grant is gone, `outstanding?/1` is
  true for the agent and Macus signs nothing for it.

  ## Projects

  Each grant has only the projects of its own agent
  (`Macus.Access.Members`), never those of another one. `scope/0` reads
  both kinds, and every function here and in `Macus.ExOS.OwnerGrants` that
  writes or compares projects uses it.

  When an agent loses a project, because the owner closed it or took the agent
  out, the grant stays `active` and the agreement to the other projects with it.
  But the agent waits in all of them until exOS confirms that it has the lost one
  no more. Only then the record gets fewer projects (`narrow!/2`). So `closed/2`,
  what a grant has beyond its agent's projects, says what exOS still has to
  confirm. The reads of an agent without a project are withdrawn. Its agreement
  to changes stays, because that says what it may ask for and not where.

  When an agent gets a project, the project is `asked` for in addition, and the
  others keep working meanwhile.

  The data disk of the VM can be restored from an earlier day, so exOS can have a
  grant in other projects than it confirmed last. The record follows that
  (`see!/2`). One that the agent does not have any more is then a lost one, as
  above. Changes in one that exOS does not have any more are not asked for again by
  themselves. They are once the owner agrees to changes for the agent again.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` run inside the caller's transaction.
  """

  import Ecto.Query

  alias Macus.Access.{Grant, Images, Members, Projects, Requests}
  alias Macus.{Repo, Store}
  alias Macus.Store.{Actor, Event, Governed, WorkloadRoutes}

  @operations %{
    "look" => ~w(incus_instance_get incus_instance_list incus_instance_state_get),
    "changes" => ~w(incus_instance_create)
  }
  @closed ["refused", "withdrawn"]

  @doc "The grants that exOS has or may have, oldest first."
  @spec open() :: [Grant.t()]
  def open,
    do: Repo.all(from g in Grant, where: g.current_state not in @closed, order_by: g.id)

  @typedoc """
  The projects of all agents, and those of each agent by its principal, as the owner
  grants may have them (`Macus.Access.Projects.list/1`).
  """
  @type scope :: %{open: [String.t()], own: %{String.t() => [String.t()]}}

  @doc "Which projects the owner grants may have now."
  @spec scope() :: scope()
  def scope, do: %{open: Projects.list(:policy), own: Members.agents()}

  defp own(scope, principal), do: Map.get(scope.own, principal, [])

  @doc "Whether exOS has to confirm anything."
  @spec unsettled?() :: boolean()
  def unsettled? do
    open = open()
    Enum.any?(open, &(&1.asked != [])) or any_unsettled?(open, ["active"])
  end

  @doc """
  Whether exOS has not confirmed yet that access of `principal` ended,
  altogether or in a project that it lost. A project that it gets is none.
  """
  @spec outstanding?(String.t()) :: boolean()
  def outstanding?(principal) do
    open =
      Repo.all(
        from g in Grant,
          where: g.principal == ^principal and g.current_state not in @closed
      )

    any_unsettled?(open, ["requested", "active", "unanswered"])
  end

  # Whether one of the `open` grants is in another state or has a lost project.
  defp any_unsettled?([], _states), do: false

  defp any_unsettled?(open, states) do
    scope = scope()
    Enum.any?(open, &(&1.current_state not in states or closed(&1, scope) != []))
  end

  @doc "What `grant` has or asks for beyond the projects of its agent."
  @spec closed(Grant.t(), scope()) :: [String.t()]
  def closed(grant, scope), do: (grant.projects ++ grant.asked) -- own(scope, grant.principal)

  @doc "Whether a grant that agents could use has a project that is not its agent's own."
  @spec beyond?() :: boolean()
  def beyond?,
    do:
      open()
      |> Enum.reject(&(&1.current_state == "withdrawing"))
      |> any_unsettled?(["requested", "active", "unanswered"])

  @doc "The projects that the owner closed and exOS may still have in a grant, sorted."
  @spec closing() :: [String.t()]
  def closing do
    held = Enum.flat_map(open(), &(&1.projects ++ &1.asked))
    held |> Enum.uniq() |> Kernel.--(Projects.list(:policy)) |> Enum.sort()
  end

  @doc "Whether exOS has in force what the owner agreed to for `principal` on this route."
  @spec agreed?(String.t()) :: boolean()
  def agreed?(principal) do
    count = WorkloadRoutes.count()

    Repo.exists?(
      from g in Grant,
        where:
          g.principal == ^principal and g.access == "changes" and g.current_state == "active" and
            g.route_count == ^count
    )
  end

  defp in_state?(principal, states) do
    Repo.exists?(from g in Grant, where: g.principal == ^principal and g.current_state in ^states)
  end

  @doc """
  Brings the store in line, as `actor`, with the tokens, the route and the projects
  that agents have now. It starts to withdraw each grant whose agent has no token
  for it any more or no project left, asks for the projects that an agent got, and
  ends its requests to the owner if it may not have any. An agreement that is still
  being made has no token yet.
  """
  @spec refresh!(Actor.t(), DateTime.t()) :: :ok
  def refresh!(actor, now) do
    Requests.refresh!(actor, now)

    # No agent has a grant before the first switch.
    with [_ | _] = open <- open() do
      access = entitled(now)
      scope = scope()
      granting = for a <- Members.granting(), do: {a.principal, a.agent_project.name}

      for %{current_state: state} = grant <- open, state != "withdrawing" do
        if unused?(grant, scope) or lost?(grant, access[grant.principal]),
          do: move!(grant, actor, "withdraw"),
          else: widen!(grant, scope, granting, actor)
      end
    end

    confirm_ended!()
  end

  defp unused?(%{access: "changes", current_state: "active"}, _scope), do: false
  defp unused?(%{access: "changes"} = grant, scope), do: closed(grant, scope) == grant.projects
  defp unused?(grant, scope), do: own(scope, grant.principal) == []

  # What the owner gave to the agent since. An agreement in force gets only what exOS
  # has not confirmed for the agent before. Reads need no agreement.
  defp widen!(grant, scope, granting, actor) do
    new = lacking(grant, scope)

    new =
      if grant.access == "changes",
        do: Enum.filter(new, &({grant.principal, &1} in granting)),
        else: new

    case {new, grant} do
      {[], _} ->
        grant

      {new, %{current_state: "active"}} ->
        change!(grant, actor, "widen", asked: grant.asked ++ new)

      {new, %{current_state: "requested", access: "look"}} ->
        change!(grant, actor, "widen", projects: grant.projects ++ new)

      _ ->
        grant
    end
  end

  # The projects of the agent that `grant` neither has nor asks for.
  defp lacking(grant, scope),
    do: own(scope, grant.principal) -- (grant.projects ++ grant.asked)

  defp change!(grant, actor, event, fields) do
    {:ok, grant} = Governed.transition(grant, actor, event, Map.new(fields))
    grant
  end

  @doc """
  Records the end of each lost access of which exOS has nothing any more, with
  `revision`, that of the owner grants which it has now. Without one it is the
  number after the last document that Macus sent, because no document that Macus
  sends from now on has a lower one.
  """
  @spec confirm_ended!(pos_integer() | nil) :: :ok
  def confirm_ended!(revision \\ nil) do
    with [_ | _] = ending <- Members.ending() do
      held =
        for grant <- open(), name <- grant.projects ++ grant.asked, do: {grant.principal, name}

      for %{principal: principal, agent_project: %{name: name}} = access <- ending,
          {principal, name} not in held,
          do: Members.confirm!(access, revision || Store.OwnerGrants.after_sent())
    end

    :ok
  end

  defp lost?(%{current_state: "requested", access: "changes"}, _access), do: false
  # The owner was told that it failed. It is taken back in any case.
  defp lost?(%{current_state: "unanswered"}, access), do: is_nil(access)
  defp lost?(%{access: "look"}, access), do: is_nil(access)

  defp lost?(%{access: "changes"} = grant, access),
    do: access != :changes or grant.route_count != WorkloadRoutes.count()

  @doc "Whether `principal` has a valid token for changes on the exOS route."
  @spec may_change?(String.t(), DateTime.t()) :: boolean()
  def may_change?(principal, now), do: entitled(now)[principal] == :changes

  @doc "Whether `principal` has any valid token on the exOS route."
  @spec connected?(String.t(), DateTime.t()) :: boolean()
  def connected?(principal, now), do: is_map_key(entitled(now), principal)

  # The access that each agent has through a valid token of its client.
  defp entitled(now) do
    count = WorkloadRoutes.count()

    tokens =
      if WorkloadRoutes.current() == "exos" do
        Repo.all(
          from c in Macus.Access.Agent,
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
  the reads of each connected agent that has a project and is without them.
  """
  @spec prepare!(DateTime.t()) :: :ok
  def prepare!(now) do
    system = Actor.system()
    refresh!(system, now)

    for %{current_state: "requested", access: "changes"} = grant <- open(),
        do: move!(grant, system, "lose")

    scope = scope()

    for {principal, _access} <- entitled(now),
        own(scope, principal) != [] and not in_state?(principal, ["withdrawing"]),
        do: ensure!(principal, "look", system)

    :ok
  end

  @doc """
  Records that the owner of `uid` agrees to changes by `principal`, with the
  operations that Macus offers now, in the projects that this agent has and gets.
  Returns:

    * `:active` if exOS already has exactly that in force. An agent without a
      project is one too. Its agreement holds in the store alone, and its first
      project brings it to exOS.
    * `:widened` if that is so in the earlier projects, and exOS has to be asked for
      others, also for one that it had before and lost.
    * `:requested` if exOS has to be asked.
    * `:outstanding`, and nothing is recorded, while an earlier grant is not
      confirmed as gone, or a lost project of one. An active one with other
      operations is withdrawn first.
  """
  @spec agree!(non_neg_integer(), String.t()) ::
          {:ok, :active | :widened | :requested | :outstanding} | {:error, term()}
  def agree!(uid, principal) do
    with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
         "exos" <- WorkloadRoutes.current(),
         false <- outstanding?(principal) or in_state?(principal, ["unanswered"]) do
      if own(scope(), principal) != [],
        do: ensure!(principal, "look", Actor.system())

      grant = ensure!(principal, "changes", owner)

      grant =
        case {grant.current_state, lacking(grant, scope())} do
          {"active", [_ | _] = new} -> change!(grant, owner, "widen", asked: grant.asked ++ new)
          _ -> grant
        end

      cond do
        grant.current_state == "requested" and grant.projects == [] ->
          move!(grant, owner, "activate")
          {:ok, :active}

        grant.current_state == "requested" ->
          {:ok, :requested}

        Enum.sort(grant.operations) != Enum.sort(@operations["changes"]) or
            not agreed?(principal) ->
          move!(grant, owner, "withdraw")
          {:ok, :outstanding}

        grant.asked != [] ->
          {:ok, :widened}

        true ->
          {:ok, :active}
      end
    else
      "direct" -> {:error, :state_changed}
      true -> {:ok, :outstanding}
      error -> error
    end
  end

  @doc "What became of the last agreement to changes by `principal`."
  @spec agreement(String.t()) :: :ok | {:error, :state_changed | {:refused, String.t()}}
  def agreement(principal) do
    last =
      from g in Grant,
        where: g.principal == ^principal and g.access == "changes",
        order_by: [desc: g.id],
        limit: 1

    with false <- agreed?(principal),
         %{current_state: "refused"} = grant <- Repo.one(last) do
      {:error, {:refused, refusal(grant)}}
    else
      true -> :ok
      _ -> {:error, :state_changed}
    end
  end

  # The code that its event has.
  defp refusal(grant) do
    event = Repo.one!(from e in Event.of(grant), where: e.name == "refuse")
    event.metadata.comment
  end

  @doc """
  The grant that Macus asks exOS for when `principal` gets this access, in its own
  projects. One for changes names the images that the owner allows at that time. It is
  not stored.
  """
  @spec wanted(String.t(), String.t()) :: Grant.t()
  def wanted(principal, access) do
    %Grant{
      principal: principal,
      access: access,
      operations: @operations[access],
      projects: own(scope(), principal),
      images: if(access == "changes", do: Enum.map(Images.current(), & &1.name), else: []),
      route_count: WorkloadRoutes.count()
    }
  end

  # The open grant of this kind, or a new one.
  defp ensure!(principal, access, actor) do
    open =
      from g in Grant,
        where: g.principal == ^principal and g.access == ^access,
        where: g.current_state not in @closed

    with nil <- Repo.one(open) do
      grant = Repo.insert!(wanted(principal, access))

      {:ok, _} = Governed.created(grant, actor, "request")
      grant
    end
  end

  @doc "Moves `grant` by `event`, with exOS's code as the comment if there is one."
  @spec move!(Grant.t(), Actor.t(), String.t(), String.t() | nil) :: Grant.t()
  def move!(grant, actor, event, code \\ nil) do
    {:ok, grant} = Governed.transition(grant, actor, event, %{}, comment: code)
    grant
  end

  @doc """
  Takes the projects that the agent lost out of `grant`, now that exOS has none of
  them for it. It keeps its state.
  """
  @spec narrow!(Grant.t(), scope()) :: Grant.t()
  def narrow!(grant, scope) do
    case closed(grant, scope) do
      [] ->
        grant

      closed ->
        fields = [projects: grant.projects -- closed, asked: grant.asked -- closed]
        change!(grant, Actor.system(), "narrow", fields)
    end
  end

  @doc """
  Records that exOS has the active `grant` in `projects` now, if that is not what the
  record says.
  """
  @spec see!(Grant.t(), [String.t()]) :: Grant.t()
  def see!(grant, projects) do
    case {grant.projects -- projects, projects -- grant.projects} do
      {[], []} ->
        grant

      {gone, more} ->
        change!(grant, Actor.system(), "see", projects: (grant.projects -- gone) ++ more)
    end
  end

  @doc "Records that exOS has the active `grant` in `names` too, which Macus asked for."
  @spec got!(Grant.t(), [String.t()]) :: Grant.t()
  def got!(grant, []), do: grant

  def got!(grant, names) do
    fields = [projects: grant.projects ++ names, asked: grant.asked -- names]
    change!(grant, Actor.system(), "activate", fields)
  end

  @doc "The record as the control socket shows it."
  @spec to_map(Grant.t()) :: map()
  def to_map(%Grant{} = grant) do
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
