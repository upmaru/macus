# From server, with a trusted exOS checkout:
# MIX_ENV=test mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
# Load just the policy code in this VM. Neither application starts.
# The creates are planned over a private socket against a scripted Incus.
[source] = System.argv()

for file <-
      ~w(canonical_json policy/request policy/grant policy/document policy/containment policy/approval policy) do
  Code.require_file(Path.join([source, "lib/exos", file <> ".ex"]))
end

{:ok, _} = Application.ensure_all_started(:cowboy)
ExUnit.start()

defmodule Macus.PolicyCheck do
  use ExUnit.Case

  alias ExOS.Policy
  alias ExOS.Policy.{Approval, Containment, Document, Grant, Request}
  alias Macus.ExOS.{Baseline, OwnerGrants, Permitted}
  alias Macus.TestSupport.{ExOSCore, ExOSPolicy, PlannedCreates}
  alias Opsmaru.Incus.Operations.InstancePlan

  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"

  test "exOS accepts the recovery documents and the next owner grants" do
    check(ExOSCore.baseline())
  end

  test "a baseline with three projects still gives the agent only its own" do
    check(ExOSPolicy.baseline())
  end

  test "the approver and operator grants are independent even after the last agent leaves" do
    target = ExOSCore.target()
    baseline = ExOSPolicy.baseline()
    [selector] = baseline["approvers"]
    selectors = for name <- ["agents", "builds"], do: %{selector | "namespaces" => [name]}
    baseline = %{baseline | "approvers" => selectors}
    {:ok, bounds} = Document.parse(JSON.encode!(baseline))

    owner =
      ExOSCore.owner_grants()
      |> Map.drop(["approvers", "operator_readers"])
      |> with_owner(baseline, ["agents", "builds", "other"], target)

    assert owner["approvers"] == selectors
    assert owner["grants"] == []
    assert owner == with_owner(owner, baseline, ["agents", "builds"], target)

    for {document, waiting, ended} <- [
          {owner, true, true},
          {Map.delete(owner, "operator_readers"), true, false},
          {Map.delete(owner, "approvers"), false, true}
        ] do
      {:ok, parsed} = Document.parse(OwnerGrants.encode(document))
      assert [] == Containment.excess(parsed, bounds)
      {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, parsed])

      # ExOS.Journal.Visibility uses the approver for a pending preview and
      # the target operator for another principal's execution after its end.
      names = Policy.approver_namespaces(effective, "macus:owner", target)
      assert names == if(waiting, do: %{@create => ["agents", "builds"]}, else: %{})
      assert Policy.operator_reader?(effective, "macus:owner", target) == ended
      refute Policy.operator_reader?(effective, "macus:owner", ExOSCore.host())
    end
  end

  test "without projects the owner can read the outcome but cannot approve a projectless write" do
    target = ExOSCore.target()
    baseline = ExOSCore.baseline()

    owner =
      ExOSCore.owner_grants()
      |> Map.drop(["approvers", "operator_readers"])
      |> with_owner(baseline, [], target)

    {:ok, bounds} = Document.parse(JSON.encode!(baseline))
    {:ok, parsed} = Document.parse(OwnerGrants.encode(owner))
    {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, parsed])
    agent = %{gateway: "macus", target: target, principal: "agent:look"}
    refute Policy.approver?(effective, "macus:owner", read(agent, @create))
    assert Policy.operator_reader?(effective, "macus:owner", target)
  end

  test "a retained selector keeps the baseline open until its author removes it" do
    baseline = ExOSPolicy.baseline()
    [selector] = baseline["approvers"]
    kept = %{selector | "namespaces" => ["agents", "builds"]}
    original = %{ExOSCore.owner_grants() | "approvers" => [kept]}
    owner = with_owner(original, baseline, ["agents"], ExOSCore.target())
    assert owner == original
    {:ok, parsed} = Document.parse(OwnerGrants.encode(owner))
    {:ok, bounds} = Document.parse(JSON.encode!(baseline))
    assert Containment.excess(parsed, bounds) == []

    # A premature shrink would prevent exOS from accepting even an unrelated edit.
    for {section, fields} <- [{"approvers", [:namespaces]}, {"operator_readers", [:targets]}] do
      narrow =
        case section do
          "approvers" ->
            %{baseline | "approvers" => [%{selector | "namespaces" => ["agents"]}]}

          "operator_readers" ->
            update_in(baseline, [section, Access.at(0), "targets"], fn _ -> [ExOSCore.host()] end)
        end

      {:ok, smaller} = Document.parse(JSON.encode!(narrow))
      assert Containment.excess(parsed, smaller) == [%{entry: section <> "/0", fields: fields}]
    end
  end

  # exOS answers with `policy_outside_baseline` for whatever its containment finds.
  test "exOS takes entries for the owner that fit, and none beyond the baseline" do
    target = ExOSCore.target()
    baseline = written(["agents"], [PlannedCreates.listed()])
    {:ok, bounds} = Document.parse(baseline.bytes)
    [approver] = JSON.decode!(baseline.bytes)["approvers"]
    [reader] = JSON.decode!(baseline.bytes)["operator_readers"]
    empty = %{ExOSCore.owner_grants() | "grants" => []}
    empty = Map.drop(empty, ["approvers", "operator_readers"])

    for {section, entry, fields} <- [
          {"approvers", approver, []},
          {"approvers", %{approver | "namespaces" => ["agents", "builds"]}, [:namespaces]},
          {"approvers", %{approver | "targets" => [target, "x"]}, [:targets]},
          {"approvers", %{approver | "principals" => ["agent:look"]}, [:principals]},
          {"approvers", %{approver | "operations" => ["incus_instance_delete"]}, [:operations]},
          {"operator_readers", reader, []},
          {"operator_readers", %{reader | "targets" => [target, "x"]}, [:targets]},
          {"operator_readers", %{reader | "principals" => ["agent:look"]}, [:principals]}
        ] do
      {:ok, owner} = Document.parse(OwnerGrants.encode(Map.put(empty, section, [entry])))
      excess = if fields == [], do: [], else: [%{entry: section <> "/0", fields: fields}]
      assert {entry, Containment.excess(owner, bounds)} == {entry, excess}
    end
  end

  test "each step after a project is closed is a document that exOS takes" do
    target = ExOSCore.target()
    images = [PlannedCreates.listed()]
    [wide, narrow] = for names <- [["agents", "builds"], ["agents"]], do: written(names, images)
    [wide, narrow] = for %{bytes: bytes} <- [wide, narrow], do: elem(Document.parse(bytes), 1)
    baseline = JSON.decode!(written(["agents", "builds"], images).bytes)
    empty = %{ExOSCore.owner_grants() | "grants" => []}
    empty = Map.drop(empty, ["approvers", "operator_readers"])

    grants =
      for {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
        %Macus.Access.Grant{
          principal: "agent:claude",
          access: access,
          operations: operations,
          projects: ["agents", "builds"],
          current_state: "requested"
        }
      end

    policy = %{status: "active", baseline: baseline, document: empty}
    both = ["agents", "builds"]
    scope = %{open: both, own: %{"agent:claude" => both}}
    first = applied(policy, grants, scope, 2)
    {first, own} = OwnerGrants.with_owner(first.document, baseline, both, target, [])
    assert own == both

    # Closed. The owner grants get narrower first, with the earlier baseline.
    held = Enum.map(grants, &%{&1 | current_state: "active"})
    scope = %{open: ["agents"], own: %{"agent:claude" => ["agents"]}}
    second = applied(%{policy | document: first}, held, scope, 3)
    {second, own} = OwnerGrants.with_owner(second.document, baseline, ["agents"], target, own)
    assert own == ["agents"]

    parsed =
      for document <- [first, second], do: elem(Document.parse(OwnerGrants.encode(document)), 1)

    [before, later] = parsed
    assert Containment.excess(before, wide) == []
    assert Containment.excess(later, wide) == []
    assert Containment.excess(later, narrow) == []
    # The other order is what exOS refuses, for each entry with the project.
    refused = Enum.map(Containment.excess(before, narrow), & &1.entry)
    assert "approvers/1" in refused
    assert length(refused) == 3

    # The project and nothing else is what keeps the baseline.
    assert Map.keys(OwnerGrants.names(first, both, target)["projects"]) == both
    assert Map.keys(OwnerGrants.names(second, own, target)["projects"]) == ["agents"]

    # A create that waited in the other project can be approved after every step.
    for {bounds, owner} <- [{wide, before}, {wide, later}, {narrow, later}] do
      {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, owner])
      agent = %{gateway: "macus", target: target, principal: "agent:claude"}

      for {project, there?} <- [{"agents", true}, {"builds", owner == before}] do
        request = %{read(agent, @create) | namespace: project}
        assert Policy.approver?(effective, "macus:owner", request) == there?
        granted = Policy.granted_namespaces(effective, agent, @create)
        assert project in granted == there?
      end
    end
  end

  # Task 2.5 of `deliver-exos-baseline`. The entry is from before each change, and exOS
  # has the baseline from after it, as with a restored data disk.
  test "exOS refuses an entry from before and takes the narrower one of Macus" do
    target = "vz-1"
    [old, new, other] = for letter <- ~w(a b c), do: String.duplicate(letter, 64)
    both = ["agents", "builds"]
    before = JSON.decode!(written(both, [old, new]).bytes)
    empty = %{ExOSCore.owner_grants() | "grants" => []}
    empty = Map.drop(empty, ["approvers", "operator_readers"])

    grants =
      for {access, operations, images} <- [
            {"look", @reads, []},
            {"changes", [@create], ["debian/13"]}
          ] do
        %Macus.Access.Grant{
          principal: "agent:claude",
          access: access,
          operations: operations,
          projects: both,
          images: images,
          current_state: "requested"
        }
      end

    wanted = fn baseline ->
      creates = Enum.at(baseline["grants"], 1)

      %{
        images: creates["images"],
        versions: %{"debian/13" => creates["images"]},
        names: Map.new([old, new, other], &{&1, ["debian/13"]}),
        limits: creates["limits"],
        last: true
      }
    end

    policy = %{status: "active", baseline: before, document: empty, wanted: wanted.(before)}
    scope = &%{open: &1, own: %{"agent:claude" => &1}}
    first = applied(policy, grants, scope.(both), 2)
    held = Enum.map(grants, &%{&1 | current_state: "active"})
    {:ok, owner} = Document.parse(OwnerGrants.encode(first.document))
    smaller = &update_in(&1, ["grants", Access.at(1), "limits"], fn l -> %{l | "cpu" => 1} end)

    for {name, after_it, projects, refused} <- [
          {"a closed project", JSON.decode!(written(["agents"], [old, new]).bytes), ["agents"],
           2},
          {"a removed image", JSON.decode!(written(both, [new]).bytes), both, 1},
          {"an updated image", JSON.decode!(written(both, [new, other]).bytes), both, 1},
          {"a smaller VM", smaller.(before), both, 1},
          {"all of it", smaller.(JSON.decode!(written(["agents"], [other]).bytes)), ["agents"], 2}
        ] do
      {:ok, bounds} = Document.parse(OwnerGrants.encode(after_it))
      excess = Containment.excess(owner, bounds)
      assert {name, length(excess)} == {name, refused}
      ids = for %{entry: "grants/" <> id} <- excess, do: id
      now = %{first | baseline: after_it, wanted: wanted.(after_it)}
      now = Map.put(now, :not_permitted, ids)
      changes = List.last(held)
      assert {:narrow, _} = OwnerGrants.standing(now, changes, scope.(projects), "macus", target)

      second = applied(now, held, scope.(projects), 3)
      {:ok, narrower} = Document.parse(OwnerGrants.encode(second.document))
      assert {name, Containment.excess(narrower, bounds)} == {name, []}
      # It names the agent, and the baseline names nobody.
      {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, narrower])
      agent = %{gateway: "macus", target: target, principal: "agent:claude"}
      assert Policy.granted_namespaces(effective, agent, @create) == projects
      assert Enum.all?(after_it["grants"], &(&1["principals"] == []))
      others = %{agent | principal: "agent:other"}
      assert Policy.granted_namespaces(effective, others, @create) == []
      # Nor does it go beyond the old one, except for the version that replaces.
      [_, entry] = second.document["grants"]
      [_, earlier] = first.document["grants"]
      assert entry["namespaces"] == projects

      assert entry["images"] -- earlier["images"] ==
               after_it |> images_of() |> Kernel.--([old, new])

      for {limit, most} <- entry["limits"], do: assert(most <= earlier["limits"][limit])
      # And there is nothing more to do.
      again = Map.put(second, :not_permitted, [])
      assert {:held, _} = OwnerGrants.standing(again, changes, scope.(projects), "macus", target)
    end
  end

  defp images_of(baseline), do: Enum.at(baseline["grants"], 1)["images"]

  test "exOS accepts the baseline that Macus writes, for no project, one and several" do
    for projects <- [[], ["agents"], ["agents", "builds"], for(n <- 1..64, do: "p#{n}")],
        images <- [[], [PlannedCreates.listed()]] do
      baseline = written(projects, images)
      assert {:ok, parsed} = Document.parse(baseline.bytes)
      assert {parsed.kind, parsed.issuer, parsed.target} == {:baseline, "macus", "vz"}
      # Exactly the bytes that exOS makes of it itself.
      assert parsed.digest == baseline.digest
      document = JSON.decode!(baseline.bytes)
      assert {:ok, baseline.bytes} == ExOS.CanonicalJSON.encode(document)
      assert Policy.open_namespaces(parsed, "vz-1", @create) == Enum.sort(projects)

      owner =
        %{ExOSCore.owner_grants() | "grants" => []}
        |> Map.drop(["approvers", "operator_readers"])
        |> with_owner(document, projects, "vz-1")

      {:ok, owner} = Document.parse(OwnerGrants.encode(owner))
      assert Containment.excess(owner, parsed) == []
      {:ok, effective} = Policy.compose(:baseline, "fixture", [parsed, owner])

      assert Policy.approver_namespaces(effective, "macus:owner", "vz-1") ==
               if(projects == [], do: %{}, else: %{@create => Enum.sort(projects)})

      assert Policy.operator_reader?(effective, "macus:owner", "vz-1")
    end
  end

  test "the grants that Macus writes for an agent fit into its baseline" do
    baseline = written(["agents", "builds"], [PlannedCreates.listed()])
    check(JSON.decode!(baseline.bytes))
  end

  test "exOS refuses that baseline once it is broken" do
    baseline = JSON.decode!(written(["agents"], [PlannedCreates.listed()]).bytes)
    creates = &update_in(baseline, ["grants", Access.at(1)], &1)

    for {name, broken} <- [
          {"an old field",
           creates.(&(&1 |> Map.delete("namespaces") |> Map.put("projects", ["agents"])))},
          {"an unknown field", Map.put(baseline, "note", "x")},
          {"a wildcard", creates.(&Map.put(&1, "namespaces", ["*"]))},
          {"a short fingerprint", creates.(&Map.put(&1, "images", ["a1"]))},
          {"a repeated value", creates.(&Map.put(&1, "device_types", ["disk", "disk"]))},
          {"no owner", Map.delete(baseline, "owners")},
          {"a limit of zero", creates.(&put_in(&1, ["limits", "cpu"], 0))},
          {"an incomplete capacity",
           update_in(baseline, ["capacity", Access.at(0)], &Map.delete(&1, "disk_bytes"))},
          {"an owner that an agent could be",
           creates.(&put_in(&1, ["new_principals", Access.at(0), "prefix"], "macus:"))},
          {"`normal` without a capacity",
           creates.(&Map.put(&1, "approval", "normal")) |> Map.delete("capacity")}
        ] do
      assert {name, {:error, :policy_malformed}} ==
               {name, Document.parse(OwnerGrants.encode(broken))}
    end
  end

  test "exOS decides about each planned create as design decision 2 names it" do
    root = Path.join("/private/tmp", "macus-plan-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    baseline = written(["agents"], [PlannedCreates.listed()])
    {:ok, bounds} = Document.parse(baseline.bytes)
    document = JSON.decode!(baseline.bytes)
    policy = %{status: "active", baseline: document, document: nil}

    agreed = %Macus.Access.Grant{
      principal: "agent:claude",
      access: "changes",
      operations: [@create],
      projects: ["agents"],
      current_state: "requested"
    }

    scope = %{open: ["agents"], own: %{"agent:claude" => ["agents"]}}
    {[_] = entries, []} = OwnerGrants.next(policy, [agreed], scope, "macus", "vz-1")

    owner =
      policy
      |> OwnerGrants.document(entries, 1, "vz")
      |> with_owner(document, ["agents"], "vz-1")

    {:ok, owner} = Document.parse(OwnerGrants.encode(owner))
    assert Containment.excess(owner, bounds) == []
    {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, owner])

    for {name, planned} <- PlannedCreates.cases() do
      effects = effects!(root, planned)
      refused = PlannedCreates.refused(planned)
      request = create(effects)
      creates = Enum.at(bounds.grants, 1)

      assert {name, refused} == {name, Map.new(Grant.violations(creates, request))}
      # The unit tests use this copy of exOS's rules.
      assert refused == PlannedCreates.violations(effects, Enum.at(document["grants"], 1))

      if refused == %{} do
        # It fits, and still nothing runs before the owner has approved exactly it.
        assert {:approval_required, %{settings: []}} = Policy.evaluate(effective, request, nil, 1)

        approval = %Approval{
          installation: "fixture",
          approver: "macus:owner",
          principal: request.principal,
          target: request.target,
          generation: nil,
          operation: request.operation,
          plan_digest: request.plan_digest,
          expires_at: 2
        }

        assert {:allow, %{approver: "macus:owner"}} =
                 Policy.evaluate(effective, request, approval, 1)
      else
        assert {:deny, %{reason: :not_granted, layer: :baseline}} =
                 Policy.evaluate(effective, request, nil, 1)
      end

      IO.puts("  #{name}: #{if refused == %{}, do: "fits", else: inspect(refused)}")
    end
  end

  test "two agents have different projects, and another one of either changes nothing else" do
    target = ExOSCore.target()
    {:ok, bounds} = Document.parse(JSON.encode!(ExOSPolicy.baseline()))

    grants =
      for {name, project} <- [{"claude", "agents"}, {"codex", "builds"}],
          {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
        %Macus.Access.Grant{
          principal: "agent:" <> name,
          access: access,
          operations: operations,
          projects: [project],
          current_state: "active"
        }
      end

    own = %{"agent:claude" => ["agents"], "agent:codex" => ["builds"]}
    scope = %{open: ["agents", "builds"], own: own}
    empty = Map.put(ExOSCore.owner_grants(), "grants", [])
    policy = %{status: "active", baseline: ExOSPolicy.baseline(), document: empty}
    asked = Enum.map(grants, &%{&1 | current_state: "requested"})
    first = applied(policy, asked, scope, 2)
    assert allowed(first, bounds, target) == own

    # Another project of one agent. The entries of the other stay byte for byte.
    more = put_in(scope.own["agent:claude"], ["agents", "builds"])

    asked =
      for grant <- grants,
          do: if(grant.principal == "agent:claude", do: %{grant | asked: ["builds"]}, else: grant)

    second = applied(first, asked, more, 3)
    assert allowed(second, bounds, target) == more.own

    of = fn policy, name ->
      Enum.filter(policy.document["grants"], &(name in &1["principals"]))
    end

    assert JSON.encode!(of.(first, "agent:codex")) == JSON.encode!(of.(second, "agent:codex"))

    # It loses the first one again, which nobody else has.
    held = for grant <- asked, do: %{grant | projects: grant.projects ++ grant.asked, asked: []}
    less = put_in(scope.own["agent:claude"], ["builds"])
    third = applied(second, held, less, 4)
    assert allowed(third, bounds, target) == less.own
  end

  # Task 1.5 of `add-agent-repo-projects`, in the order of design decision 4. What the
  # policy has at each step follows from `Macus.Access.Projects.list/1`.
  for closes? <- [false, true] do
    title = if closes?, do: ", also while another one closes", else: ""

    test "exOS takes each step of an opening and gives it to one agent at the last#{title}" do
      closes? = unquote(closes?)
      root = Path.join("/private/tmp", "macus-open-#{System.unique_integer([:positive])}")
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      target = ExOSCore.target()
      images = [PlannedCreates.listed()]
      both = ["agents", "builds"]
      kept = if closes?, do: ["agents"], else: both
      bounds = &(&1 |> written(images) |> Map.fetch!(:bytes) |> JSON.decode!())
      empty = Map.drop(ExOSCore.owner_grants(), ["approvers", "operator_readers"])
      policy = %{status: "active", baseline: bounds.(both), document: %{empty | "grants" => []}}

      asked =
        for {name, projects} <- [{"claude", both}, {"codex", ["agents"]}],
            {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
          %Macus.Access.Grant{
            principal: "agent:" <> name,
            access: access,
            operations: operations,
            projects: projects,
            current_state: "requested"
          }
        end

      scope = &%{open: &1, own: %{"agent:claude" => &1, "agent:codex" => ["agents"]}}
      {first, own} = owned(applied(policy, asked, scope.(both), 2), both, target, [])

      # Another project closes: that leaves the owner grants first, and stays in the
      # baseline until then.
      held = Enum.map(asked, &%{&1 | current_state: "active"})
      {second, own} = owned(applied(first, held, scope.(kept), 3), kept, target, own)

      # The certificate covers the new one, so the baseline gets it, and then the grants.
      held = for grant <- held, do: %{grant | projects: grant.projects -- (both -- kept)}
      third = %{second | baseline: bounds.(Enum.sort(["macus" | kept]))}

      more =
        for grant <- held,
            do:
              if(grant.principal == "agent:claude", do: %{grant | asked: ["macus"]}, else: grant)

      open = Enum.sort(["macus" | kept])
      {last, _own} = owned(applied(third, more, scope.(open), 4), open, target, own)

      # The other order is what exOS refuses.
      {:ok, early} = Document.parse(OwnerGrants.encode(last.document))
      {:ok, before} = Document.parse(JSON.encode!(second.baseline))
      assert [_ | _] = Containment.excess(early, before)

      effects = effects!(root, %{input: %{"project" => "macus"}})
      request = create(effects)
      codex = %{request | principal: "agent:codex"}

      entries = fn policy -> Enum.filter(policy.document["grants"], &of?(&1, "agent:codex")) end

      for policy <- [first, second, third, last] do
        {:ok, bounds} = Document.parse(JSON.encode!(policy.baseline))
        {:ok, owner} = Document.parse(OwnerGrants.encode(policy.document))
        assert Containment.excess(owner, bounds) == []
        {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, owner])
        agents = %{"agent:claude" => if(policy == first, do: both, else: kept)}
        agents = if policy == last, do: %{"agent:claude" => open}, else: agents
        agents = Map.put(agents, "agent:codex", ["agents"])
        assert allowed(policy, bounds, target) == agents

        # A create that waits in another project can be approved at every step.
        waits = %{request | namespace: "agents"}
        assert Policy.approver?(effective, "macus:owner", waits)
        assert {:approval_required, _} = Policy.evaluate(effective, waits, nil, 1)

        # One in the new project gets that far only at the last step, for its agent.
        assert {:deny, _} = Policy.evaluate(effective, codex, nil, 1)
        answer = Policy.evaluate(effective, request, nil, 1)

        if policy == last,
          do: assert({:approval_required, _} = answer),
          else: assert({:deny, _} = answer)

        # Byte for byte.
        assert JSON.encode!(entries.(policy)) == JSON.encode!(entries.(first))
      end
    end
  end

  defp of?(grant, principal), do: principal in grant["principals"]

  # With Macus's own entries for the approver, and the projects that they have.
  defp owned(policy, projects, target, own) do
    {document, own} =
      OwnerGrants.with_owner(policy.document, policy.baseline, projects, target, own)

    {%{policy | document: document}, own}
  end

  # Without entries of its own in it yet.
  defp with_owner(document, baseline, projects, target),
    do: document |> OwnerGrants.with_owner(baseline, projects, target) |> elem(0)

  defp applied(policy, grants, scope, revision) do
    assert {entries, []} = OwnerGrants.next(policy, grants, scope, "macus", ExOSCore.target())
    %{policy | document: OwnerGrants.document(policy, entries, revision, ExOSCore.host())}
  end

  # What exOS allows each agent, the same for its reads and for a create.
  defp allowed(policy, bounds, target) do
    {:ok, owner} = Document.parse(OwnerGrants.encode(policy.document))
    assert Containment.excess(owner, bounds) == []
    {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, owner])

    for name <- ["agent:claude", "agent:codex"], into: %{} do
      agent = %{gateway: "macus", target: target, principal: name}
      projects = Policy.granted_namespaces(effective, agent, @create)
      for op <- @reads, do: assert(Policy.namespaces(effective, read(agent, op), 1) == projects)
      {name, projects}
    end
  end

  defp effects!(root, planned) do
    {input, opts} = PlannedCreates.start!(root, planned)
    assert {:ok, %{"effects" => effects}} = InstancePlan.prepare(input, opts)
    effects
  end

  defp written(projects, images) do
    {:ok, baseline} =
      Baseline.build(
        %{
          host: %{host: ExOSCore.host(), target: ExOSCore.target(), gateway: "macus"},
          vm: %{cpus: 4, memory_bytes: 4_294_967_296, disk_bytes: 34_359_738_368},
          projects: projects,
          images: images
        },
        7
      )

    baseline
  end

  # As `ExOS.Providers.Writes` puts the effects of a plan into the policy's terms.
  defp create(effects) do
    plan = %{
      plan_digest: "sha256:" <> String.duplicate("0", 64),
      namespace: effects["project"],
      image: %{
        remote: effects["image"]["remote"],
        fingerprint: effects["image"]["fingerprint"]
      },
      instance_type: effects["instance_type"],
      profiles: effects["profiles"],
      networks: effects["networks"],
      config: for(c <- effects["config"], do: %{key: c["key"], restricted: c["restricted"]}),
      devices:
        for d <- effects["devices"] do
          %{type: d["type"], host_path: d["host_path"], restricted: d["restricted"]}
        end,
      limits: effects["limits"]
    }

    assert Request.plan?(plan)

    struct!(
      Request,
      Map.merge(plan, %{
        gateway: "macus",
        principal: "agent:claude",
        scopes: ["incus.read", "incus.write"],
        required_scopes: ["incus.write"],
        target: "vz-1",
        operation: @create
      })
    )
  end

  defp check(baseline) do
    owner = ExOSCore.owner_grants()
    host = ExOSCore.host()
    target = ExOSCore.target()
    assert host != target
    assert baseline["target"] == host
    assert owner["target"] == host
    assert {:ok, bounds} = Document.parse(JSON.encode!(baseline))
    assert {:ok, initial} = Document.parse(JSON.encode!(owner))
    assert [] == Containment.excess(initial, bounds)

    caller = %{gateway: "macus", target: target, principal: "agent:look"}
    policy = %{status: "active", baseline: baseline, document: owner}

    requested =
      for {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
        %Macus.Access.Grant{
          principal: caller.principal,
          access: access,
          operations: operations,
          projects: ["agents"]
        }
      end

    scope = %{open: ["agents"], own: %{caller.principal => ["agents"]}}
    assert {entries, []} = OwnerGrants.next(policy, requested, scope, caller.gateway, target)

    next =
      policy
      |> OwnerGrants.document(entries, 2, host)
      |> with_owner(baseline, ["agents"], target)

    assert next["approvers"] == owner["approvers"]
    assert next["operator_readers"] == owner["operator_readers"]
    assert {:ok, parsed} = Document.parse(OwnerGrants.encode(next))
    assert parsed.digest == OwnerGrants.digest(next)
    assert [] == Containment.excess(parsed, bounds)
    assert {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, parsed])

    assert %{@create => ["agents"]} ==
             Policy.approver_namespaces(effective, "macus:owner", target)

    assert Policy.operator_reader?(effective, "macus:owner", target)
    refute Policy.operator_reader?(effective, "macus:owner", host)
    policy = %{policy | document: next}

    for {agent, expected} <- [{caller, ["agents"]}, {%{caller | principal: "agent:other"}, []}] do
      for operation <- @reads do
        assert Policy.namespaces(effective, read(agent, operation), 1) == expected
      end

      assert Permitted.projects(policy, "look", agent, @reads) == expected
      assert Policy.granted_namespaces(effective, agent, @create) == expected
      assert Permitted.projects(policy, "changes", agent, [@create]) == expected
    end

    for document <- [baseline, next], section <- ["grants", "approvers"] do
      old =
        update_in(document, [section, Access.at(0)], fn entry ->
          {names, rest} = Map.pop!(entry, "namespaces")
          Map.put(rest, "projects", names)
        end)

      assert {:error, :policy_malformed} = Document.parse(OwnerGrants.encode(old))
    end
  end

  defp read(agent, operation) do
    %Request{
      gateway: agent.gateway,
      principal: agent.principal,
      target: agent.target,
      operation: operation,
      scopes: ["incus.read"],
      required_scopes: ["incus.read"],
      namespace: nil,
      plan_digest: nil,
      image: nil,
      instance_type: nil,
      profiles: [],
      networks: [],
      config: [],
      devices: [],
      limits: %{}
    }
  end
end
