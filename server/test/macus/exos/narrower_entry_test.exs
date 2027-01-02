defmodule Macus.ExOS.NarrowerEntryTest do
  @moduledoc """
  What `Macus.ExOS.OwnerGrants` makes of an entry that goes too far: each part of it
  alone, and many generated entries, agreements and baselines. The rules that the new
  one is checked with are written here again. `baseline_order_test.exs` has the whole
  way, and `Integration/scripts/check-exos-policy.exs` the policy code of exOS.
  """

  use ExUnit.Case, async: true

  alias Macus.Access.Grant
  alias Macus.ExOS.{Baseline, OwnerGrants}

  @agent "agent:claude"
  @target "vz-1"
  @create "incus_instance_create"
  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @gib 1_073_741_824
  @rounds 4_000

  @lists ~w(targets operations namespaces images image_remotes profiles networks
            instance_types config_keys device_types host_paths)

  setup_all do
    {:ok, baseline} =
      Baseline.build(
        %{
          host: %{host: "vz", target: @target, gateway: "macus"},
          vm: %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib},
          projects: ["agents", "builds", "later"],
          images: prints(~w(a b c))
        },
        1
      )

    baseline = Jason.decode!(baseline.bytes)
    [reads, creates] = baseline["grants"]

    # As Macus writes them for this agent, in two of its projects.
    mine = &(&1 |> Map.delete("new_principals") |> Map.put("principals", [@agent]))

    changes =
      Map.merge(mine.(creates), %{
        "id" => "macus:changes:claude:1",
        "namespaces" => ["agents", "builds"],
        "images" => prints(~w(a b))
      })

    look = %{mine.(reads) | "id" => "macus:look:claude:0", "namespaces" => ["agents", "builds"]}
    %{baseline: baseline, changes: changes, look: look}
  end

  describe "one part that goes too far" do
    test "leaves nothing but that out of an entry for changes", ctx do
      entry = ctx.changes
      assert standing(ctx, entry) == {:held, ["agents", "builds"]}
      assert next(ctx, entry) == [entry]
      limits = entry["limits"]

      for {field, more} <- [
            {"targets", "vz-2"},
            {"operations", "incus_instance_delete"},
            {"namespaces", "closed"},
            {"images", print("z")},
            {"image_remotes", "images"},
            {"profiles", "wide"},
            {"networks", "br1"},
            {"instance_types", "virtual-machine"},
            {"config_keys", "security.nesting"},
            {"device_types", "unix-char"},
            {"host_paths", "/Users"}
          ] do
        old = Map.update(entry, field, [more], &[more | &1])
        assert {field, {:narrow, _}} = {field, standing(ctx, old)}
        # The baseline allows none of them, so that also holds if it does.
        assert {field, [new]} = {field, next(ctx, old)}
        assert {field, Map.reject(new, &(&1 == {"host_paths", []}))} == {field, entry}
        assert {field, withdrawals(ctx, old)} == {field, [new]}
      end

      for {name, most} <- limits do
        old = put_in(entry["limits"][name], most + 1)
        assert next(ctx, old) == [entry]
      end

      for approval <- ["restricted", "normal"],
          do: assert(next(ctx, %{entry | "approval" => approval}) == [entry])
    end

    test "is narrowed also if the baseline still allows it", ctx do
      entry = ctx.changes

      # The agent has no `later`, `c` is an image that its agreement does not name, and
      # the VM has less than the baseline.
      wide =
        entry
        |> Map.update!("namespaces", &(&1 ++ ["later"]))
        |> Map.update!("images", &(&1 ++ [print("c")]))

      assert {:narrow, ["agents", "builds", "later"]} = standing(ctx, wide)
      assert next(ctx, wide) == [entry]

      small = %{"cpu" => 2, "memory_bytes" => @gib, "disk_bytes" => 2 * @gib}
      ctx = put_in(ctx, [Access.key(:wanted, %{}), :limits], small)
      assert [%{"limits" => ^small}] = next(ctx, entry)
      # Less than the VM has stays as it is in that document.
      less = %{small | "cpu" => 1}
      old = %{entry | "limits" => %{less | "disk_bytes" => 3 * @gib}}
      assert [%{"limits" => ^less}] = next(ctx, old)
    end

    test "is another target, also if the baseline has both", ctx do
      ctx = put_in(ctx, [:baseline, "grants", Access.at(1), "targets"], ["vz-2", @target])
      assert next(ctx, %{ctx.changes | "targets" => ["vz-2", @target]}) == [ctx.changes]
    end

    test "of a read takes the project out, and keeps its approval", ctx do
      old = Map.update!(ctx.look, "namespaces", &["closed" | &1])
      look = %{access: "look", operations: @reads, images: []}
      assert {:narrow, projects} = standing(ctx, old, look)
      assert Enum.sort(projects) == ["agents", "builds", "closed"]
      assert next(ctx, old, look) == [ctx.look]
      # Nobody can approve a read, so that one is written again instead.
      assert standing(ctx, %{ctx.look | "approval" => "always"}, look) == :lost
    end
  end

  describe "an image" do
    test "gets its present versions, if the old entry and the agreement have its name", ctx do
      # `a` was replaced by `c`. The store still knows its name.
      wanted = %{
        images: prints(~w(b c)),
        versions: %{"debian/13" => prints(~w(c)), "alpine/3.23" => prints(~w(b))},
        names: %{print("a") => ["debian/13"], print("b") => ["alpine/3.23"]}
      }

      ctx = Map.put(ctx, :wanted, put_in(wanted.names[print("c")], ["debian/13"]))
      only = &%{ctx.changes | "images" => prints(&1)}
      images = fn entry, grant -> next(ctx, entry, grant) |> hd() |> Map.fetch!("images") end

      assert images.(only.(~w(a b)), %{}) == prints(~w(b c))
      # The agreement names `alpine/3.23` too, but the old entry has none of it.
      assert images.(only.(~w(a)), %{}) == prints(~w(c))
      # And the other way round.
      assert images.(only.(~w(a b)), %{images: ["debian/13"]}) == prints(~w(c))
      # A version that the store does not know has no name.
      assert images.(only.(~w(z b)), %{}) == prints(~w(b))
      assert images.(only.(~w(z)), %{}) == []

      # Nothing new while another baseline is on its way.
      late = put_in(ctx.wanted[:last], false)
      assert [%{"images" => []}] = next(late, only.(~w(a)))
    end

    test "of an agreement without names only goes", ctx do
      # As today while nothing else goes too far.
      none = %{images: []}
      old = %{ctx.changes | "images" => prints(~w(a z))}
      assert [%{"images" => images}] = next(ctx, old, none)
      assert images == prints(~w(a))

      # Also after the VM was made smaller, and the limits go down with it.
      large = put_in(old["limits"]["cpu"], old["limits"]["cpu"] + 1)
      assert {:narrow, _} = standing(ctx, large, none)
      assert next(ctx, large, none) == [%{old | "images" => images}]

      for old <- [
            Map.update!(old, "namespaces", &["closed" | &1]),
            %{old | "approval" => "normal"}
          ],
          do: assert([%{"images" => []}] = next(ctx, old, none))

      # Also if the agreement names others.
      assert [%{"images" => []}] = next(ctx, ctx.changes, %{images: ["fedora/44"]})
    end
  end

  test "without any project left there is no entry", ctx do
    old = %{ctx.changes | "namespaces" => ["closed"]}
    assert standing(ctx, old) == {:narrow, ["closed"]}
    assert next(ctx, old) == []
    assert withdrawals(ctx, old) == []
    # It is known that exOS has none of them.
    assert standing(ctx, old, %{projects: []}) == {:narrow, ["closed"]}
  end

  test "what cannot be narrowed with certainty is lost", ctx do
    entry = ctx.changes
    assert standing(ctx, nil) == :lost
    assert standing(ctx, nil, %{projects: ["closed"]}) == :absent
    assert standing(ctx, nil, %{projects: []}) == :absent

    for {name, old} <- [
          {"another agent", %{entry | "principals" => ["agent:codex"]}},
          {"another agent too", %{entry | "principals" => [@agent, "agent:codex"]}},
          {"nobody", %{entry | "principals" => []}},
          {"no operation", %{entry | "operations" => []}},
          {"another operation", %{entry | "operations" => ["incus_instance_delete"]}},
          {"no project", Map.delete(entry, "namespaces")},
          {"another target", %{entry | "targets" => ["vz-2"]}},
          {"a limit that the baseline has not", put_in(entry["limits"]["processes"], 5)}
        ] do
      assert {name, standing(ctx, old)} == {name, :lost}
      if name != "no project", do: assert({name, next(ctx, old)} == {name, []})
    end

    # Each operation in each project, also in one that goes.
    two = %{operations: [@create, "incus_instance_start"]}
    ctx = put_in(ctx, [:baseline, "grants", Access.at(1), "operations"], two.operations)
    part = %{entry | "id" => "macus:changes:claude:2", "operations" => ["incus_instance_start"]}
    assert {:held, _} = standing(ctx, %{entry | "operations" => two.operations}, two)
    assert standing(ctx, entry, two) == :lost
    assert standing(ctx, [entry, %{part | "namespaces" => ["agents"]}], two) == :lost

    # exOS says no, and Macus finds nothing to take away.
    assert standing(Map.put(ctx, :not_permitted, [entry["id"]]), entry) == :lost

    # No grant of the baseline is for it.
    for change <- [
          %{"operations" => []},
          %{"targets" => []},
          %{"new_principals" => [%{"gateway" => "other", "prefix" => "agent:"}]}
        ] do
      bound = Map.merge(Enum.at(ctx.baseline["grants"], 1), change)
      ctx = put_in(ctx, [:baseline, "grants", Access.at(1)], bound)
      assert {change, standing(ctx, entry)} == {change, :lost}
    end

    # Without a baseline of Macus it does not know what the owner wants.
    unknown = Map.merge(ctx, %{wanted: nil, not_permitted: [entry["id"]]})
    assert standing(unknown, entry) == :lost
    unknown = %{unknown | not_permitted: []}
    assert standing(unknown, entry) == {:held, ["agents", "builds"]}

    for names <- [["agent:codex"], [@agent, "agent:codex"], []],
        do: assert(standing(unknown, %{entry | "principals" => names}) == :lost)
  end

  test "another project waits for the document after the narrower one", ctx do
    old = Map.update!(ctx.changes, "namespaces", &["closed" | &1])
    later = %{asked: ["later"], own: ["agents", "builds", "later"]}
    assert [%{"namespaces" => ["agents", "builds"]} = new] = next(ctx, old, later)
    assert [%{"namespaces" => ["agents", "builds", "later"]}] = next(ctx, new, later)
  end

  test "no generated entry gets more than the old one, the agreement and the baseline" do
    seed = ExUnit.configuration()[:seed]
    :rand.seed(:exsss, seed)

    seen =
      for round <- 1..@rounds do
        case = generated()
        at = {seed, round, case}
        how = check!(case, at)
        {how, for({field, true} <- too_much(case), do: field)}
      end

    hows = Enum.frequencies_by(seen, &elem(&1, 0))
    for how <- [:held, :narrow, :none, :lost], do: assert(hows[how] > 20, inspect(hows))
    # Each part was too much in a case that was narrowed.
    fields = for {:narrow, fields} <- seen, field <- fields, do: field
    counts = Enum.frequencies(fields)
    for field <- ["limits", "approval" | @lists], do: assert(counts[field] > 20, inspect(counts))
  end

  defp check!(%{entry: old, grant: grant, wanted: wanted} = case, at) do
    ctx = %{baseline: case.baseline, wanted: wanted, not_permitted: case.not_permitted}
    given = Map.put(grant, :own, case.own)
    [bound] = case.baseline["grants"]

    case standing(ctx, old, given) do
      :lost ->
        :lost

      {how, projects} ->
        # The record has all that exOS has beyond the agent's own.
        assert (old["namespaces"] -- case.own) -- projects == [], inspect(at)
        entries = next(ctx, old, given)
        for entry <- entries, do: no_more!(how, entry, case, at)

        # The same without anything new, for a document that is full.
        for entry <- withdrawals(ctx, old, given), do: no_more!(how, entry, case, at)
        late = put_in(ctx.wanted.last, false)

        for entry <- withdrawals(late, old, given),
            do: no_more!(how, entry, put_in(case.wanted.last, false), at)

        # exOS takes it, and it does not go too far again.
        for entry <- entries do
          assert fits?(entry, bound), inspect({entry, at})
          ctx = %{ctx | not_permitted: []}
          assert {:held, _} = standing(ctx, entry, given)
        end

        if entries == [] do
          assert Enum.all?(
                   old["namespaces"],
                   &(&1 not in case.own or &1 not in bound["namespaces"])
                 ),
                 inspect(at)

          :none
        else
          how
        end
    end
  end

  # The rules again, without the code that makes the entry.
  defp no_more!(how, new, %{entry: old, grant: grant, wanted: wanted, own: own} = case, at) do
    [bound] = case.baseline["grants"]
    message = inspect({new, at})
    assert new["id"] == old["id"], message
    assert new["principals"] == [@agent] and old["principals"] == [@agent], message
    assert new["approval"] == "always", message

    for field <- @lists -- ["images"] do
      assert (new[field] || []) -- (old[field] || []) == [], message
      assert (new[field] || []) -- (bound[field] || []) == [], message
    end

    assert new["namespaces"] != [] and new["namespaces"] -- own == [], message
    assert Enum.sort(new["operations"]) == Enum.sort(grant.operations), message
    assert new["targets"] == [@target], message

    # An image by its names: one that the old entry and the agreement both have. A
    # version that was not there before is one that the owner wants now.
    assert new["images"] -- bound["images"] == [], message
    had = for image <- old["images"], name <- wanted.names[image] || [], do: name
    rest = &Map.drop(&1, ["images", "limits"])

    for image <- new["images"] do
      assert image in wanted.images, message
      names = wanted.names[image] || []
      agreed = Enum.filter(names, &(&1 in grant.images))

      cond do
        # An agreement without names keeps what it has if only limits went too far.
        grant.images == [] -> assert image in old["images"] and rest.(new) == rest.(old), message
        how == :held -> assert agreed != [], message
        true -> assert Enum.any?(agreed, &(&1 in had)), message
      end

      if image not in old["images"] do
        assert wanted.last, message
        assert Enum.any?(agreed, &(image in (wanted.versions[&1] || []))), message
      end
    end

    assert Map.keys(new["limits"]) == Map.keys(bound["limits"]), message

    for {name, limit} <- new["limits"] do
      assert limit <= bound["limits"][name] and limit <= wanted.limits[name], message
      # Only an entry that does not go too far follows a larger VM.
      if how == :narrow, do: assert(limit <= (old["limits"][name] || limit), message)
    end
  end

  defp fits?(entry, bound) do
    Map.keys(entry["limits"]) == Map.keys(bound["limits"]) and
      Enum.all?(entry["limits"], fn {name, limit} -> limit <= bound["limits"][name] end) and
      Enum.all?(@lists, &((entry[&1] || []) -- (bound[&1] || []) == []))
  end

  # Which parts of the old entry are more than the agreement or the baseline has.
  defp too_much(%{entry: old, grant: grant, own: own, wanted: wanted} = case) do
    [bound] = case.baseline["grants"]

    agreed = fn image ->
      image in wanted.images and Enum.any?(wanted.names[image] || [], &(&1 in grant.images))
    end

    lists =
      for field <- @lists do
        beyond? = (old[field] || []) -- (bound[field] || []) != []

        more? =
          case field do
            "namespaces" -> old[field] -- own != []
            "operations" -> old[field] -- grant.operations != []
            "images" -> not Enum.all?(old[field], agreed)
            _ -> false
          end

        {field, beyond? or more?}
      end

    limits? =
      Enum.any?(bound["limits"], fn {name, most} ->
        (old["limits"][name] || most + 1) > min(most, wanted.limits[name])
      end)

    [{"limits", limits?}, {"approval", old["approval"] != "always"} | lists]
  end

  defp generated do
    names = ~w(debian/13 alpine/3.23 fedora/44)
    all = prints(~w(a b c d e f))
    known = for image <- all, rarely?(8) == false, into: %{}, do: {image, some(names, 2)}
    listed = most(Map.keys(known))

    versions =
      for name <- names,
          now = Enum.filter(listed, &(name in known[&1])),
          now != [],
          into: %{},
          do: {name, Enum.take_random(now, 2)}

    bound = %{
      "id" => "creates",
      "approval" => "always",
      "principals" => [],
      "new_principals" => [%{"gateway" => "macus", "prefix" => "agent:"}],
      "targets" => [@target | some(["vz-2"])],
      "operations" => [@create | some(["incus_instance_start", "incus_instance_delete"])],
      "namespaces" => most(~w(agents builds later closed)),
      "images" => Enum.uniq(Enum.concat(Map.values(versions)) ++ some(all)),
      "image_remotes" => ["local"],
      "profiles" => most(["default", "small"]),
      "networks" => most(["incusbr0", "br1"]),
      "instance_types" => ["container"],
      "config_keys" => most(["limits.cpu", "limits.memory"]),
      "device_types" => most(["disk", "nic"]),
      "limits" => limits()
    }

    grant = %{
      operations: [@create],
      images: if(rarely?(6), do: [], else: most(names)),
      projects: most(~w(agents builds closed))
    }

    old = %{
      "id" => "macus:changes:claude:1",
      "approval" => if(rarely?(6), do: "normal", else: "always"),
      "principals" => if(rarely?(20), do: [@agent, "agent:codex"], else: [@agent]),
      "targets" => if(rarely?(6), do: ["vz-2", @target], else: [@target]),
      "operations" =>
        if(rarely?(20), do: [], else: [@create]) ++
          if(rarely?(6), do: ["incus_instance_delete"], else: []),
      "namespaces" => most(~w(agents builds closed later)),
      "images" => some(all),
      "image_remotes" => if(rarely?(6), do: ["local", "images"], else: ["local"]),
      "profiles" => most(["default", "wide"]),
      "networks" => most(["incusbr0", "br1"]),
      "instance_types" =>
        if(rarely?(6), do: ["container", "virtual-machine"], else: ["container"]),
      "config_keys" => most(["limits.cpu", "limits.memory", "raw.lxc"]),
      "device_types" => most(["disk", "nic", "unix-char"]),
      "limits" => if(rarely?(10), do: Map.delete(limits(), "cpu"), else: limits())
    }

    old = if rarely?(6), do: Map.put(old, "host_paths", ["/srv"]), else: old
    # Sometimes an entry as Macus writes it, so that not every one goes too far.
    old = if rarely?(3), do: as_written(old, bound, grant, known, listed), else: old

    %{
      entry: old,
      grant: grant,
      own: if(rarely?(3), do: old["namespaces"], else: most(~w(agents builds later))),
      wanted: %{
        images: Enum.uniq(Enum.concat(Map.values(versions)) ++ some(listed)),
        versions: versions,
        names: known,
        limits: if(rarely?(3), do: bound["limits"], else: limits()),
        last: not rarely?(4)
      },
      baseline: %{"grants" => [bound]},
      not_permitted:
        if(fits?(old, bound) and old["approval"] == "always", do: [], else: [old["id"]])
    }
    |> low(rarely?(3))
    |> in_use()
  end

  defp as_written(old, bound, grant, known, listed) do
    bound
    |> Map.drop(["new_principals"])
    |> Map.merge(Map.take(old, ["id", "principals"]))
    |> Map.merge(%{"operations" => grant.operations, "targets" => [@target]})
    |> Map.update!("images", fn images ->
      Enum.filter(images, &(&1 in listed and Enum.any?(known[&1], fn n -> n in grant.images end)))
    end)
  end

  # A VM that gives at least what the entry has.
  defp low(case, false), do: case

  defp low(case, true) do
    case = put_in(case.wanted.limits, case.baseline["grants"] |> hd() |> Map.fetch!("limits"))
    put_in(case.wanted.images, Map.keys(case.wanted.names))
  end

  # The last baseline of Macus never has lower limits than the VM.
  defp in_use(%{wanted: %{last: true, limits: limits}} = case) do
    [%{"limits" => most}] = case.baseline["grants"]
    put_in(case.wanted.limits, Map.new(limits, fn {name, n} -> {name, min(n, most[name])} end))
  end

  defp in_use(case), do: case

  defp limits,
    do: for(name <- ~w(cpu memory_bytes disk_bytes), into: %{}, do: {name, :rand.uniform(8)})

  defp rarely?(n), do: :rand.uniform(n) == 1

  defp some(list, most \\ nil),
    do: Enum.take_random(list, :rand.uniform((most || length(list)) + 1) - 1)

  # At least one.
  defp most(list), do: Enum.take_random(list, :rand.uniform(length(list)))

  defp print(letter), do: String.duplicate(letter, 64)
  defp prints(letters), do: Enum.map(letters, &print/1)

  defp standing(ctx, entries, given \\ %{}) do
    {policy, grant, scope} = inputs(ctx, entries, given)
    OwnerGrants.standing(policy, grant, scope, "macus", @target)
  end

  defp next(ctx, entries, given \\ %{}) do
    {policy, grant, scope} = inputs(ctx, entries, given)
    {next, _unmet} = OwnerGrants.next(policy, [grant], scope, "macus", @target)
    next
  end

  defp withdrawals(ctx, entries, given \\ %{}) do
    {policy, grant, scope} = inputs(ctx, entries, given)
    OwnerGrants.withdrawals(policy, [grant], scope, "macus", @target)
  end

  # The policy as exOS and the store give it. The agent has `agents` and `builds`.
  defp inputs(ctx, entries, given) do
    grant =
      Map.merge(
        %Grant{
          principal: @agent,
          access: "changes",
          operations: [@create],
          projects: ["agents", "builds"],
          images: ["alpine/3.23", "debian/13"],
          current_state: "active"
        },
        Map.delete(given, :own)
      )

    own = Map.get(given, :own, ["agents", "builds"])

    policy = %{
      baseline: ctx.baseline,
      document: %{"grants" => List.wrap(entries)},
      not_permitted: Map.get(ctx, :not_permitted, []),
      wanted: wanted(ctx)
    }

    {policy, grant, %{open: Enum.uniq(own ++ ["agents"]), own: %{@agent => own}}}
  end

  defp wanted(%{wanted: nil}), do: nil

  defp wanted(ctx) do
    Map.merge(
      %{
        images: prints(~w(a b c)),
        versions: %{"debian/13" => prints(~w(a)), "alpine/3.23" => prints(~w(b))},
        names: %{
          print("a") => ["debian/13"],
          print("b") => ["alpine/3.23"],
          print("c") => ["fedora/44"]
        },
        limits: %{"cpu" => 4, "memory_bytes" => 3 * @gib, "disk_bytes" => 24 * @gib},
        last: true
      },
      Map.get(ctx, :wanted, %{})
    )
  end
end
