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
    next = OwnerGrants.document(policy, entries, 2, host)
    assert next["approvers"] == owner["approvers"]
    assert {:ok, parsed} = Document.parse(OwnerGrants.encode(next))
    assert parsed.digest == OwnerGrants.digest(next)
    assert [] == Containment.excess(parsed, bounds)
    assert {:ok, effective} = Policy.compose(:baseline, "fixture", [bounds, parsed])

    assert %{@create => ["agents"]} ==
             Policy.approver_namespaces(effective, "macus:owner", target)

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
