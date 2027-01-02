defmodule Macus.ExOS.Baseline.StatusTest do
  @moduledoc """
  What the owner is told about the list for exOS, with a test for each row of design
  decision 8 of `deliver-exos-baseline`, and the condition of the switch. The appliance,
  Incus and exOS are fixtures and no evidence for the real ones.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Macus.{Configuration, Incus, Repo, Store}
  alias Macus.Access.{Agents, Image, ImageVersion, Projects, Source}
  alias Macus.ExOS.{Baseline, BaselineDelivery, Key, SeedDelivery}
  alias Macus.Store.{Actor, ExOSBaselines, ExOSIdentity, Governed, OwnerGrants, WorkloadRoutes}
  alias Macus.TestSupport.{AccessProgram, BaselineAppliance, ProjectIncus, StoreFixtures}

  @gib 1_073_741_824
  @mib 1_048_576
  @restart "Run macus runtime restart."
  @ready %{
    "description" => "",
    "config" => %{},
    "devices" => %{
      "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"},
      "eth0" => %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
    }
  }

  setup do
    root = Path.join(System.tmp_dir!(), "mbs-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    store = StoreFixtures.start!(state, uid)
    StoreFixtures.projects!(state, uid, ["agents", "builds"])
    {:ok, key} = Key.create(state, uid)
    Store.run(state, fn -> ExOSIdentity.adopt_host!("vz") end)

    program = start_supervised!(%{id: :program, start: {AccessProgram, :start_link, [key]}})
    vm = BaselineAppliance.start!(state, &AccessProgram.answer(program, &1))
    BaselineAppliance.set!(vm, compare: :ok)
    BaselineAppliance.run!(vm, "vz")
    {incus, client} = ProjectIncus.start!(root)

    names = ["default", "agents", "builds", "macus"]
    project = ProjectIncus.project(%{"profile" => @ready})
    ProjectIncus.reset!(incus, Map.new(names, &{&1, project}))

    ctx = %{state: state, uid: uid, store: store, key: key, vm: vm, program: program}
    ctx = Map.merge(ctx, %{incus: incus, client: client})
    run(ctx, fn -> "debian/13" |> image!() |> version!("a") end)
    image = ProjectIncus.image()
    ProjectIncus.put!(incus, ["default", "images", print("a")], image)
    images!(ctx)
    {:ok, runtime} = Macus.Runtime.Client.new(state, uid)
    seed = {__MODULE__, :seed, [key]}
    opts = [state: state, client: runtime, seed: seed, interval_ms: 3_600_000]
    start_supervised!({Incus.Access.Delivery, opts})
    Map.put(ctx, :runtime, runtime)
  end

  def seed(key), do: {:ok, %{host_id: "host-1", gateway: "macus", keys: [key]}}
  def client(client), do: {:ok, client}
  def no_seed, do: :error
  def compared(vm, _installed), do: BaselineAppliance.get(vm, :compare)

  describe "in force" do
    setup [:exos, :active]

    test "the projects, the images and the limits", ctx do
      assert show(ctx) == %{
               "state" => "active",
               "reason" => nil,
               "projects" => ["agents", "builds"],
               "images" => ["debian/13"],
               "limits" => %{"cpu" => 4, "memory_bytes" => 3 * @gib, "disk_bytes" => 24 * @gib},
               "use" => %{"memory_bytes" => 0, "disk_bytes" => 0, "unlimited" => 0},
               "problems" => [],
               "notes" => [
                 %{
                   "code" => "active",
                   "message" => "Agents can use exOS in: agents, builds. Images: debian/13."
                 },
                 %{
                   "code" => "limits",
                   "message" =>
                     "All containers in the projects of agents may have 3 GiB of memory and 24 GiB of disk together, and one of them up to 4 CPUs. They have nothing now."
                 }
               ]
             }

      assert missing(ctx) == []
    end

    test "only projects that the certificate covers too", ctx do
      AccessProgram.change(ctx.program, skip: %{"builds" => "missing"})
      shown = show(ctx)
      assert shown["projects"] == ["agents"]
      assert message(shown, "notes", "active") =~ "Agents can use exOS in: agents. Images"
      assert message(shown, "notes", "late") == "exOS is not ready yet in: builds."

      AccessProgram.change(ctx.program, mode: 503)
      shown = show(ctx)
      assert shown["projects"] == []
      assert message(shown, "notes", "active") =~ "it is not known whether agents can use it"
      refute text(shown) =~ "Agents can use exOS in"
    end

    test "nothing about projects if there is none", ctx do
      owns!(ctx, %{})
      {:ok, []} = run(ctx, fn -> Projects.set(ctx.uid, []) end)
      assert [:delivered, :active] = deliver!(ctx)
      shown = show(ctx)
      assert shown["projects"] == [] and shown["problems"] == []
      assert message(shown, "notes", "active") =~ "You have named no project for agents."
    end

    test "an image that is not ready yet", ctx do
      run(ctx, fn -> "alpine/3.23" |> image!() |> version!("b") end)
      assert [:delivered, :active] = deliver!(ctx)
      shown = show(ctx)
      assert shown["images"] == ["debian/13"]
      assert message(shown, "notes", "active") =~ "Images: debian/13. Not ready yet: alpine/3.23."
    end

    test "nothing that a closed project had, before the next list is there", ctx do
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["agents"]) end)
      assert show(ctx)["projects"] == ["agents"]
    end
  end

  test "a list is not in force because Macus once saw it so", ctx do
    exos(ctx)
    active(ctx)
    BaselineAppliance.run!(ctx.vm, "vz")
    shown = show(ctx)
    assert shown["state"] == "waiting" and shown["projects"] == [] and shown["limits"] == nil
    assert missing(ctx) == [:exos_baseline]
    # Nor because it is what another host has.
    BaselineAppliance.set!(ctx.vm, compare: {:error, :other_host})
    BaselineAppliance.look(ctx.vm)
    check!(ctx)
    shown = show(ctx)
    assert shown["state"] == "unknown" and shown["projects"] == []
    assert message(shown, "notes", "unverified") =~ "has not verified the host of the data disk"
    assert missing(ctx) == [:exos_baseline]
  end

  test "a list is not in force while the appliance has another file", ctx do
    exos(ctx)
    active(ctx)
    bytes = BaselineAppliance.get(ctx.vm, :file)
    # exOS uses the last list, and the appliance has another file already.
    BaselineAppliance.set!(ctx.vm, file: "{}")
    assert show(ctx)["state"] == "waiting" and missing(ctx) == [:exos_baseline]
    BaselineAppliance.set!(ctx.vm, file: bytes)
    assert show(ctx)["state"] == "active"
  end

  test "an answer does not count if the host was another one meanwhile", ctx do
    exos(ctx)
    active(ctx)

    # The data disk changes after exOS has answered and before Macus judges it.
    change = fn ->
      BaselineAppliance.set!(ctx.vm, compare: {:error, :other_host})
      check!(ctx)
      BaselineAppliance.set!(ctx.vm, compare: :ok)
      # The host is right again, and the answer is still from before.
      check!(ctx)
    end

    BaselineAppliance.set!(ctx.vm, after_get: change)
    assert %{"state" => "unknown", "projects" => []} = show(ctx)
    BaselineAppliance.set!(ctx.vm, after_get: change)
    assert missing(ctx) == [:exos_baseline]
    assert missing(ctx) == []
  end

  test "an answer does not count for a list that Macus made meanwhile", ctx do
    exos(ctx)
    active(ctx)
    before = BaselineAppliance.get(ctx.vm, :file)

    # Long after exOS has answered, and while Incus has not.
    ProjectIncus.meanwhile!(ctx.incus, 1, fn ->
      Process.sleep(500)
      configure!(ctx, 4, 3072, 16)
      check!(ctx)
    end)

    shown = show(ctx)
    assert BaselineAppliance.get(ctx.vm, :file) != before
    assert %{"state" => "waiting", "projects" => [], "limits" => nil, "use" => nil} = shown
    BaselineAppliance.look(ctx.vm)
    check!(ctx)
    assert %{"state" => "active", "limits" => %{"memory_bytes" => 2_147_483_648}} = show(ctx)
  end

  describe "not in force" do
    setup [:exos, :delivering]

    test "is a problem after a minute", ctx do
      assert %{"state" => "waiting", "problems" => []} = shown = show(ctx)
      assert message(shown, "notes", "waiting") =~ "exOS has not taken your list yet."
      assert missing(ctx) == [:exos_baseline]
      later!(ctx, 59)
      check!(ctx)
      assert show(ctx)["problems"] == []
      later!(ctx, 2)
      check!(ctx)
      shown = show(ctx)

      assert message(shown, "problems", "waiting") ==
               "Agents can do nothing in exOS yet, because it has not taken your list. " <>
                 @restart

      refute text(shown) =~ "Agents can use exOS"
      # What exOS says at the moment counts, and not the last check.
      BaselineAppliance.look(ctx.vm)
      assert %{"state" => "active", "problems" => []} = show(ctx)
    end

    test "and the minute begins with the start of the runtime", ctx do
      later!(ctx, 61)
      stop!(ctx)
      check!(ctx)
      assert %{"state" => "off", "problems" => [], "notes" => []} = shown = show(ctx)
      assert shown["projects"] == [] and shown["limits"] == nil
      assert missing(ctx) == [:exos_baseline]
      later!(ctx, 3_600)
      AccessProgram.change(ctx.program, runtime: "ready")
      # It does not answer yet, and then has not taken the list.
      check!(ctx)
      assert %{"state" => "unknown", "problems" => []} = show(ctx)
      BaselineAppliance.set!(ctx.vm, get: :ok)
      check!(ctx)
      assert %{"state" => "waiting", "problems" => []} = show(ctx)
    end

    test "not known is no good news", ctx do
      BaselineAppliance.look(ctx.vm)
      check!(ctx)
      assert %{"state" => "active"} = show(ctx)

      for answer <- [
            %{status: 503, body: %{}},
            %{raw: ""},
            %{status: 200, body: %{state: "x"}},
            %{status: 200, body: %{state: "installed", sha256: "SECRET"}}
          ] do
        BaselineAppliance.set!(ctx.vm, get: answer)
        shown = show(ctx)
        assert %{"state" => "unknown", "projects" => [], "images" => []} = shown
        assert %{"limits" => nil, "use" => nil, "problems" => []} = shown
        assert message(shown, "notes", "unknown") =~ "It is not known yet whether exOS uses"
        refute text(shown) =~ "SECRET"
        assert missing(ctx) == [:exos_baseline]
      end

      check!(ctx)
      later!(ctx, 61)
      shown = show(ctx)

      assert message(shown, "problems", "unknown") =~
               "It is not known whether exOS uses your list"

      assert message(shown, "problems", "unknown") =~ @restart
    end

    test "refused", ctx do
      refuse!(ctx, "policy_malformed")
      # Before and after Macus recorded it, and when exOS no longer says anything.
      for step <- [:seen, :recorded, :silent] do
        if step != :seen, do: check!(ctx)
        if step == :silent, do: BaselineAppliance.set!(ctx.vm, report: nil)

        assert %{"state" => "refused", "reason" => "policy_malformed"} = shown = show(ctx)

        assert message(shown, "problems", "refused") ==
                 "exOS refuses your list: policy_malformed. Agents get nothing new there. Look at the log of exOS."

        assert missing(ctx) == [:exos_baseline]
      end

      # exOS says otherwise later, but Macus makes another list after a refusal.
      BaselineAppliance.look(ctx.vm)
      assert %{"state" => "waiting", "projects" => []} = show(ctx)
      assert missing(ctx) == [:exos_baseline]
    end

    test "refused for a reason that only the VM knows", ctx do
      refuse!(ctx, "SECRET <b>")
      assert %{"state" => "refused", "reason" => "unknown"} = shown = show(ctx)
      refute text(shown) =~ "SECRET"
    end

    test "a refusal that a higher revision can help with", ctx do
      refuse!(ctx, "policy_older", 9_000_000_000)
      assert %{"state" => "waiting", "reason" => nil} = show(ctx)
      # It did not help: the highest revision is below the refused one.
      refuse!(ctx, "policy_older", 1)
      assert %{"state" => "refused", "reason" => "policy_older"} = show(ctx)
    end

    test "an appliance that takes no list", ctx do
      BaselineAppliance.set!(ctx.vm, supported: false)
      shown = show(ctx)
      assert shown["state"] == "unsupported"

      assert message(shown, "problems", "unsupported") ==
               "This appliance cannot take your list, so agents can do nothing in exOS. Run macus runtime upgrade."

      assert missing(ctx) == [:exos_baseline]
    end
  end

  describe "an entry of the owner" do
    setup [:exos, :active]

    test "that still names a closed project", ctx do
      names = %{"projects" => %{"agents" => [], "builds" => ["grants/mine"]}}
      owns!(ctx, names)
      {:ok, _} = run(ctx, fn -> Projects.set(ctx.uid, ["agents"]) end)
      deliver!(ctx)

      assert message(show(ctx), "problems", "project_named") ==
               "builds is closed to your agents. It stays on the list of exOS, because your own entry grants/mine still names it. Take the project out of that entry."

      owns!(ctx, put_in(names["projects"]["builds"], ["grants/mine", "approvers/0"]))

      assert message(show(ctx), "problems", "project_named") =~
               "your own entries grants/mine, approvers/0 still name it."
    end

    test "that names an old version of an image, and a limit of a larger VM", ctx do
      more = %{"most" => 24 * @gib, "others" => 24 * @gib, "entries" => ["grants/mine"]}

      owns!(ctx, %{
        "images" => %{print("a") => ["grants/mine"]},
        "limits" => %{"disk_bytes" => more}
      })

      run(ctx, fn ->
        image = Repo.get_by!(Image, name: "debian/13")
        {:ok, _} = Governed.transition(image, Actor.owner(ctx.uid), "remove")
      end)

      resize!(ctx, 4, 4096, 16)
      shown = show(ctx)

      assert message(shown, "problems", "image_named") =~
               "the image version aaaaaaaaaaaa any more"

      assert message(shown, "problems", "limit_named") ==
               "exOS still allows one container more disk than your VM has for it, because your own entry grants/mine names that much. Lower the limit in that entry."

      # What the VM has counts for the owner.
      assert shown["limits"]["disk_bytes"] == 12 * @gib
    end

    test "that goes beyond the list", ctx do
      high = %{"most" => 99 * @gib, "others" => 99 * @gib, "entries" => ["grants/much"]}
      fine = %{"most" => 4, "others" => 4, "entries" => ["grants/fine"]}

      for {names, text} <- [
            {%{"projects" => %{"other" => ["approvers/1"]}}, "your own entry approvers/1 goes"},
            {%{"images" => %{print("f") => ["grants/a"]}}, "your own entry grants/a goes"},
            {%{"limits" => %{"memory_bytes" => high, "cpu" => fine}},
             "your own entry grants/much goes"},
            {%{"projects" => %{"x" => ["grants/b", "grants/a"], "y" => ["grants/a"]}},
             "your own entries grants/a, grants/b go"}
          ] do
        owns!(ctx, names)

        assert message(show(ctx), "problems", "entry_beyond") ==
                 "exOS takes no changes for your agents, because #{text} beyond your list. Correct that entry."
      end

      # Those of Macus have no name here, and it corrects them itself.
      owns!(ctx, %{"projects" => %{"other" => [], "agents" => ["grants/mine"]}})
      assert show(ctx)["problems"] == []
    end

    test "that Macus cannot name", ctx do
      owns!(ctx, %{"projects" => %{"agents" => ["grants/mine"]}})
      refused!(ctx, "policy_unavailable")
      assert show(ctx)["problems"] == []
      refused!(ctx, "policy_outside_baseline")
      assert message(show(ctx), "problems", "entry_beyond") =~ "It is not known which one."
      # The owner has corrected the document since.
      owns!(ctx, %{"projects" => %{"agents" => ["grants/mine"]}})
      assert show(ctx)["problems"] == []
    end
  end

  describe "what agents can do" do
    setup [:exos, :active]

    test "without an image", ctx do
      run(ctx, fn ->
        image = Repo.get_by!(Image, name: "debian/13")
        {:ok, _} = Governed.transition(image, Actor.owner(ctx.uid), "remove")
      end)

      deliver!(ctx)
      shown = show(ctx)

      assert message(shown, "problems", "no_image") ==
               "Agents can create nothing in exOS, because you have allowed no image. Allow one with macus mcp client images add, for example debian/13."

      assert shown["images"] == []
      assert message(shown, "notes", "active") == "Agents can use exOS in: agents, builds."
      # Agents can also only look.
      assert missing(ctx) == []
    end

    test "while nobody says which images are ready", ctx do
      :ok = stop_supervised(Incus.Images)
      shown = show(ctx)
      assert message(shown, "problems", "images_unknown") =~ "It is not known which images"
      assert shown["images"] == []
      refute text(shown) =~ "debian/13."
    end

    test "in a project without a disk or a network in its profile", ctx do
      ProjectIncus.put!(ctx.incus, ["agents", "profile", "devices"], %{})

      ProjectIncus.put!(ctx.incus, ["builds", "profile", "devices"], %{
        "eth0" => @ready["devices"]["eth0"]
      })

      assert [agents, builds] = show(ctx)["problems"]

      assert agents == %{
               "code" => "project_not_ready",
               "project" => "agents",
               "message" =>
                 "Agents cannot create in agents. Its profile has no disk. Its profile has no network.",
               "commands" => [
                 "incus profile device add macus:default root disk path=/ pool=default size=2GiB --project agents",
                 "incus profile device add macus:default eth0 nic network=incusbr0 name=eth0 --project agents"
               ]
             }

      assert builds["message"] == "Agents cannot create in builds. Its profile has no disk."
      assert [command] = builds["commands"]
      assert command =~ "--project builds"
    end

    test "while Incus does not answer", ctx do
      File.rm!(Configuration.incus_socket(ctx.state))
      shown = show(ctx)

      assert message(shown, "problems", "profiles_unknown") =~
               "It is not known whether agents can create in: agents, builds."

      assert shown["use"] == nil
      assert message(shown, "notes", "limits") =~ "It is not known how much they have now."
    end
  end

  test "the switch needs a project that Macus still opens in the list too", ctx do
    active(ctx)
    project = opening!(ctx, "macus")
    Incus.Access.Delivery.kick(ctx.state)
    eventually(fn -> "macus" in AccessProgram.covered(ctx.program) end)
    # The switch needs it in the list, and the list gets it at the next step.
    assert missing(ctx) == [:exos_baseline]
    {:ok, _} = run(ctx, fn -> Projects.covered(project.id) end)
    assert missing(ctx) == [:exos_baseline]
    assert [:delivered, :active] = deliver!(ctx)
    assert missing(ctx) == []
    assert show(ctx)["projects"] == ["agents", "builds"]
  end

  describe "the limits of a VM with" do
    for {cpus, memory, disk, one, limits, text} <- [
          {4, 4096, 32, 4, {3 * @gib, 24 * @gib}, "3 GiB of memory and 24 GiB of disk"},
          {1, 1024, 32, 1, {512 * @mib, 24 * @gib}, "512 MiB of memory and 24 GiB of disk"},
          {8, 8192, 64, 8, {7 * @gib, 48 * @gib}, "7 GiB of memory and 48 GiB of disk"},
          {2, 3584, 10, 2, {2_684_354_560, 8_053_063_680},
           "2.5 GiB of memory and 7.5 GiB of disk"}
        ] do
      test "#{cpus} CPU, #{memory} MiB and #{disk} GiB", ctx do
        exos(ctx)
        active(ctx)
        resize!(ctx, unquote(cpus), unquote(memory), unquote(disk))
        shown = show(ctx)
        {memory, disk} = unquote(Macro.escape(limits))

        assert shown["limits"] ==
                 %{"cpu" => unquote(one), "memory_bytes" => memory, "disk_bytes" => disk}

        # The same numbers are in the document that exOS has.
        baseline = Jason.decode!(BaselineAppliance.get(ctx.vm, :file))
        assert [%{"memory_bytes" => ^memory, "disk_bytes" => ^disk}] = baseline["capacity"]
        cpus = if unquote(one) == 1, do: "1 CPU.", else: "#{unquote(one)} CPUs."
        message = message(shown, "notes", "limits")
        assert message =~ "may have #{unquote(text)} together, and one of them up to #{cpus}"
        assert shown["problems"] == []
      end
    end

    test "less than its containers have", ctx do
      exos(ctx)
      active(ctx)

      ProjectIncus.instances!(ctx.incus, [
        instance("agents", "web", "2GiB", "8GiB"),
        instance("builds", "db", "1GiB", "10GiB"),
        # Its memory is free, and its disk is not.
        instance("builds", "old", "8GiB", "6GiB", 102),
        # Not one of the projects of agents.
        instance("default", "mine", "16GiB", "100GiB")
      ])

      shown = show(ctx)
      assert shown["problems"] == []
      use = %{"memory_bytes" => 3 * @gib, "disk_bytes" => 24 * @gib, "unlimited" => 0}
      assert shown["use"] == use

      assert message(shown, "notes", "limits") =~
               "They have 3 GiB of memory and 24 GiB of disk now."

      resize!(ctx, 4, 3072, 16)
      assert %{"state" => "active", "use" => ^use} = shown = show(ctx)

      assert message(shown, "problems", "memory_full") ==
               "The containers in the projects of agents have 3 GiB of memory, and your VM has only 2 GiB for them. Nothing is stopped, but exOS refuses each new container until there is room. Stop some, or give the VM more memory."

      assert message(shown, "problems", "disk_full") ==
               "The containers in the projects of agents have 24 GiB of disk, and your VM has only 12 GiB for them. Nothing is stopped, but exOS refuses each new container until there is room. Delete some that you do not need."

      assert changes(ctx) == []

      # One byte too much is not shown as the same amount.
      ProjectIncus.instances!(ctx.incus, [instance("agents", "web", "2147483649", "1GiB")])
      assert message(show(ctx), "problems", "memory_full") =~ "have 2.01 GiB of memory"
      ProjectIncus.instances!(ctx.incus, [instance("agents", "web", "2147483648", "1GiB")])
      assert show(ctx)["problems"] == []
    end

    test "containers that Macus cannot count", ctx do
      exos(ctx)
      active(ctx)
      whole = instance("agents", "web", "1GiB", "2GiB")
      free = put_in(whole["expanded_config"], %{})
      ProjectIncus.instances!(ctx.incus, [whole, %{free | "name" => "free"}])
      shown = show(ctx)

      assert shown["use"] ==
               %{"memory_bytes" => @gib, "disk_bytes" => 2 * @gib, "unlimited" => 1}

      assert message(shown, "notes", "limits") =~ "One has no fixed limits and is not counted."

      ProjectIncus.instances!(ctx.incus, [free, free])
      message = message(show(ctx), "notes", "limits")
      assert message =~ "2 have no fixed limits and are not counted."

      # An answer that is not whole is no number.
      ProjectIncus.instances!(ctx.incus, [whole, Map.delete(whole, "expanded_devices")])
      shown = show(ctx)
      assert shown["use"] == nil
      assert message(shown, "notes", "limits") =~ "It is not known how much they have now."
    end
  end

  test "on the direct path exOS decides nothing, so what only it needs is a note", ctx do
    active(ctx)
    shown = show(ctx)
    assert message(shown, "notes", "active") =~ "exOS is ready for agents in: agents, builds."
    ProjectIncus.put!(ctx.incus, ["agents", "profile", "devices"], %{})
    ProjectIncus.instances!(ctx.incus, [instance("agents", "web", "9GiB", "90GiB")])

    run(ctx, fn ->
      image = Repo.get_by!(Image, name: "debian/13")
      {:ok, _} = Governed.transition(image, Actor.owner(ctx.uid), "remove")
    end)

    deliver!(ctx)
    shown = show(ctx)
    assert shown["problems"] == []
    codes = for note <- shown["notes"], do: note["code"]
    assert ["no_image", "project_not_ready", "active", "limits" | full] = codes
    assert full == ["memory_full", "disk_full"]
    # exOS and the list are the same for both.
    BaselineAppliance.set!(ctx.vm, supported: false)
    assert [%{"code" => "unsupported"}] = show(ctx)["problems"]
  end

  test "nothing is shown on a Macus that sends exOS no list", ctx do
    assert show(ctx) == nil
    assert missing(ctx) == [:exos_baseline]
  end

  test "a look records and sends nothing", ctx do
    exos(ctx)
    active(ctx)
    before = {BaselineAppliance.sent(ctx.vm), events(ctx)}
    show(ctx)
    missing(ctx)
    BaselineAppliance.new_root!(ctx.vm)
    show(ctx)
    missing(ctx)
    refuse!(ctx, "policy_malformed")
    show(ctx)
    missing(ctx)
    assert {BaselineAppliance.sent(ctx.vm), events(ctx)} == before
    assert changes(ctx) == []
  end

  # Setup.

  defp exos(ctx) do
    run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
    :ok
  end

  # The list is on the appliance, and exOS has not read it.
  defp delivering(ctx) do
    seed = BaselineAppliance.get(ctx.vm, :seed)
    BaselineAppliance.set!(ctx.vm, seed: Map.put(seed, "state", "installed"))

    opts = [
      client: ctx.runtime,
      seed: {__MODULE__, :no_seed, []},
      compare: {__MODULE__, :compared, [ctx.vm]},
      baseline: {BaselineDelivery, :bring_in_line, [ctx.state]},
      interval_ms: 3_600_000,
      name: {:via, Registry, {Store.registry(), key(ctx)}}
    ]

    start_supervised!({SeedDelivery, opts})
    check!(ctx)
    :ok
  end

  defp active(ctx) do
    delivering(ctx)
    BaselineAppliance.look(ctx.vm)
    check!(ctx)
    settled!(ctx)
  end

  # What a check says, until nothing changes.
  defp deliver!(ctx) do
    for _ <- 1..2 do
      check!(ctx)
      found = :sys.get_state(pid(ctx)).had
      BaselineAppliance.look(ctx.vm)
      settled!(ctx)
      found
    end
  end

  # The projects that the certificate covers and the images follow.
  defp settled!(ctx) do
    for process <- [Incus.Access.Delivery, Incus.Images],
        [{pid, _}] <- [Registry.lookup(Store.registry(), {process, gateway(ctx)})] do
      if process == Incus.Access.Delivery, do: Incus.Access.Delivery.kick(ctx.state)
      :sys.get_state(pid, 15_000)
    end

    :ok
  end

  defp resize!(ctx, cpus, memory, disk) do
    configure!(ctx, cpus, memory, disk)
    deliver!(ctx)
  end

  defp configure!(ctx, cpus, memory, disk) do
    config = %{"cpu_count" => cpus, "memory_mib" => memory, "data_disk_gib" => disk}
    BaselineAppliance.set!(ctx.vm, config: config)
  end

  defp check!(ctx) do
    SeedDelivery.kick(ctx.state)
    :sys.get_state(pid(ctx))
  end

  defp key(ctx), do: {SeedDelivery, gateway(ctx)}
  defp gateway(ctx), do: Configuration.gateway_dir(ctx.state)

  defp pid(ctx) do
    [{pid, _}] = Registry.lookup(Store.registry(), key(ctx))
    pid
  end

  # As if what the process saw had been so for this many seconds longer.
  defp later!(ctx, seconds) do
    :sys.replace_state(pid(ctx), fn state ->
      key = {BaselineDelivery, gateway(ctx)}

      Registry.update_value(Store.registry(), key, fn %{seen: {word, since}} = value ->
        %{value | seen: {word, since - seconds * 1_000}}
      end)

      state
    end)
  end

  defp stop!(ctx) do
    AccessProgram.change(ctx.program, runtime: "stopped")
    BaselineAppliance.set!(ctx.vm, get: %{status: 503, body: %{}})
  end

  defp refuse!(ctx, reason, highest \\ 0) do
    bytes = List.last(BaselineAppliance.baselines(ctx.vm))

    report =
      BaselineAppliance.fixture("refused", %{
        ["target"] => "vz",
        ["document", "sha256"] => BaselineAppliance.sha256(bytes),
        ["document", "reason"] => reason,
        ["highest_revision"] => highest
      })

    BaselineAppliance.set!(ctx.vm, file: bytes, report: report)
  end

  defp images!(ctx) do
    client = {__MODULE__, :client, [ctx.client]}
    start_supervised!({Incus.Images, state: ctx.state, uid: ctx.uid, client: client})
  end

  # exOS has a document that Macus did not write, and that names this.
  defp owns!(ctx, names) do
    names = Map.merge(%{"projects" => %{}, "images" => %{}, "limits" => %{}}, names)
    revision = System.unique_integer([:positive, :monotonic])

    {:ok, _} =
      run(ctx, fn ->
        Repo.transaction(fn -> OwnerGrants.seen!(revision, "sha256:#{revision}", names) end)
      end)
  end

  defp refused!(ctx, code) do
    revision = System.unique_integer([:positive, :monotonic])

    {:ok, _} =
      run(ctx, fn ->
        Repo.transaction(fn ->
          revision
          |> OwnerGrants.create!("sha256:#{revision}")
          |> OwnerGrants.answer!("refuse", code)
        end)
      end)
  end

  defp opening!(ctx, name) do
    run(ctx, fn ->
      {:ok, _token, client} = Agents.add(ctx.uid, "claude", true)
      {:ok, _, _} = Agents.complete(ctx.uid, "claude", client.bearer_token.token_id)
      address = %Source{kind: :repository, address: "example.com/fixture/" <> name}
      {:ok, project} = Projects.open(ctx.uid, address, name, "agent:claude")
      {:ok, project} = Projects.made(project.id)
      project
    end)
  end

  defp instance(project, name, memory, disk, code \\ 103) do
    %{
      "name" => name,
      "project" => project,
      "type" => "container",
      "status_code" => code,
      "expanded_config" => %{"limits.cpu" => "1", "limits.memory" => memory},
      "expanded_devices" => %{
        "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => disk}
      }
    }
  end

  defp image!(name), do: created!(%Image{name: name}, "add")

  defp version!(image, letter) do
    version =
      created!(
        %ImageVersion{
          agent_image_id: image.id,
          fingerprint: print(letter),
          released_at: ~U[2026-12-29 05:24:00.000000Z]
        },
        "copy"
      )

    {:ok, version} = Governed.transition(version, Actor.system(), "take")
    version
  end

  defp created!(record, event) do
    record = Repo.insert!(record)
    {:ok, _} = Governed.created(record, Actor.system(), event)
    record
  end

  defp print(letter), do: String.duplicate(letter, 64)

  # Results.

  # As the owner's commands get it.
  defp show(ctx) do
    conn =
      Plug.Test.conn(:get, "/control/exos-baseline")
      |> Macus.Control.Router.call(%{store: ctx.store})

    assert conn.status == 200
    Jason.decode!(conn.resp_body)["baseline"]
  end

  defp missing(ctx), do: Baseline.Status.missing(ctx.state)

  # What changed in Incus. The copies of the image are from the setup.
  defp changes(ctx),
    do:
      for(
        {_, path, _, _} = one <- ProjectIncus.writes(ctx.incus),
        not (path =~ "images"),
        do: one
      )

  defp message(shown, kind, code) do
    assert [message] = for(%{"code" => ^code} = entry <- shown[kind], do: entry["message"])
    message
  end

  defp text(shown),
    do: Enum.map_join(shown["problems"] ++ shown["notes"], "\n", & &1["message"])

  defp events(ctx) do
    run(ctx, fn -> {Repo.aggregate(Store.Event, :count), ExOSBaselines.last()} end)
  end

  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  defp eventually(check, left \\ 500) do
    cond do
      check.() -> :ok
      left == 0 -> flunk("it did not happen")
      true -> Process.sleep(10) && eventually(check, left - 1)
    end
  end
end
