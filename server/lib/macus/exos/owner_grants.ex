defmodule Macus.ExOS.OwnerGrants do
  @moduledoc """
  The `owner_grants` document of exOS's policy (`exos-policy/1`): what of it
  belongs to an agent, and the next one.

  ## Whose entries they are

  The policy calls Incus projects `namespaces` in both grants and approvers.
  The entries Macus writes for an agent have the ID `macus:ACCESS:NAME:N`.
  They exist exactly while the store has the grant (`Macus.Store.AgentGrant`).
  Other grants stay as they are, with three exceptions. An agent
  whose access ends is taken out of every entry. A project that the owner
  closes is taken out of every entry that names an agent with a grant there. And
  an agent that loses a project which others keep is taken out of each entry with
  that project, so the others keep theirs.

  ## What an entry allows

  exOS takes an owner grant only if it fits inside one grant of the baseline,
  which the provisioner wrote. So Macus writes one entry for each baseline
  grant that covers the operations and projects, narrowed to this agent, this
  target, those operations and the projects of this agent.

    * `look`: nothing else. The baseline grant must have no limits, because
      exOS uses no grant with limits for a read. A project for which any such
      baseline grant asks for an approval is left out, because exOS then refuses
      the read (`Macus.ExOS.Permitted`). The other projects still get theirs.
    * `changes`: the images, profiles, networks, limits and so on of the
      baseline grant, and `"approval": "always"`.

  A lost project is only taken out of the entries, so the agreement to the
  others stays as it is.

  Entries for changes that exOS has in force are not written again from a newer
  baseline, so a wider baseline gives no agent more than the owner agreed to. But
  they follow what the owner wants (`Macus.Store.ExOSBaselines.bounds/1`, given as
  `wanted`): a version of an image that is not wanted any more and a limit above
  that of the VM go at once. While exOS uses the last baseline of Macus, an entry
  also gets the present versions of the images that its agreement names, and the
  limits of a VM that got larger.
  Another project of the agent is added to the entry that allows exactly the same
  there. If the baseline has changed since, it gets an entry of its own, with the
  next free number.
  Reads need no agreement. Once the baseline allows them in more of the agent
  projects, their entries are written again.
  """

  alias Macus.ExOS.{Agent, Permitted}
  alias Macus.Store.{AgentGrant, AgentGrants, ExOSBaselines}

  @prefix "macus:"
  # Enough for the owner to start with. Status names the next ones after that.
  @shown 3

  @doc "Whether `policy` has all that `grant` stands for, and the baseline still allows it."
  @spec in_force?(map(), AgentGrant.t()) :: boolean()
  def in_force?(policy, grant) do
    ids = for %{"id" => id} <- grants(policy.document), entry_of?(id, grant), do: id
    ids != [] and not Enum.any?(ids, &(&1 in policy.not_permitted))
  end

  @doc """
  Whether anything in `document` belongs to `grant`. For one whose agent loses
  its access that is each entry that names the agent.
  """
  @spec has?(map() | nil, AgentGrant.t()) :: boolean()
  def has?(document, grant) do
    Enum.any?(grants(document), fn
      %{"id" => @prefix <> _ = id} -> entry_of?(id, grant)
      %{"principals" => names} -> ending?(grant) and grant.principal in names
    end)
  end

  @doc """
  Whether `policy` already has the requested reads of `grant` in force, in one
  project at least. Each project in its entries needs all of the reads there,
  and the baseline has to give Macus each of them now. The other projects can
  follow later (`next/5`).

  An entry can also come from an earlier store, with more than that, with only
  some of the reads or in a form that allows none. That one does not count, so
  it is written again or goes. An agreement to changes is never taken from the
  policy, because the owner has only just made it.
  """
  @spec taken?(map(), AgentGrant.t(), String.t(), String.t()) :: boolean()
  def taken?(policy, %{access: "look", current_state: "requested"} = grant, gateway, target) do
    entries =
      for %{"id" => id} = entry <- grants(policy.document), entry_of?(id, grant), do: entry

    has = pairs(entries)
    projects = has |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    whole = for project <- projects, operation <- grant.operations, do: {operation, project}

    has != [] and in_force?(policy, grant) and Enum.all?(entries, &read_of?(&1, grant, target)) and
      whole -- has == [] and
      has -- pairs(build(grant, policy.baseline, gateway, target)) == []
  end

  def taken?(_policy, _grant, _gateway, _target), do: false

  # Whether exOS uses the entry for a read of this agent alone.
  defp read_of?(entry, grant, target) do
    entry["principals"] == [grant.principal] and entry["targets"] == [target] and
      Permitted.unlimited?(entry) and not Permitted.asks?("look", entry)
  end

  defp ending?(grant), do: grant.current_state == "withdrawing"

  @doc """
  Whether an entry in `document` for the agent of `grant` has a project of the
  grant that the agent may not use any more.
  """
  @spec beyond?(map() | nil, AgentGrant.t(), AgentGrants.scope()) :: boolean()
  def beyond?(document, grant, scope) do
    closed = AgentGrants.closed(grant, scope)

    Enum.any?(grants(document), fn entry ->
      Enum.any?(closed, &(&1 in (entry["namespaces"] || []))) and
        case entry do
          %{"id" => @prefix <> _ = id} -> entry_of?(id, grant)
          %{"principals" => names} -> grant.principal in names
        end
    end)
  end

  @doc "Whether `document` has all operations of `grant` in `project`."
  @spec holds?(map() | nil, AgentGrant.t(), String.t()) :: boolean()
  def holds?(document, grant, project) do
    has = pairs(entries_of(document, grant))
    Enum.all?(grant.operations, &({&1, project} in has))
  end

  defp entries_of(document, grant),
    do: for(%{"id" => id} = entry <- grants(document), entry_of?(id, grant), do: entry)

  @doc """
  What `document` names, by `projects`, `images` and `limits`, for
  `Macus.Store.OwnerDocuments`. With each name are the first entries that Macus did
  not write, as exOS calls them: `grants/ID` or `approvers/N`. A limit has the
  highest value (`most`) and the highest that is not from Macus (`others`), 0 if
  there is none. `own` are the projects with an approver entry of Macus.
  """
  @spec names(map() | nil, [String.t()], String.t()) :: map()
  def names(document, own, target) do
    all =
      for(%{"id" => id} = entry <- grants(document), do: {foreign("grants/", id), entry}) ++
        labelled(Map.get(document || %{}, "approvers", []), own, target)

    %{
      "projects" => named(all, "namespaces"),
      "images" => named(all, "images"),
      "limits" => limited(all)
    }
  end

  defp foreign(_section, @prefix <> _), do: nil
  defp foreign(section, id), do: section <> id

  # The entries of Macus have no label.
  defp labelled(approvers, own, target) do
    {labelled, _own} =
      approvers
      |> Enum.with_index()
      |> Enum.map_reduce(own, fn {entry, index}, own ->
        case Enum.find(own, &(entry == approver(&1, target))) do
          nil -> {{"approvers/#{index}", entry}, own}
          name -> {{nil, entry}, List.delete(own, name)}
        end
      end)

    labelled
  end

  defp named(all, field) do
    for {label, entry} <- all, value <- entry[field] || [], reduce: %{} do
      names -> Map.update(names, value, List.wrap(label), &shown(&1 ++ List.wrap(label)))
    end
  end

  defp shown(labels), do: Enum.take(labels, @shown)

  defp limited(all) do
    limits =
      for {label, entry} <- all,
          {name, value} <- entry["limits"] || %{},
          do: {name, {label, value}}

    for {name, values} <- Enum.group_by(limits, &elem(&1, 0), &elem(&1, 1)), into: %{} do
      others = for {label, value} <- values, label != nil, do: value
      highest = Enum.max(others, fn -> 0 end)

      {name,
       %{
         "most" => values |> Enum.map(&elem(&1, 1)) |> Enum.max(),
         "others" => highest,
         "entries" => shown(for {label, ^highest} <- values, label != nil, do: label)
       }}
    end
  end

  @doc """
  The grants that `policy` should have for the `open` grants of the store, each in
  no other projects than those that its agent has in `scope`: `{entries, unmet}`.
  `unmet` are those that no baseline grant allows: a requested one, or an active
  one in a project that it asks for in addition. What it lacks is not in the
  entries.
  `policy` can have the bounds of `Macus.Store.ExOSBaselines.bounds/1`.
  """
  @spec next(map(), [AgentGrant.t()], AgentGrants.scope(), String.t(), String.t()) ::
          {[map()], [AgentGrant.t()]}
  def next(policy, open, scope, gateway, target) do
    within = fn grant ->
      closed = AgentGrants.closed(grant, scope)
      %{grant | projects: grant.projects -- closed, asked: grant.asked -- closed}
    end

    active = Enum.filter(open, &(&1.current_state == "active"))

    wider =
      for grant <- active,
          wider = wider(within.(grant), policy, gateway, target),
          do: {grant, wider}

    active = active -- Enum.map(wider, &elem(&1, 0))
    kept = policy.document |> kept(open, scope, active) |> fitted(open, policy[:wanted])
    requested = Enum.filter(open, &(&1.current_state == "requested"))
    built = Enum.map(requested, &{&1, build(within.(&1), policy.baseline, gateway, target)})
    entries = kept ++ Enum.flat_map(wider ++ built, &elem(&1, 1))

    entries =
      Enum.reduce(active, entries, &extended(within.(&1), &2, policy.baseline, gateway, target))

    lacks? = fn %{asked: asked} = grant ->
      not Enum.all?(asked, &holds?(%{"grants" => entries}, grant, &1))
    end

    unmet =
      for({grant, []} <- built, do: grant) ++
        Enum.filter(open, &(&1.current_state == "active" and lacks?.(within.(&1))))

    {entries, unmet}
  end

  # The entries with the projects that the agreement `grant` gets in addition. All
  # others stay as they are.
  defp extended(%{access: "changes", asked: [_ | _]} = grant, entries, baseline, gateway, target) do
    mine = entries_of(%{"grants" => entries}, grant)

    # Each by itself, so one that the baseline does not have yet delays no other.
    names =
      for name <- grant.asked,
          not holds?(%{"grants" => mine}, grant, name),
          build(%{grant | projects: [name]}, baseline, gateway, target) != [],
          do: name

    %{grant | projects: names}
    |> build(baseline, gateway, target)
    |> Enum.reduce(entries, &merge(&1, &2, grant))
  end

  defp extended(_grant, entries, _baseline, _gateway, _target), do: entries

  defp merge(new, entries, grant) do
    rest = &Map.drop(&1, ["id", "namespaces"])
    same? = &(entry_of?(&1["id"] || "", grant) and rest.(&1) == rest.(new))

    case Enum.find_index(entries, same?) do
      nil -> entries ++ [%{new | "id" => free(new["id"], entries, grant)}]
      at -> List.update_at(entries, at, &add(&1, new["namespaces"]))
    end
  end

  defp add(%{"namespaces" => names} = entry, more),
    do: %{entry | "namespaces" => names ++ (more -- names)}

  defp free(id, entries, grant) do
    taken = Enum.map(entries, & &1["id"])

    [id]
    |> Stream.concat(Stream.map(Stream.iterate(0, &(&1 + 1)), &"#{id(grant)}#{&1}"))
    |> Enum.find(&(&1 not in taken))
  end

  @doc """
  Only removes or narrows entries already in force. Never builds new or wider
  grants. A requested read stays if exOS has it (`taken?/4`), although the
  record cannot say so while another document can still arrive. Any other entry
  of a requested read goes. The read is asked for again once there is room.
  """
  @spec withdrawals(map(), [AgentGrant.t()], AgentGrants.scope(), String.t(), String.t()) ::
          [map()]
  def withdrawals(policy, open, scope, gateway, target) do
    stay =
      Enum.filter(open, &(&1.current_state == "active" or taken?(policy, &1, gateway, target)))

    policy.document |> kept(open, scope, stay) |> fitted(open, policy[:wanted])
  end

  # The entries for changes with the images and limits that the owner wants now.
  defp fitted(entries, _open, nil), do: entries

  defp fitted(entries, open, wanted) do
    agreements = Enum.filter(open, &(&1.access == "changes"))

    for %{"id" => id} = entry <- entries do
      case Enum.find(agreements, &entry_of?(id, &1)) do
        nil -> entry
        grant -> entry |> images(grant, wanted) |> limits(wanted)
      end
    end
  end

  defp images(%{"images" => images} = entry, grant, wanted) do
    kept = Enum.filter(images, &(&1 in wanted.images))
    more = if wanted.last, do: Enum.flat_map(grant.images, &(wanted.versions[&1] || [])), else: []
    %{entry | "images" => Enum.uniq(kept ++ more)}
  end

  defp images(entry, _grant, _wanted), do: entry

  # The change of the VM is the owner's confirmation of a higher limit.
  defp limits(%{"limits" => limits} = entry, %{last: true, limits: now}),
    do: %{entry | "limits" => Map.merge(limits, Map.take(now, Map.keys(limits)))}

  defp limits(%{"limits" => limits} = entry, %{limits: now}),
    do: %{entry | "limits" => ExOSBaselines.lower(limits, now)}

  defp limits(entry, _wanted), do: entry

  defp kept(document, open, scope, active) do
    ending = for grant <- open, ending?(grant), do: grant.principal
    closed = for grant <- open, name <- AgentGrants.closed(grant, scope), do: {grant, name}

    for entry <- grants(document),
        entry = keep(entry, active, ending),
        entry = narrowed(entry, closed, scope.open),
        do: entry
  end

  # The entries of a grant for reads, if the baseline now gives it something that
  # exOS does not have. What the same baseline took away is not in them.
  defp wider(%{access: "look"} = grant, policy, gateway, target) do
    grant = %{grant | projects: grant.projects ++ grant.asked}
    entries = build(grant, policy.baseline, gateway, target)
    has = entries_of(policy.document, grant)
    if pairs(entries) -- pairs(has) != [], do: entries
  end

  defp wider(_grant, _policy, _gateway, _target), do: nil

  defp keep(%{"id" => @prefix <> _ = id} = entry, active, _ending),
    do: if(Enum.any?(active, &entry_of?(id, &1)), do: entry)

  defp keep(%{"principals" => principals} = entry, _active, ending) do
    case Enum.reject(principals, &(&1 in ending)) do
      [] -> nil
      ^principals -> entry
      rest -> %{entry | "principals" => rest}
    end
  end

  # Without what the agents in it lost. The owner can have named several agents in
  # one entry. A project goes from it if it is closed, or if all of them lost it.
  # Otherwise the agent that lost it goes. An entry without any project or agent
  # allows nothing.
  defp narrowed(entry, closed, open) do
    %{"principals" => principals} = entry
    names = entry["namespaces"] || []

    lost =
      for {%{principal: principal}, name} <- closed,
          principal in principals and name in names,
          do: {principal, name}

    {gone, left} =
      Enum.split_with(lost, fn {_principal, name} ->
        name not in open or Enum.all?(principals, &({&1, name} in lost))
      end)

    names = Enum.reject(names, &List.keymember?(gone, &1, 1))
    principals = Enum.reject(principals, &List.keymember?(left, &1, 0))

    cond do
      lost == [] -> entry
      names == [] or principals == [] -> nil
      true -> Map.merge(entry, %{"namespaces" => names, "principals" => principals})
    end
  end

  defp entry_of?(id, grant), do: String.starts_with?(id, id(grant))

  # A client's name has no colon, so no name can be the start of another.
  defp id(%{access: access, principal: "agent:" <> name}), do: "#{@prefix}#{access}:#{name}:"

  # An owner agrees to changes in every project or in none. Reads are in each
  # project where the baseline allows all of them.
  defp build(%{access: "look"} = grant, baseline, gateway, target) do
    bounds = bounds(grant, baseline, gateway, target)
    {asking, free} = Enum.split_with(bounds, fn {bound, _} -> Permitted.asks?("look", bound) end)
    usable = pairs(entries(grant, free, target)) -- pairs(entries(grant, asking, target))

    projects =
      for project <- grant.projects,
          Enum.all?(grant.operations, &({&1, project} in usable)),
          do: project

    entries(%{grant | projects: projects}, free, target)
  end

  defp build(%{access: "changes"} = grant, baseline, gateway, target) do
    entries = entries(grant, bounds(grant, baseline, gateway, target), target)
    needed = for o <- grant.operations, p <- grant.projects, do: {o, p}
    if needed != [] and needed -- pairs(entries) == [], do: entries, else: []
  end

  # The baseline grants that exOS could use for it, with their places.
  defp bounds(grant, baseline, gateway, target) do
    for {bound, index} <- Enum.with_index(baseline["grants"] || []),
        Permitted.names?(bound, %{principal: grant.principal, gateway: gateway}),
        target in bound["targets"],
        grant.access != "look" or Permitted.unlimited?(bound),
        do: {bound, index}
  end

  defp entries(grant, bounds, target) do
    for {bound, index} <- bounds,
        entry = narrow(grant, bound, target),
        entry["operations"] != [] and entry["namespaces"] != [],
        do: Map.put(entry, "id", id(grant) <> Integer.to_string(index))
  end

  defp pairs(entries),
    do:
      for(e <- entries, o <- e["operations"], p <- e["namespaces"] || [], uniq: true, do: {o, p})

  defp narrow(%{access: "look"} = grant, bound, target),
    do: Map.put(common(grant, bound, target), "approval", bound["approval"])

  defp narrow(%{access: "changes"} = grant, bound, target) do
    bound
    |> Map.delete("new_principals")
    |> Map.merge(common(grant, bound, target))
    |> Map.put("approval", "always")
  end

  defp common(grant, bound, target) do
    %{
      "principals" => [grant.principal],
      "targets" => [target],
      "operations" => Enum.filter(grant.operations, &(&1 in bound["operations"])),
      "namespaces" => Enum.filter(grant.projects, &(&1 in (bound["namespaces"] || [])))
    }
  end

  @doc """
  The complete next document for `host` (`Macus.ExOS.Policy.host/1`), with
  `entries` as its grants.
  """
  @spec document(map(), [map()], pos_integer(), String.t()) :: map()
  def document(policy, entries, revision, host) do
    base =
      policy.document ||
        %{
          "format" => "exos-policy/1",
          "kind" => "owner_grants",
          "issuer" => Agent.owner_principal(),
          "target" => host
        }

    Map.merge(base, %{"grants" => entries, "revision" => revision})
  end

  @doc """
  Names the owner for creates in the agent projects and for the target's activity.
  Also applies after the last agent leaves. Never copy the baseline wholesale:
  each addition must fit in one selector and must grant nothing to anyone else.

  Existing selectors have no IDs, and the owner may have written the same. `own`
  are the projects for which Macus wrote one in this document
  (`Macus.Store.PolicyChanges.approvers/2`), one for each project. Only these can
  go, each once, when the project is not in `projects` any more. All others stay
  intact. Returns the document and its own projects, to be recorded with it.
  """
  @spec with_owner(map(), map(), [String.t()], String.t(), [String.t()]) ::
          {map(), [String.t()]}
  def with_owner(document, baseline, projects, target, own \\ []) do
    owner = owner(target)
    approver = Map.delete(approver("", target), "namespaces")
    closed = own -- projects
    document = Enum.reduce(closed, document, &without(&2, approver(&1, target)))
    existing = Map.get(document, "approvers", [])
    named = Enum.filter(existing, &covers?(&1, approver))
    bounds = Enum.filter(Map.get(baseline, "approvers", []), &covers?(&1, approver))

    add =
      for name <- projects -- Enum.flat_map(named, & &1["namespaces"]),
          Enum.any?(bounds, &(name in &1["namespaces"])),
          do: name

    document = append(document, "approvers", Enum.map(add, &approver(&1, target)))
    reader? = fn doc -> Enum.any?(Map.get(doc, "operator_readers", []), &covers?(&1, owner)) end

    document =
      if reader?.(baseline) and not reader?.(document),
        do: append(document, "operator_readers", [owner]),
        else: document

    {document, (own -- closed) ++ add}
  end

  defp owner(target), do: %{"principals" => [Agent.owner_principal()], "targets" => [target]}

  defp approver(project, target) do
    Map.merge(owner(target), %{
      "operations" => ["incus_instance_create"],
      "namespaces" => [project]
    })
  end

  # Takes one out. The owner can have written the same one again.
  defp without(document, approver),
    do: Map.update(document, "approvers", [], &List.delete(&1, approver))

  defp covers?(bound, selector) do
    Enum.all?(selector, fn {field, [value]} -> value in bound[field] end)
  end

  defp append(document, _, []), do: document
  defp append(document, key, rows), do: Map.update(document, key, rows, &(&1 ++ rows))

  @doc "The grants of an owner grants document, or none."
  @spec grants(map() | nil) :: [map()]
  def grants(nil), do: []
  def grants(%{"grants" => grants}), do: grants

  @doc """
  The document in canonical JSON: sorted keys, no spaces. exOS computes the
  digest over this form. Its documents have only strings, integers, lists and
  objects with ASCII keys, for which this is RFC 8785.
  """
  @spec encode(map()) :: binary()
  def encode(document), do: document |> ordered() |> Jason.encode!()

  defp ordered(%{} = map),
    do:
      map
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> {key, ordered(value)} end)
      |> Jason.OrderedObject.new()

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value

  @doc "The digest exOS gives the document."
  @spec digest(map()) :: String.t()
  def digest(document),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, encode(document)), case: :lower)
end
