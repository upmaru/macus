defmodule Macus.ExOS.BaselineTest do
  use ExUnit.Case, async: true

  alias Macus.ExOS.{Baseline, OwnerGrants, Permitted}
  alias Macus.Store.AgentGrant

  @gib 1_073_741_824
  @image String.duplicate("a1", 32)
  @other String.duplicate("b2", 32)
  @host %{host: "vz", target: "vz-1", gateway: "macus"}
  @vm %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib}
  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"

  defp build(values, revision \\ 7) do
    %{host: @host, vm: @vm, projects: ["agents"], images: [@image]}
    |> Map.merge(values)
    |> Baseline.build(revision)
  end

  defp document(values) do
    assert {:ok, baseline} = build(values)
    Jason.decode!(baseline.bytes)
  end

  defp grant(document, id), do: Enum.find(document["grants"], &(&1["id"] == id))

  test "the default VM, two projects and one image give exactly these bytes" do
    any = ~s("new_principals":[{"gateway":"macus","prefix":"agent:"}])

    bytes =
      ~s({"approvers":[{"namespaces":["agents","builds"],"operations":["incus_instance_create"],) <>
        ~s("principals":["macus:owner"],"targets":["vz-1"]}],) <>
        ~s("capacity":[{"disk_bytes":25769803776,"keep_free_disk_bytes":4294967296,) <>
        ~s("keep_free_memory_bytes":536870912,"memory_bytes":3221225472,"target":"vz-1"}],) <>
        ~s("format":"exos-policy/1","grants":[{"approval":"restricted","id":"reads",) <>
        ~s("namespaces":["agents","builds"],#{any},) <>
        ~s("operations":["incus_instance_get","incus_instance_list","incus_instance_state_get"],) <>
        ~s("principals":[],"targets":["vz-1"]},{"approval":"always",) <>
        ~s("config_keys":["limits.cpu","limits.memory"],"device_types":["disk","nic"],) <>
        ~s("id":"creates","image_remotes":["local"],"images":["#{@image}"],) <>
        ~s("instance_types":["container"],) <>
        ~s("limits":{"cpu":4,"disk_bytes":25769803776,"memory_bytes":3221225472},) <>
        ~s("namespaces":["agents","builds"],"networks":["incusbr0"],#{any},) <>
        ~s("operations":["incus_instance_create"],"principals":[],"profiles":["default"],) <>
        ~s("targets":["vz-1"]}],"issuer":"macus","kind":"baseline",) <>
        ~s("operator_readers":[{"principals":["macus:owner"],"targets":["vz-1","vz"]}],) <>
        ~s("owners":["macus:owner"],"revision":7,"target":"vz"})

    assert {:ok, %Baseline{bytes: ^bytes, digest: digest}} =
             build(%{projects: ["agents", "builds"]})

    # exOS's report has the same hash twice: of the bytes, and of the document.
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    assert digest == "sha256:" <> hash
    assert digest == bytes |> Jason.decode!() |> OwnerGrants.digest()
  end

  test "another order and a repeated name give the same bytes, and other content another digest" do
    projects = for n <- 1..40, do: "p#{n}"
    images = [@image, @other]
    assert {:ok, baseline} = build(%{projects: projects, images: images})

    for _ <- 1..20 do
      assert {:ok, ^baseline} =
               build(%{
                 projects: Enum.shuffle(["p1" | projects]),
                 images: Enum.shuffle([@image | images])
               })
    end

    changes = [
      %{projects: List.delete(projects, "p1")},
      %{images: [@image]},
      %{vm: %{@vm | cpus: 5}},
      %{vm: %{@vm | memory_bytes: 5 * @gib}},
      %{vm: %{@vm | disk_bytes: 33 * @gib}},
      %{host: %{@host | host: "other"}},
      %{host: %{@host | target: "other"}},
      %{host: %{@host | gateway: "other"}}
    ]

    digests =
      for change <- changes do
        {:ok, other} = %{projects: projects, images: images} |> Map.merge(change) |> build()
        other.digest
      end

    assert {:ok, next} = build(%{projects: projects, images: images}, 8)
    assert length(Enum.uniq([baseline.digest, next.digest | digests])) == length(changes) + 2
  end

  test "without a project nothing is open, and the owner still reads the activity" do
    document = document(%{projects: [], images: []})
    assert Enum.map(document["grants"], & &1["namespaces"]) == [[], []]
    assert [%{"namespaces" => []}] = document["approvers"]
    assert grant(document, "creates")["images"] == []

    {owner, []} = OwnerGrants.with_owner(%{"grants" => []}, document, ["agents"], "vz-1")
    refute Map.has_key?(owner, "approvers")

    assert owner["operator_readers"] == [
             %{"principals" => ["macus:owner"], "targets" => ["vz-1"]}
           ]
  end

  test "one ID for the host and the target is listed once" do
    document = document(%{host: %{@host | target: "vz"}})
    assert [%{"targets" => ["vz"]}] = document["operator_readers"]
  end

  test "the limits are those of the VM" do
    for {cpus, memory, disk, expected} <- [
          {4, 4 * @gib, 32 * @gib, {4, 3 * @gib, 24 * @gib}},
          {1, @gib, 16 * @gib, {1, div(@gib, 2), 12 * @gib}},
          {2, 2 * @gib - 2, 32 * @gib, {2, @gib - 1, 24 * @gib}},
          {2, 2 * @gib, 32 * @gib, {2, @gib, 24 * @gib}},
          {8, 8 * @gib, 100 * @gib, {8, 7 * @gib, 75 * @gib}}
        ] do
      document = document(%{vm: %{cpus: cpus, memory_bytes: memory, disk_bytes: disk}})
      %{"limits" => limits} = grant(document, "creates")
      assert {limits["cpu"], limits["memory_bytes"], limits["disk_bytes"]} == expected
      assert [capacity] = document["capacity"]
      assert Map.take(capacity, ["memory_bytes", "disk_bytes"]) == Map.delete(limits, "cpu")
    end
  end

  test "a value that exOS would refuse makes no document" do
    many = for n <- 1..257, do: "p#{n}"
    images = for n <- 1..257, do: n |> Integer.to_string(16) |> String.pad_leading(64, "0")
    images = Enum.map(images, &String.downcase/1)

    for {values, code} <- [
          {%{projects: many}, "policy_selector_limit"},
          {%{images: images}, "policy_selector_limit"},
          {%{projects: ["*"]}, "policy_malformed"},
          {%{projects: ["a b"]}, "policy_malformed"},
          {%{images: ["a1"]}, "policy_malformed"},
          {%{images: [String.upcase(@image)]}, "policy_malformed"},
          {%{host: %{@host | host: ""}}, "policy_malformed"},
          {%{host: %{@host | target: "a b"}}, "policy_malformed"},
          {%{host: %{@host | gateway: nil}}, "policy_malformed"},
          {%{vm: %{@vm | cpus: 0}}, "policy_malformed"},
          {%{vm: %{@vm | cpus: nil}}, "policy_malformed"},
          {%{vm: %{@vm | memory_bytes: 1}}, "policy_malformed"},
          {%{vm: %{@vm | disk_bytes: 1.5}}, "policy_malformed"}
        ],
        do: assert({values, build(values)} == {values, {:error, code}})

    for revision <- [0, -1, 1.5, nil, 9_007_199_254_740_992],
        do: assert(build(%{}, revision) == {:error, "policy_malformed"})

    assert {:ok, _} =
             build(
               %{projects: List.delete(many, "p1"), images: Enum.drop(images, 1)},
               9_007_199_254_740_991
             )
  end

  test "the owner grants that Macus writes fit, for the owner and for one agent" do
    baseline = document(%{projects: ["agents", "builds"]})
    projects = ["agents", "builds"]
    scope = %{open: projects, own: %{"agent:claude" => ["agents"], "agent:other" => ["builds"]}}
    policy = %{status: "active", baseline: baseline, document: nil, revision: 0}

    requested =
      for {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
        %AgentGrant{
          principal: "agent:claude",
          access: access,
          operations: operations,
          projects: ["agents"]
        }
      end

    assert {[look, changes] = entries, []} =
             OwnerGrants.next(policy, requested, scope, "macus", "vz-1")

    assert {look["approval"], changes["approval"]} == {"restricted", "always"}
    assert changes["limits"] == grant(baseline, "creates")["limits"]

    {owner, ^projects} =
      policy
      |> OwnerGrants.document(entries, 1, "vz")
      |> OwnerGrants.with_owner(baseline, projects, "vz-1")

    assert Enum.flat_map(owner["approvers"], & &1["namespaces"]) == projects
    policy = %{policy | document: owner}

    for {name, expected} <- [{"agent:claude", ["agents"]}, {"agent:other", []}],
        {access, operations} <- [{"look", @reads}, {"changes", [@create]}] do
      caller = %{gateway: "macus", target: "vz-1", principal: name}
      assert Permitted.projects(policy, access, caller, operations) == expected
    end
  end
end
