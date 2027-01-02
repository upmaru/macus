defmodule Macus.Incus.ProjectTest do
  use ExUnit.Case, async: true

  alias Macus.{Configuration, Incus, Repo, Store}
  alias Macus.Access.{Agents, Image, Images, ImageVersion, Projects, Source}
  alias Macus.ExOS.Baseline
  alias Macus.Store.{Actor, Governed}
  alias Macus.TestSupport.{PlannedCreates, ProjectIncus, StoreFixtures}
  alias Opsmaru.Incus.Operations.InstancePlan

  @claude "agent:claude"
  @address "github.com/secret-owner/macus"
  @repository %Source{kind: :repository, address: @address}
  @mark "user.macus.agent-project"
  @made "Made by Macus for agents"
  @gib 1_073_741_824

  @image PlannedCreates.listed()
  @older String.duplicate("c3", 32)

  @config %{
    "features.images" => "true",
    "features.profiles" => "true",
    "features.storage.volumes" => "true",
    "features.storage.buckets" => "true",
    "features.networks" => "false",
    "restricted" => "true",
    "restricted.networks.access" => "incusbr0"
  }

  @root %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"}
  @nic %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}

  # What a call that is not interrupted sends.
  @making [
    {"GET", "projects/macus"},
    {"POST", "projects"},
    {"GET", "projects/macus"},
    {"GET", "profiles/default"},
    {"PUT", "profiles/default"},
    {"GET", "profiles/default"},
    {"GET", "images/#{@image}"},
    {"POST", "images"},
    {"GET", "operations/a0000000-0000-4000-8000-000000000001"},
    {"GET", "images/#{@image}"},
    {"GET", "images/aliases/debian%2F13"},
    {"POST", "images/aliases"},
    {"GET", "images/aliases/debian%2F13"}
  ]

  @contents [{"GET", "projects/macus"}, {"GET", "profiles/default"}, {"GET", "images"}]
  @unmaking @contents ++
              [
                {"DELETE", "images/#{@image}"},
                {"GET", "operations/a0000000-0000-4000-8000-000000000001"}
              ] ++ @contents ++ [{"DELETE", "projects/macus"}, {"GET", "projects/macus"}]

  # The operation of an image says nothing that looking at the image does not.
  look? = fn method, path -> method == "GET" and not String.starts_with?(path, "operations") end

  setup do
    root = folder("make")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    StoreFixtures.start!(state, uid)
    {incus, client} = ProjectIncus.start!(root)
    ctx = %{state: state, uid: uid, incus: incus, client: client}

    id =
      run(ctx, fn ->
        {:ok, _token, added} = Agents.add(uid, "claude", true)
        {:ok, _, _} = Agents.complete(uid, "claude", added.bearer_token.token_id)
        image!("debian/13", @image)
        open!(ctx)
      end)

    ctx = Map.put(ctx, :id, id)
    reset!(ctx)
    ctx
  end

  describe "making a project" do
    test "gives it the mark, its number, the profile and the image, and only once", ctx do
      assert make(ctx) == :ok
      assert requests(ctx) == @making
      assert ProjectIncus.projects(ctx.incus) == %{"default" => source(), "macus" => made(ctx.id)}

      # The project itself is asked for outside of it, and everything else inside.
      assert ctx.incus |> ProjectIncus.log() |> Enum.map(&elem(&1, 2)) |> Enum.uniq() ==
               [nil, "macus"]

      # Task 1.5 says when it is open.
      assert record(ctx).current_state == "opening"

      again(ctx)
      assert make(ctx) == :ok
      assert ProjectIncus.writes(ctx.incus) == []
    end

    test "needs no image", ctx do
      run(ctx, fn ->
        Image |> Repo.one!() |> move!("remove")
        assert Images.allowed() == []
      end)

      assert make(ctx) == :ok
      assert %{"images" => images} = ProjectIncus.projects(ctx.incus)["macus"]
      assert images == %{}
      assert requests(ctx) == Enum.take(@making, 6)
    end

    test "takes only the version that the name of an allowed image means now", ctx do
      run(ctx, fn ->
        # In the order of the names and not in the order in which they were allowed.
        alpine = image!("alpine/3.23", print("a1"))
        current = Repo.get_by!(ImageVersion, agent_image_id: alpine.id)
        move!(current, "replace")
        version!(alpine, print("a2"), "take")
        version!(alpine, print("a3"), nil)
        version!(alpine, print("a4"), "fail")
        "gone/1" |> image!(print("a5")) |> move!("remove")
        assert Images.allowed() == [{"alpine/3.23", print("a2")}, {"debian/13", @image}]
      end)

      for text <- ~w(a1 a2 a3 a4 a5), do: known!(ctx, print(text))
      assert make(ctx) == :ok
      %{"images" => images, "aliases" => aliases} = ProjectIncus.projects(ctx.incus)["macus"]
      assert Enum.sort(Map.keys(images)) == Enum.sort([print("a2"), @image])
      assert Enum.sort(Map.keys(aliases)) == ["alpine/3.23", "debian/13"]
    end

    for {{method, path}, index} <- Enum.with_index(@making, 1), how <- [:before, :after] do
      test "goes on after a stop #{how} request #{index}, #{method} #{path}", ctx do
        stopped!(ctx, unquote(index), unquote(how), &make/1)
        assert make(ctx) == :ok

        assert ProjectIncus.projects(ctx.incus) == %{
                 "default" => source(),
                 "macus" => made(ctx.id)
               }

        # What Incus had already done was not asked for again.
        repeated = if unquote(how == :before and method != "GET"), do: 1, else: 0
        assert length(ProjectIncus.writes(ctx.incus)) == 4 + repeated
      end
    end

    for {{method, path}, index} <- Enum.with_index(@making, 1) do
      test "looks again after a lost or a refused answer to request #{index}, #{method} #{path}",
           ctx do
        ProjectIncus.stop_at!(ctx.incus, unquote(index), :lost)
        # A write was carried out, and looking again shows it.
        assert result(make(ctx)) == unquote(if look?.(method, path), do: :unavailable, else: :ok)
        assert make(ctx) == :ok
        assert length(ProjectIncus.writes(ctx.incus)) == 4

        reset!(ctx)
        ProjectIncus.stop_at!(ctx.incus, unquote(index), :refused)

        assert result(make(ctx)) ==
                 unquote(
                   cond do
                     method != "GET" -> :not_done
                     look?.(method, path) -> :unavailable
                     true -> :ok
                   end
                 )

        # It does not try the same again by itself.
        before = length(ProjectIncus.writes(ctx.incus))
        assert before <= 4
        assert make(ctx) == :ok
        assert ProjectIncus.projects(ctx.incus)["macus"] == made(ctx.id)

        assert length(ProjectIncus.writes(ctx.incus)) ==
                 unquote(if method == "GET", do: 4, else: 5)
      end
    end

    test "names the step that failed", ctx do
      for {index, step} <- [{1, :project}, {4, :profile}, {7, {:image, "debian/13"}}] do
        reset!(ctx)
        ProjectIncus.stop_at!(ctx.incus, index, :refused)
        assert make(ctx) == {:error, {step, :unavailable}}
      end
    end
  end

  describe "a project of the same name" do
    test "without the mark or with another number is not touched", ctx do
      number = Integer.to_string(ctx.id + 1)

      for {config, reason} <- [
            {%{}, :foreign},
            {@config, :foreign},
            {%{@config | "restricted" => "false"}, :foreign},
            {Map.put(@config, @mark, number), :other_number},
            {Map.put(@config, @mark, ""), :other_number}
          ] do
        theirs = ProjectIncus.project(%{"config" => config})
        reset!(ctx, %{"macus" => theirs})
        assert make(ctx) == {:error, {:project, reason}}
        # Nothing in it is even read.
        assert requests(ctx) == [{"GET", "projects/macus"}]
      end
    end

    test "that comes in between is not touched either", ctx do
      theirs = ProjectIncus.project(%{"description" => "mine"})

      ProjectIncus.meanwhile!(ctx.incus, 2, fn ->
        ProjectIncus.put!(ctx.incus, ["macus"], theirs)
      end)

      assert make(ctx) == {:error, {:project, :foreign}}
      assert ProjectIncus.projects(ctx.incus)["macus"] == theirs
    end

    test "stays after a cancelled opening", ctx do
      cancel!(ctx)

      for config <- [%{}, Map.put(@config, @mark, "x")] do
        theirs = ProjectIncus.project(%{"config" => config, "description" => @made})
        reset!(ctx, %{"macus" => theirs})
        assert unmake(ctx) == {:ok, :gone}
        assert ProjectIncus.projects(ctx.incus)["macus"] == theirs
        assert ProjectIncus.writes(ctx.incus) == []
      end
    end
  end

  describe "Macus's own project, opened again" do
    test "keeps what is in it and gets what is missing", ctx do
      own =
        ctx.id
        |> made()
        |> put_in(["config", "limits.memory"], "8GiB")
        |> put_in(["config", "user.note"], "mine")
        |> put_in(["profile", "config"], %{"limits.cpu" => "2"})
        |> put_in(["profile", "description"], "mine")
        |> put_in(["profile", "devices"], %{"root" => %{@root | "size" => "10GiB"}})
        |> Map.merge(%{"images" => %{}, "aliases" => %{}, "other" => ["instances/web"]})

      reset!(ctx, %{"macus" => own})
      assert make(ctx) == :ok
      %{"images" => images, "aliases" => aliases} = made(ctx.id)

      assert ProjectIncus.projects(ctx.incus)["macus"] ==
               own
               |> put_in(["profile", "devices", "eth0"], @nic)
               |> Map.merge(%{"images" => images, "aliases" => aliases})

      # Without a size here, exOS refuses each create that does not name one itself.
      ProjectIncus.put!(
        ctx.incus,
        ["macus", "profile", "devices", "root"],
        Map.delete(@root, "size")
      )

      assert make(ctx) == :ok
      assert ProjectIncus.projects(ctx.incus)["macus"]["profile"]["devices"]["root"] == @root
    end

    test "with another setting is left as it is, and the setting is named", ctx do
      for {path, value, step, name} <- [
            {["config", "restricted"], "false", :project, "restricted"},
            {["config", "restricted.networks.access"], "", :project,
             "restricted.networks.access"},
            {["config", "restricted.devices.disk"], "allow", :project, "restricted.devices.disk"},
            {["config", "features.networks"], "true", :project, "features.networks"},
            {["config"], %{@mark => "#{ctx.id}"}, :project, "features.images"},
            {["profile", "config", "security.nesting"], "true", :profile, "security.nesting"},
            {["profile", "devices", "data"], %{"type" => "disk"}, :profile, "data"},
            {["profile", "devices", "eth0", "network"], "other0", :profile, "eth0"},
            {["profile", "devices", "root", "pool"], "other", :profile, "root"},
            {["profile", "devices", "root", "source"], "/", :profile, "root"}
          ] do
        reset!(ctx, %{"macus" => put_in(made(ctx.id), path, value)})
        before = ProjectIncus.projects(ctx.incus)
        assert make(ctx) == {:error, {step, {:changed, name}}}
        assert {ProjectIncus.projects(ctx.incus), ProjectIncus.writes(ctx.incus)} == {before, []}
      end
    end

    test "never loses a profile that somebody changes at the same moment", ctx do
      theirs = %{"root" => %{@root | "size" => "10GiB"}}

      ProjectIncus.meanwhile!(ctx.incus, 5, fn ->
        ProjectIncus.put!(ctx.incus, ["macus", "profile", "devices"], theirs)
      end)

      assert make(ctx) == {:error, {:profile, :not_done}}
      assert ProjectIncus.projects(ctx.incus)["macus"]["profile"]["devices"] == theirs
      assert make(ctx) == :ok

      assert ProjectIncus.projects(ctx.incus)["macus"]["profile"]["devices"] ==
               Map.put(theirs, "eth0", @nic)
    end

    test "is not written without an ETag, which would overwrite any change", ctx do
      own = made(ctx.id)
      image = %{@older => ProjectIncus.image()}
      moved = %{"debian/13" => %{"target" => @older, "description" => @made}}

      for {project, index, step} <- [
            {put_in(own, ["profile", "devices"], %{}), 2, :profile},
            {%{own | "images" => Map.merge(own["images"], image), "aliases" => moved}, 4,
             {:image, "debian/13"}}
          ] do
        reset!(ctx, %{"macus" => project})
        ProjectIncus.stop_at!(ctx.incus, index, :no_etag)
        assert make(ctx) == {:error, {step, :unavailable}}
        assert ProjectIncus.writes(ctx.incus) == []
        assert make(ctx) == :ok
      end
    end

    test "gets the newer version under the name of an image, but no alias of the owner moves",
         ctx do
      for {description, result, target} <- [
            {@made, :ok, @image},
            {"mine", {:error, {{:image, "debian/13"}, {:changed, "debian/13"}}}, @older}
          ] do
        own =
          Map.merge(made(ctx.id), %{
            "images" => %{@older => ProjectIncus.image()},
            "aliases" => %{"debian/13" => %{"target" => @older, "description" => description}}
          })

        reset!(ctx, %{"macus" => own})
        assert make(ctx) == result
        project = ProjectIncus.projects(ctx.incus)["macus"]

        assert project["aliases"]["debian/13"] == %{
                 "target" => target,
                 "description" => description
               }

        assert Enum.sort(Map.keys(project["images"])) == Enum.sort([@image, @older])
      end

      # One of the owner that already names this version is right.
      mine = %{"debian/13" => %{"target" => @image, "description" => "mine"}}
      reset!(ctx, %{"macus" => %{made(ctx.id) | "aliases" => mine}})
      assert make(ctx) == :ok
      assert ProjectIncus.writes(ctx.incus) == []
    end
  end

  test "the names that Incus has are all but the one that Macus made for this record", ctx do
    number = %{"config" => %{@mark => Integer.to_string(ctx.id)}}
    other = %{"config" => %{@mark => "999"}}
    projects = %{"own" => %{}, "macus" => number, "another" => other}
    reset!(ctx, Map.new(projects, fn {name, set} -> {name, ProjectIncus.project(set)} end))
    assert {:ok, names} = Incus.Project.present(ctx.client, ctx.id)
    assert Enum.sort(names) == ["another", "default", "own"]
    assert {:ok, names} = Incus.Project.present(ctx.client, nil)
    assert Enum.sort(names) == ["another", "default", "macus", "own"]
    ProjectIncus.stop_at!(ctx.incus, 1, :refused)
    assert Incus.Project.present(ctx.client, nil) == {:error, :unavailable}
  end

  test "an image that Incus has nowhere ends the opening there, and it goes on later", ctx do
    run(ctx, fn -> image!("alpine/3.23", @older) end)
    known!(ctx, @older)
    ProjectIncus.drop!(ctx.incus, ["default", "images", @image])
    failed = {:error, {{:image, "debian/13"}, :not_done}}
    assert make(ctx) == failed
    assert record(ctx).current_state == "opening"
    project = ProjectIncus.projects(ctx.incus)["macus"]

    assert {Map.keys(project["images"]), Map.keys(project["aliases"])} ==
             {[@older], ["alpine/3.23"]}

    # Each call asks once.
    again(ctx)
    assert make(ctx) == failed
    assert [{"POST", "/1.0/images", "macus", body}] = ProjectIncus.writes(ctx.incus)
    # Without a server Incus connects to none, and this protocol survives that.
    assert %{"server" => "", "protocol" => "direct", "fingerprint" => @image} = body["source"]
    assert body["auto_update"] == false

    known!(ctx, @image)
    assert make(ctx) == :ok
  end

  describe "a cancelled opening" do
    for {{method, path}, index} <- Enum.with_index(@making, 1) do
      test "ends the making at request #{index}, #{method} #{path}, and leaves nothing", ctx do
        ProjectIncus.meanwhile!(ctx.incus, unquote(index), fn -> cancel!(ctx) end)

        # After the last request there is nothing to stop.
        last? = unquote(index >= length(@making) - 1)
        assert make(ctx) == if(last?, do: :ok, else: {:error, :not_opening})
        # The one under way is the last write.
        writes = Enum.count(Enum.take(@making, unquote(index)), &(elem(&1, 0) != "GET"))
        assert length(ProjectIncus.writes(ctx.incus)) == writes

        assert unmake(ctx) == {:ok, :gone}
        assert ProjectIncus.projects(ctx.incus) == %{"default" => source()}
      end
    end

    test "makes nothing any more", ctx do
      cancel!(ctx)
      assert make(ctx) == {:error, :not_opening}
      assert unmake(ctx) == {:ok, :gone}
      assert run(ctx, fn -> Incus.Project.make(ctx.client, 4711) end) == {:error, :not_opening}
      assert ProjectIncus.writes(ctx.incus) == []
    end

    test "without anything of the owner takes image and project away", ctx do
      assert make(ctx) == :ok
      cancel!(ctx)
      again(ctx)
      assert unmake(ctx) == {:ok, :gone}
      assert requests(ctx) == @unmaking
      # The image stays where it came from.
      assert ProjectIncus.projects(ctx.incus) == %{"default" => source()}
      again(ctx)
      assert unmake(ctx) == {:ok, :gone}
      assert requests(ctx) == [{"GET", "projects/macus"}]
    end

    for {{method, path}, index} <- Enum.with_index(@unmaking, 1), how <- [:before, :after] do
      test "goes on after a stop #{how} request #{index}, #{method} #{path}", ctx do
        cancel!(ctx)
        reset!(ctx, %{"macus" => made(ctx.id)})
        stopped!(ctx, unquote(index), unquote(how), &unmake/1)
        assert unmake(ctx) == {:ok, :gone}
        assert ProjectIncus.projects(ctx.incus) == %{"default" => source()}
        repeated = if unquote(how == :before and method != "GET"), do: 1, else: 0
        assert length(ProjectIncus.writes(ctx.incus)) == 2 + repeated
      end
    end

    test "is not finished as long as Incus does not do it", ctx do
      cancel!(ctx)

      for {index, reason} <-
            [{1, :unavailable}, {2, :unavailable}, {3, :unavailable}] ++
              [{4, :not_done}, {9, :not_done}] do
        reset!(ctx, %{"macus" => made(ctx.id)})
        ProjectIncus.stop_at!(ctx.incus, index, :refused)
        assert unmake(ctx) == {:error, {:project, reason}}
        assert unmake(ctx) == {:ok, :gone}
      end
    end

    test "with something in it that Macus did not make changes nothing", ctx do
      cancel!(ctx)
      own = made(ctx.id)
      unmarked = Map.put(own["images"][@image], "properties", %{"os" => "Debian"})
      marked = %{"properties" => %{@mark => "#{ctx.id + 1}"}}

      for {path, value} <- [
            {["other"], ["instances/web"]},
            {["other"], ["storage-pools/default/volumes/custom/data"]},
            {["images", @older], ProjectIncus.image()},
            {["images", @image], unmarked},
            {["images", @older], marked},
            {["aliases", "mine"], %{"target" => @image, "description" => "mine"}},
            {["config", "limits.memory"], "8GiB"},
            {["config", "restricted"], "false"},
            {["description"], "mine"},
            {["profile", "config"], %{"limits.cpu" => "2"}},
            {["profile", "devices", "root", "size"], "10GiB"}
          ] do
        kept = put_in(own, path, value)
        reset!(ctx, %{"macus" => kept})
        assert unmake(ctx) == {:ok, :kept}
        assert ProjectIncus.projects(ctx.incus)["macus"] == kept
        assert ProjectIncus.writes(ctx.incus) == []
      end
    end

    test "keeps an instance that comes in between", ctx do
      cancel!(ctx)
      add = fn -> ProjectIncus.put!(ctx.incus, ["macus", "other"], ["instances/web"]) end

      for index <- [4, 9] do
        reset!(ctx, %{"macus" => made(ctx.id)})
        ProjectIncus.meanwhile!(ctx.incus, index, add)
        assert unmake(ctx) == {:ok, :kept}
        assert ProjectIncus.projects(ctx.incus)["macus"]["other"] == ["instances/web"]
      end
    end

    test "is not one that the owner closed, or opens again", ctx do
      own = made(ctx.id)
      reset!(ctx, %{"macus" => own})
      refused = {:error, :not_cancelled}
      assert unmake(ctx) == refused

      # Opened again while Macus takes it away: the image is gone, and nothing else goes.
      cancel!(ctx)
      ProjectIncus.meanwhile!(ctx.incus, 4, fn -> run(ctx, fn -> open!(ctx) end) end)
      assert unmake(ctx) == refused
      assert Map.keys(ProjectIncus.projects(ctx.incus)) == ["default", "macus"]
      assert make(ctx) == :ok
      assert ProjectIncus.projects(ctx.incus)["macus"] == own

      again(ctx)
      run(ctx, fn -> {:ok, _} = StoreFixtures.opened(ctx.id) end)
      assert unmake(ctx) == refused
      assert make(ctx) == {:error, :not_opening}
      cancel!(ctx)
      assert run(ctx, &Projects.cancelled/0) == []
      assert unmake(ctx) == refused
      assert ProjectIncus.log(ctx.incus) == []
    end
  end

  test "the address is in no request, log, error or crash report", ctx do
    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        stopped!(ctx, 2, :before, &make/1)
        ProjectIncus.stop_at!(ctx.incus, 5, :refused)
        error = make(ctx)

        # A store that is not there makes it raise.
        {pid, ref} = spawn_monitor(fn -> Incus.Project.make(ctx.client, ctx.id) end)
        assert_receive {:DOWN, ^ref, :process, ^pid, crash}
        Process.sleep(50)
        {error, crash}
      end)

    assert {{:error, {:profile, :not_done}}, {_exception, [_ | _]}} = result
    assert log =~ "Incus.Project"
    seen = inspect({result, log, ProjectIncus.log(ctx.incus)}, limit: :infinity)
    assert seen =~ "macus"
    refute seen =~ "secret-owner"
  end

  describe "a create in the project" do
    test "is planned with its profile and image, and the baseline allows all of it", ctx do
      assert make(ctx) == :ok
      %{"plan" => plan, "effects" => effects} = planned(ctx)
      assert {plan["project"], plan["image"]["fingerprint"]} == {"macus", @image}
      assert effects["profiles"] == ["default"]
      assert effects["networks"] == ["incusbr0"]
      assert effects["limits"]["disk_bytes"] == 2 * @gib
      assert PlannedCreates.violations(effects, creates()) == %{}
    end

    test "is refused without a size of the disk in the profile, unless the agent names one",
         ctx do
      unsized = Map.delete(@root, "size")
      reset!(ctx, %{"macus" => put_in(made(ctx.id), ["profile", "devices", "root"], unsized)})
      %{"effects" => effects} = planned(ctx)
      assert effects["limits"]["disk_bytes"] == nil
      assert PlannedCreates.violations(effects, creates()) == %{limits: ["disk_bytes"]}

      %{"effects" => effects} = planned(ctx, %{"devices" => %{"root" => @root}})
      assert effects["limits"]["disk_bytes"] == 2 * @gib
      assert PlannedCreates.violations(effects, creates()) == %{}
    end

    # The opt-in script `check-exos-policy.exs` shows with exOS's own code that a create
    # with these effects fits.
    test "has the effects of one with the appliance's profile", ctx do
      assert make(ctx) == :ok
      root = folder("plan")
      File.mkdir!(root)
      File.chmod!(root, 0o700)
      on_exit(fn -> File.rm_rf!(root) end)
      {"the appliance's profile", appliance} = hd(PlannedCreates.cases())

      [there, here] =
        for {input, opts} <- [
              PlannedCreates.start!(root, appliance),
              PlannedCreates.in_project(ctx.client, "macus")
            ] do
          {:ok, %{"effects" => effects}} = InstancePlan.prepare(input, opts)
          effects
        end

      assert here == %{there | "project" => "macus"}
    end

    test "would have no disk and no network with the profile that Incus makes", ctx do
      empty = put_in(made(ctx.id), ["profile", "devices"], %{})
      reset!(ctx, %{"macus" => empty})
      %{"effects" => effects} = planned(ctx)
      assert {effects["networks"], effects["devices"]} == {[], []}
    end
  end

  defp planned(ctx, more \\ %{}) do
    {input, opts} = PlannedCreates.in_project(ctx.client, "macus")
    assert {:ok, planned} = InstancePlan.prepare(Map.merge(input, more), opts)
    planned
  end

  # What the baseline allows for a create in this project.
  defp creates do
    {:ok, baseline} =
      Baseline.build(
        %{
          host: %{host: "vz", target: "vz-1", gateway: "macus"},
          vm: %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib},
          projects: ["macus"],
          images: [@image]
        },
        1
      )

    [_, creates] = Jason.decode!(baseline.bytes)["grants"]
    creates
  end

  # The scripted Incus.

  defp source, do: ProjectIncus.project(%{"images" => %{@image => ProjectIncus.image()}})

  defp made(id) do
    number = Integer.to_string(id)

    ProjectIncus.project(%{
      "description" => @made,
      "config" => Map.put(@config, @mark, number),
      "profile" => %{
        "description" => "Default Incus profile for project macus",
        "config" => %{},
        "devices" => %{"root" => @root, "eth0" => @nic}
      },
      "images" => %{
        @image => %{
          "properties" => %{"os" => "Debian", @mark => number},
          "auto_update" => false,
          "profiles" => ["default"]
        }
      },
      "aliases" => %{"debian/13" => %{"target" => @image, "description" => @made}}
    })
  end

  defp reset!(ctx, projects \\ %{}),
    do: ProjectIncus.reset!(ctx.incus, Map.put(projects, "default", source()))

  defp again(ctx), do: ProjectIncus.reset!(ctx.incus, ProjectIncus.projects(ctx.incus))

  defp known!(ctx, fingerprint),
    do: ProjectIncus.put!(ctx.incus, ["default", "images", fingerprint], ProjectIncus.image())

  defp requests(ctx) do
    for {method, path, _project, _body} <- ProjectIncus.log(ctx.incus),
        do: {method, String.replace_prefix(path, "/1.0/", "")}
  end

  # As if the server stopped at request `index`.
  defp stopped!(ctx, index, how, fun) do
    ProjectIncus.stop_at!(ctx.incus, index, how)
    {pid, ref} = spawn_monitor(fn -> fun.(ctx) end)
    assert_receive :stopped, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # A socket path has to be short, and other test runs use the same folder.
  defp folder(name) do
    random = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    Path.join("/private/tmp", "macus-#{name}-#{random}")
  end

  # The store.

  defp make(ctx), do: run(ctx, fn -> Incus.Project.make(ctx.client, ctx.id) end)
  defp unmake(ctx), do: run(ctx, fn -> Incus.Project.unmake(ctx.client, ctx.id) end)
  defp result(:ok), do: :ok
  defp result({:error, {_step, reason}}), do: reason
  defp record(ctx), do: run(ctx, fn -> Repo.get!(Macus.Access.Project, ctx.id) end)

  defp open!(ctx) do
    {:ok, project} = Projects.open(ctx.uid, @repository, "macus", @claude)
    project.id
  end

  # Cancels an opening, and closes an open one.
  defp cancel!(ctx) do
    run(ctx, fn ->
      %{revision: revision} = Repo.get!(Macus.Access.Project, ctx.id)
      {:ok, _} = Projects.close(ctx.uid, {ctx.id, revision})
    end)
  end

  defp image!(name, fingerprint) do
    image = created!(%Image{name: name}, "add")
    version!(image, fingerprint, "take")
    image
  end

  defp version!(image, fingerprint, event) do
    version =
      created!(
        %ImageVersion{
          agent_image_id: image.id,
          fingerprint: fingerprint,
          released_at: ~U[2026-12-29 05:24:00.000000Z]
        },
        "copy"
      )

    version = if event, do: move!(version, event), else: version
    # exOS uses a baseline with it.
    if event == "take", do: move!(version, "list"), else: version
  end

  defp created!(record, event) do
    record = Repo.insert!(record)

    {:ok, _} =
      Governed.created(record, Actor.system(), event)

    record
  end

  defp move!(record, event) do
    {:ok, record} = Governed.transition(record, Actor.system(), event)
    record
  end

  defp print(text), do: String.duplicate(text, 32)

  defp run(ctx, fun), do: Store.run(ctx.state, fun)
end
