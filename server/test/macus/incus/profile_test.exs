defmodule Macus.Incus.ProfileTest do
  # Design decision 2 of `deliver-exos-baseline`: what a project that the owner made needs.
  # Incus is scripted, and the planner is the one that exOS uses.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.ExOS.Baseline
  alias Macus.Incus.Profile
  alias Macus.TestSupport.{PlannedCreates, ProjectIncus}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.Operations.InstancePlan
  alias Opsmaru.Incus.Response

  @gib 1_073_741_824
  @image PlannedCreates.listed()
  @root %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"}
  @nic %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
  @good %{"root" => @root, "eth0" => @nic}
  @secret "secret-value"

  @add_disk "incus profile device add macus:default root disk path=/ pool=default size=2GiB --project agents"
  @add_network "incus profile device add macus:default eth0 nic network=incusbr0 name=eth0 --project agents"

  # `{what, config, devices, codes, a part of the texts, commands}`. Each has one or more
  # problems, or none.
  @profiles [
    {"the appliance's own", %{}, @good, [], "", []},
    {"limits for CPU and memory", %{"limits.cpu" => "2", "limits.memory" => "1GiB"}, @good, [],
     "", []},
    {"a disk without a size, which the agent can name", %{},
     %{@good | "root" => Map.delete(@root, "size")}, [], "", []},
    {"other names and a second disk", %{},
     %{
       "disk" => @root,
       "net" => @nic,
       "data" => %{"type" => "disk", "pool" => "default", "source" => "data", "path" => "/data"}
     }, [], "", []},
    {"an empty one", %{}, %{}, ["no_disk", "no_network"],
     "Its profile has no disk. Its profile has no network.", [@add_disk, @add_network]},
    {"no disk", %{}, %{"eth0" => @nic}, ["no_disk"], "Its profile has no disk.", [@add_disk]},
    {"no network", %{}, %{"root" => @root}, ["no_network"], "Its profile has no network.",
     [@add_network]},
    {"a disk that is not the root", %{},
     %{
       "eth0" => @nic,
       "data" => %{"type" => "disk", "pool" => "default", "source" => "data", "path" => "/data"}
     }, ["no_disk"], "Its profile has no disk.", [@add_disk]},
    {"no root, and its name in use", %{},
     %{
       "eth0" => @nic,
       "root" => %{"type" => "disk", "pool" => "default", "source" => "data", "path" => "/data"}
     }, ["no_disk"], "Another device has the name root already.", []},
    {"other settings", %{"user.note" => @secret, "security.nesting" => "true"}, @good,
     ["setting"], "settings that exOS does not allow: security.nesting, user.note.", []},
    {"another way to limit memory",
     %{"limits.memory" => "1GiB", "limits.memory.enforce" => "soft"}, @good, ["setting"],
     "limits.memory.enforce", []},
    {"a device of another type", %{},
     Map.put(@good, "web", %{"type" => "proxy", "connect" => @secret, "listen" => "tcp::80"}),
     ["device"], "the device web, of a type that exOS does not allow.", []},
    {"a folder of the VM", %{},
     Map.put(@good, "data", %{"type" => "disk", "source" => "/#{@secret}", "path" => "/data"}),
     ["device"], "the device data, a disk outside the storage pools of Incus.", []},
    {"a folder of the VM beside a pool", %{},
     Map.put(@good, "data", %{
       "type" => "disk",
       "pool" => "default",
       "source" => "/#{@secret}",
       "path" => "/data"
     }), ["device"], "the device data, a folder of the VM.", []},
    {"another network", %{}, %{@good | "eth0" => %{@nic | "network" => @secret}}, ["device"],
     "the device eth0, which does not have network=incusbr0.", []},
    {"everything at once", %{"security.nesting" => "true"},
     %{"gpu" => %{"type" => "gpu"}, "eth0" => %{"type" => "none"}},
     ["setting", "device", "device", "no_disk", "no_network"],
     "Another device has the name eth0 already.", [@add_disk]}
  ]

  setup do
    name = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    root = Path.join("/private/tmp", "macus-check-#{name}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    {incus, client} = ProjectIncus.start!(root)
    ctx = %{state: state, uid: File.lstat!(root).uid, incus: incus, client: client}
    put!(ctx, %{}, %{})
    ctx
  end

  for {what, _, _, _, _, _} <- @profiles do
    test "a profile with #{what}", ctx do
      {_, config, devices, codes, text, commands} = List.keyfind(@profiles, unquote(what), 0)
      put!(ctx, config, devices)

      case check(ctx) do
        [] ->
          assert codes == []

        [finding] ->
          assert %{"project" => "agents", "state" => "not_ready"} = finding
          assert Enum.map(finding["problems"], & &1["code"]) == codes
          assert Enum.map_join(finding["problems"], " ", & &1["message"]) =~ text
          assert finding["commands"] == commands
          refute inspect(finding, limit: :infinity) =~ @secret
      end

      assert ProjectIncus.writes(ctx.incus) == []

      # exOS refuses a create exactly for the same settings and devices. What is missing
      # is not refused, but such a container has no disk or no network.
      {_effects, violations} = planned(ctx)

      assert Map.delete(violations, :limits) != %{} ==
               Enum.any?(codes, &(&1 in ~w(setting device)))

      # This create names CPUs and memory and no disk, so the profile has to have its size.
      sized? = Enum.any?(Map.values(devices), &match?(%{"path" => "/", "size" => _}, &1))
      assert "disk_bytes" in Map.get(violations, :limits, []) == not sized?
      if codes == [] and sized?, do: assert(violations == %{})
    end
  end

  test "a disk without a size is refused while the agent names none, and the check is silent",
       ctx do
    put!(ctx, %{}, %{@good | "root" => Map.delete(@root, "size")})
    assert check(ctx) == []
    {effects, violations} = planned(ctx)
    assert effects["limits"]["disk_bytes"] == nil
    assert violations == %{limits: ["disk_bytes"]}

    {effects, violations} = planned(ctx, %{"devices" => %{"root" => @root}})
    assert effects["limits"]["disk_bytes"] == 2 * @gib
    assert violations == %{}
  end

  test "each setting of Incus that the baseline lists is known here, and no other", ctx do
    {_, creates} = baseline()
    assert creates["config_keys"] == ["limits.cpu", "limits.memory"]
    assert creates["device_types"] == ["disk", "nic"]
    assert creates["networks"] == ["incusbr0"]
    put!(ctx, Map.new(creates["config_keys"], &{&1, "1"}), @good)
    assert check(ctx) == []
  end

  describe "the shown commands" do
    test "make an empty project ready, in any order", ctx do
      for order <- [& &1, &Enum.reverse/1] do
        put!(ctx, %{}, %{})
        [%{"commands" => [_, _] = commands}] = check(ctx)
        for command <- order.(commands), do: assert(run(ctx, command) == :ok)
        assert check(ctx) == []
        assert profile(ctx) == %{"config" => %{}, "description" => "", "devices" => @good}

        {effects, violations} = planned(ctx)
        assert effects["networks"] == ["incusbr0"]
        assert [%{"type" => "nic"}, %{"type" => "disk"}] = effects["devices"]
        assert effects["limits"]["disk_bytes"] == 2 * @gib
        assert violations == %{}
      end
    end

    test "can be run one at a time, and the next check shows what is left", ctx do
      [%{"commands" => [disk, network]}] = check(ctx)
      assert run(ctx, disk) == :ok
      assert [%{"commands" => [^network], "problems" => [%{"code" => "no_network"}]}] = check(ctx)
      # A second time it changes nothing.
      assert run(ctx, disk) == {:error, :exists}
      assert run(ctx, network) == :ok
      assert check(ctx) == []
    end

    for {what, config, devices, _, _, [_ | _]} <- @profiles do
      test "work with #{what} and change nothing else", ctx do
        before = unquote(Macro.escape(devices))
        put!(ctx, unquote(Macro.escape(config)), before)
        [%{"commands" => commands}] = check(ctx)
        for command <- commands, do: assert(run(ctx, command) == :ok)
        assert Map.take(profile(ctx)["devices"], Map.keys(before)) == before
        assert profile(ctx)["config"] == unquote(Macro.escape(config))

        left =
          for %{"problems" => problems} <- check(ctx), %{"code" => code} <- problems, do: code

        refute "no_disk" in left
      end
    end

    test "name the project that lacks something, and no other project changes", ctx do
      ProjectIncus.put!(ctx.incus, ["builds"], ProjectIncus.project())
      [_, %{"project" => "builds", "commands" => commands}] = check(ctx, ["agents", "builds"])
      for command <- commands, do: assert(run(ctx, command) == :ok)
      assert [%{"project" => "agents"}] = check(ctx, ["agents", "builds"])
      assert profile(ctx)["devices"] == %{}
    end
  end

  # `AllowInstanceCreation` in Incus 7.0.1, by its source. It was not tried.
  test "any list of image servers in a restricted project", ctx do
    put!(ctx, %{}, @good)
    key = "restricted.images.servers"

    for {config, refused?} <- [
          {%{"restricted" => "true", key => @secret}, true},
          {%{"restricted" => "1", key => "a.example,b.example"}, true},
          # Also with the server from which Macus copies images.
          {%{"restricted" => "true", key => "images.linuxcontainers.org"}, true},
          {%{"restricted" => "true", key => "a.example, images.linuxcontainers.org"}, true},
          {%{"restricted" => "true", key => ""}, false},
          {%{"restricted" => "true"}, false},
          # Incus does not look at it then.
          {%{"restricted" => "false", key => "a.example"}, false},
          {%{key => "a.example"}, false}
        ] do
      ProjectIncus.put!(ctx.incus, ["agents", "config"], config)

      if refused? do
        assert [%{"problems" => [problem], "commands" => []} = finding] = check(ctx)
        assert %{"code" => "image_servers", "message" => message} = problem
        assert message =~ "Its setting #{key} has a value"
        assert message =~ "Remove the setting."
        # Another server on the list would not help.
        refute inspect(finding) =~ "linuxcontainers"
        refute inspect(finding) =~ "example"
        refute inspect(finding) =~ @secret
      else
        assert check(ctx) == []
      end
    end
  end

  test "a project without its own profiles gets no command that changes another one", ctx do
    for {value, commands} <- [{"false", []}, {"0", []}, {"true", [@add_disk, @add_network]}] do
      ProjectIncus.put!(ctx.incus, ["agents", "config"], %{"features.profiles" => value})
      assert [%{"commands" => ^commands, "problems" => [disk, network]}] = check(ctx)
      assert {disk["code"], network["code"]} == {"no_disk", "no_network"}
      assert commands != [] or disk["message"] =~ "It is the one of the project default."
    end
  end

  test "a project that Incus does not have", ctx do
    assert [%{"project" => "gone", "state" => "not_ready", "commands" => []} = finding] =
             check(ctx, ["gone"])

    assert [%{"code" => "no_project"}] = finding["problems"]
  end

  describe "without an answer, it is not known" do
    test "if one of the requests fails, and the next project is still read", ctx do
      ProjectIncus.put!(ctx.incus, ["builds"], ProjectIncus.project())

      for number <- [1, 2], how <- [:refused, :lost] do
        ProjectIncus.stop_at!(ctx.incus, number, how)

        assert [%{"project" => "agents"} = first, %{"project" => "builds"} = second] =
                 check(ctx, ["agents", "builds"])

        assert first == unknown("agents")
        assert second["state"] == "not_ready"
      end
    end

    test "if the project goes away between them", ctx do
      ProjectIncus.meanwhile!(ctx.incus, 2, fn -> ProjectIncus.drop!(ctx.incus, ["agents"]) end)
      assert check(ctx) == [unknown("agents")]
    end

    test "if Incus takes too long", ctx do
      ProjectIncus.stop_at!(ctx.incus, 1, :before)
      assert check(ctx) == [unknown("agents")]
      assert_received :stopped
    end

    test "if the time for all projects is over, and nothing more is asked", ctx do
      before = length(ProjectIncus.log(ctx.incus))

      assert Profile.check(ctx.state, ctx.uid, ["agents", "builds"], all_ms: 0) ==
               [unknown("agents"), unknown("builds")]

      assert length(ProjectIncus.log(ctx.incus)) == before
    end

    test "if others could write to the socket, and nothing is sent to it", ctx do
      File.chmod!(Configuration.incus_socket(ctx.state), 0o666)
      assert check(ctx) == [unknown("agents")]
      assert ProjectIncus.log(ctx.incus) == []
    end

    test "if the runtime is off", ctx do
      socket = Configuration.incus_socket(ctx.state)
      File.rename!(socket, socket <> ".off")
      assert check(ctx, ["agents", "builds"]) == [unknown("agents"), unknown("builds")]

      # A file of this name is no socket.
      File.write!(socket, "")
      assert check(ctx) == [unknown("agents")]
    end
  end

  test "nothing of it is logged, and without names nothing is asked", ctx do
    put!(ctx, %{"user.note" => @secret}, %{})

    log =
      capture_log([level: :debug], fn ->
        assert [_] = check(ctx)
        assert check(ctx, []) == []
      end)

    refute log =~ @secret
    refute log =~ "incus profile"
    assert length(ProjectIncus.log(ctx.incus)) == 2
  end

  defp check(ctx, names \\ ["agents"]), do: Profile.check(ctx.state, ctx.uid, names)

  defp unknown(name),
    do: %{"project" => name, "state" => "unknown", "problems" => [], "commands" => []}

  # The project `agents` with this profile, and the image that the baseline lists.
  defp put!(ctx, config, devices) do
    project =
      ProjectIncus.project(%{
        "config" => %{"restricted" => "true"},
        "profile" => %{"description" => "", "config" => config, "devices" => devices},
        "images" => %{@image => Map.put(ProjectIncus.image(), "profiles", ["default"])},
        "aliases" => %{"debian/13" => %{"target" => @image, "description" => ""}}
      })

    ProjectIncus.reset!(ctx.incus, %{"agents" => project})
  end

  defp profile(ctx), do: ProjectIncus.projects(ctx.incus)["agents"]["profile"]

  # What an agent's create there uses, and what of it the baseline does not allow.
  defp planned(ctx, more \\ %{}) do
    {input, opts} = PlannedCreates.in_project(ctx.client, "agents")
    assert {:ok, %{"effects" => effects}} = InstancePlan.prepare(Map.merge(input, more), opts)
    {_, creates} = baseline()
    {effects, PlannedCreates.violations(effects, creates)}
  end

  defp baseline do
    {:ok, baseline} =
      Baseline.build(
        %{
          host: %{host: "vz", target: "vz-1", gateway: "macus"},
          vm: %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib},
          projects: ["agents"],
          images: [@image]
        },
        1
      )

    [reads, creates] = Jason.decode!(baseline.bytes)["grants"]
    {reads, creates}
  end

  # As `incus profile device add` does: it reads the profile, refuses a name that is in
  # use, and writes it back with the ETag.
  defp run(ctx, command) do
    ~w(incus profile device add) ++ [target, device, type | rest] = String.split(command, " ")
    ["macus", profile] = String.split(target, ":")
    {values, ["--project", project]} = Enum.split(rest, -2)
    fields = Map.new(values, &(&1 |> String.split("=", parts: 2) |> List.to_tuple()))
    inside = Incus.project(ctx.client, project)

    {:ok, %Response{metadata: model, etag: etag}} =
      Incus.call(inside, "GetProfile", %{"name" => profile})

    data = Map.take(model.data, ["config", "description", "devices"])

    if data["devices"][device] do
      {:error, :exists}
    else
      body = put_in(data["devices"][device], Map.put(fields, "type", type))
      {:ok, _} = Incus.call(inside, "UpdateProfile", %{"name" => profile}, body: body, etag: etag)
      :ok
    end
  end
end
