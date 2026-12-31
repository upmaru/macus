# From server, with a trusted exOS checkout:
# MIX_ENV=test mix run --no-start ../Integration/scripts/check-exos-policy.exs /path/to/exos
# Load just the policy code in this VM. Neither application starts.
[source] = System.argv()

for file <-
      ~w(canonical_json policy/request policy/grant policy/document policy/containment policy/approval policy) do
  Code.require_file(Path.join([source, "lib/exos", file <> ".ex"]))
end

ExUnit.start()

defmodule Macus.PolicyCheck do
  use ExUnit.Case

  alias ExOS.Policy
  alias ExOS.Policy.{Containment, Document, Request}
  alias Macus.ExOS.{OwnerGrants, Permitted}
  alias Macus.Store.AgentGrant
  alias Macus.TestSupport.{ExOSCore, ExOSPolicy}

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
      |> OwnerGrants.with_owner(baseline, ["agents", "builds", "other"], target)

    assert owner["approvers"] == selectors
    assert owner["grants"] == []
    assert owner == OwnerGrants.with_owner(owner, baseline, ["agents", "builds"], target)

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
      |> OwnerGrants.with_owner(baseline, [], target)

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
    owner = OwnerGrants.with_owner(original, baseline, ["agents"], ExOSCore.target())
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
        %AgentGrant{
          principal: caller.principal,
          access: access,
          operations: operations,
          projects: ["agents"]
        }
      end

    assert {entries, []} = OwnerGrants.next(policy, requested, ["agents"], caller.gateway, target)

    next =
      policy
      |> OwnerGrants.document(entries, 2, host)
      |> OwnerGrants.with_owner(baseline, ["agents"], target)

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
