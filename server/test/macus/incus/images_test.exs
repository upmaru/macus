defmodule Macus.Incus.ImagesTest do
  @moduledoc """
  The commands for images from the catalog to the owner grants, with each step of design
  decision 6 of `deliver-exos-baseline`. The image server, Incus, the appliance and the
  policy of exOS are scripts on this Mac. Nothing is evidence about the real ones.
  """

  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Ecto.Query

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Grant, Images, ImageVersion, Project, Projects, Source}
  alias Macus.ExOS.{BaselineDelivery, Client, Key, OwnerGrantsDelivery}
  alias Macus.Store.{Event, ExOSIdentity, WorkloadRoutes}

  alias Macus.TestSupport.{
    BaselineAppliance,
    ExOSPolicy,
    ExOSRouter,
    ImageServer,
    ProjectIncus,
    StoreFixtures
  }

  @create "incus_instance_create"
  @host "images.linuxcontainers.org"
  @mark "user.macus.agent-project"
  @made "Made by Macus for agents"
  @first "20261229_05:24"
  @second "20270101_05:24"

  setup do
    root = Path.join(System.tmp_dir!(), "mim-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    store = StoreFixtures.start!(state, uid)
    {incus, client} = ProjectIncus.start!(root)
    images = ImageServer.start!(root)

    ctx = %{state: state, uid: uid, store: store, incus: incus, server: images, client: client}
    projects!(ctx, ~w(agents builds tools))
    publish!(ctx, %{"debian/13" => %{@first => "a"}, "alpine/3.23" => %{@first => "b"}})
    images!(ctx)
    ctx
  end

  # Starts the process again, as a new server would.
  defp images!(ctx, client \\ nil, more \\ []) do
    _ = stop_supervised(Macus.Incus.Images)
    client = {__MODULE__, :client, [client || ctx.client]}
    opts = [state: ctx.state, uid: ctx.uid, client: client, catalog: ctx.server.opts]
    start_supervised!({Macus.Incus.Images, opts ++ more})
  end

  def client(:none), do: {:error, :runtime_not_ready}
  def client(client), do: {:ok, client}

  # Both the catalog and what Incus gets from there.
  defp publish!(ctx, images) do
    products = for {name, versions} <- images, do: ImageServer.product(name, versions)
    ImageServer.publish!(ctx.server, products)
    letters = for {_, versions} <- images, {_, letter} <- versions, is_binary(letter), do: letter
    ProjectIncus.offer!(ctx.incus, Enum.map(letters, &print/1))
  end

  defp projects!(ctx, names) do
    StoreFixtures.projects!(ctx.state, ctx.uid, names)

    ProjectIncus.reset!(
      ctx.incus,
      Map.new(["default" | names], &{&1, ProjectIncus.project()})
    )
  end

  defp print(letter), do: String.duplicate(letter, 64)
  defp run(ctx, fun), do: Store.run(ctx.state, fun)

  # As the owner does it, over the control socket.
  defp control(ctx, method, path, body \\ nil) do
    conn =
      Plug.Test.conn(method, "/control/agent-images" <> path, body && Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Macus.Control.Router.call(%{store: ctx.store})

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp plan(ctx, body), do: control(ctx, :post, "/plan", body)
  defp confirm(ctx, id), do: run(ctx, fn -> Macus.Incus.Images.confirm(ctx.state, id, 0) end)

  defp do!(ctx, body) do
    assert {200, %{"plan" => id} = plan} = plan(ctx, body)
    assert {:ok, entries} = confirm(ctx, id)
    {plan, entries}
  end

  defp show(ctx) do
    run(ctx, fn ->
      {:ok, entries} = Macus.Incus.Images.show(ctx.state)
      entries
    end)
  end

  # Without a wait, because the test runs each process itself.
  defp remove(ctx, name, wait_ms \\ 0) do
    opts = [wait_ms: wait_ms]
    {:ok, removed} = run(ctx, fn -> Macus.Incus.Images.remove(ctx.state, ctx.uid, name, opts) end)
    removed
  end

  # exOS uses a baseline with every version that counts in the store, or with `letters`.
  # Comes back when the process has compared.
  defp listed!(ctx, letters \\ nil) do
    prints =
      if letters, do: Enum.map(letters, &print/1), else: run(ctx, &Store.ExOSBaselines.images/0)

    Macus.Incus.Images.listed(ctx.state, prints)
    wait(ctx)
  end

  defp wait(ctx) do
    [{pid, _}] = Registry.lookup(Store.registry(), key(ctx))
    :sys.get_state(pid)
    :ok
  end

  defp key(ctx), do: {Macus.Incus.Images, Configuration.gateway_dir(ctx.state)}

  defp images(ctx, project),
    do: ctx.incus |> ProjectIncus.projects() |> get_in([project, "images"]) |> Map.keys()

  defp letters(ctx, project),
    do: ctx |> images(project) |> Enum.map(&String.first/1) |> Enum.sort()

  defp aliases(ctx, project) do
    aliases = get_in(ProjectIncus.projects(ctx.incus), [project, "aliases"])
    Map.new(aliases, fn {name, entry} -> {name, String.first(entry["target"])} end)
  end

  defp versions(ctx) do
    run(ctx, fn ->
      Repo.all(
        from v in ImageVersion,
          order_by: v.id,
          select: {v.fingerprint, v.current_state, v.copied}
      )
    end)
    |> Enum.map(fn {print, state, copied} -> {String.first(print), state, copied} end)
  end

  defp writes(ctx) do
    for {method, path, project, _body} <- ProjectIncus.writes(ctx.incus),
        do: {method, String.replace_prefix(path, "/1.0/", ""), project}
  end

  # Nothing that an agent could use, nor a trace of the command.
  defp nothing!(ctx, before) do
    assert ProjectIncus.projects(ctx.incus) == before
    assert run(ctx, &Images.current/0) == []
    assert run(ctx, &Store.ExOSBaselines.images/0) == []
  end

  describe "the owner is told before anything changes" do
    test "which version it is and how large", ctx do
      assert {200, plan} = plan(ctx, %{"add" => "debian/13"})
      assert is_binary(plan["plan"])

      assert plan["images"] == [
               %{
                 "name" => "debian/13",
                 "fingerprint" => print("a"),
                 "released_at" => "2026-12-29T05:24:00.000000Z",
                 "size" => 100_001_000,
                 "replaces" => nil
               }
             ]

      assert plan["agents"] == []
      assert writes(ctx) == []
      assert versions(ctx) == []
      assert ProjectIncus.asked(ctx.incus) == []
    end

    test "and nothing happens without the confirmation", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})

      for body <- [%{"plan" => id}, %{"plan" => id, "confirm" => "yes"}, %{"confirm" => true}] do
        assert {400, %{"error" => %{"message" => message}}} = control(ctx, :post, "", body)
        assert message == "The images were not confirmed. Nothing was changed"
      end

      assert confirm(ctx, "another") == {:error, :plan_gone}
      assert writes(ctx) == []
    end

    test "and a plan does not wait for ever", ctx do
      images!(ctx, nil, plan_ms: 0)
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      assert confirm(ctx, id) == {:error, :plan_gone}
      assert writes(ctx) == []
    end

    test "and a plan works once, and not after a new start", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      assert {:ok, _} = confirm(ctx, id)
      assert confirm(ctx, id) == {:error, :plan_gone}
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "alpine/3.23"})
      images!(ctx)
      assert confirm(ctx, id) == {:error, :plan_gone}
    end

    test "what is wrong with the name", ctx do
      publish!(ctx, %{"windows/11" => %{@first => ImageServer.machine()}})

      for {name, status, text} <- [
            {"windows/11", 409, "not as a container for ARM64"},
            {"debian/99", 404, "#{@host} has no image debian/99"},
            {"../debian", 400, "An image is named as on #{@host}"},
            {"", 400, "An image is named"},
            {nil, 400, "An image is named"},
            {String.duplicate("a", 65), 400, "An image is named"}
          ] do
        assert {^status, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => name})
        assert message =~ text
        assert message =~ "Nothing was changed"
      end

      assert {404, _} = plan(ctx, %{"update" => "debian/13"})
      assert {409, _} = plan(ctx, %{"update" => nil})
      assert writes(ctx) == []
    end

    test "that the image server has no answer", ctx do
      for {answer, text} <- [
            {%{status: 302, body: %{}, headers: %{"Location" => "https://localhost/"}},
             "another address"},
            {%{status: 500, body: %{}}, "no list of images"},
            {%{raw: ""}, "does not answer"}
          ] do
        ImageServer.answer!(ctx.server, "/streams/v1/images.json", answer)
        assert {503, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
        assert message =~ text
      end

      assert writes(ctx) == []
    end
  end

  describe "adding an image" do
    test "gets the exact version into each project, and the file once", ctx do
      {_plan, [entry]} = do!(ctx, %{"add" => "debian/13"})

      for project <- ~w(default agents builds tools), do: assert(letters(ctx, project) == ["a"])
      assert ProjectIncus.downloads(ctx.incus) == [print("a")]
      # Only `default` asked the server.
      assert ProjectIncus.asked(ctx.incus) == [{"default", print("a")}]

      for {"POST", "/1.0/images", _project, body} <- ProjectIncus.writes(ctx.incus) do
        assert %{"auto_update" => false, "public" => false} = body
        assert body["source"]["fingerprint"] == print("a")
      end

      assert versions(ctx) == [{"a", "current", true}]
      # exOS does not have it, so neither do agents.
      assert %{name: "debian/13", waiting: :baseline} = entry
      for project <- ~w(default agents builds tools), do: assert(aliases(ctx, project) == %{})
    end

    test "gives it its name once exOS uses the baseline with it", ctx do
      do!(ctx, %{"add" => "debian/13"})
      listed!(ctx, [])
      assert aliases(ctx, "agents") == %{}
      assert [%{waiting: :baseline}] = show(ctx)
      listed!(ctx)

      for project <- ~w(agents builds tools),
          do: assert(aliases(ctx, project) == %{"debian/13" => "a"})

      assert aliases(ctx, "default") == %{}
      assert [%{waiting: nil, projects: []}] = show(ctx)
      # A second look changes nothing and does not even ask.
      count = length(ProjectIncus.log(ctx.incus))
      listed!(ctx)
      assert length(ProjectIncus.log(ctx.incus)) == count
    end

    test "works without any project, which gets it later without the server", ctx do
      projects!(ctx, [])
      publish!(ctx, %{"debian/13" => %{@first => "a"}})
      do!(ctx, %{"add" => "debian/13"})
      listed!(ctx)
      assert letters(ctx, "default") == ["a"]
      asked = {ImageServer.asked(ctx.server), ProjectIncus.asked(ctx.incus)}

      # The way of add-agent-repo-projects.
      address = %Source{kind: :repository, address: "example.com/fixture/macus"}

      id =
        run(ctx, fn ->
          {:ok, _, _} = Agents.add(ctx.uid, "claude", false, [])
          {:ok, project} = Projects.open(ctx.uid, address, "macus", "agent:claude")
          assert Macus.Incus.Project.make(ctx.client, project.id) == :ok
          {:ok, _} = StoreFixtures.opened(project.id)
          project.id
        end)

      assert letters(ctx, "macus") == ["a"]
      assert aliases(ctx, "macus") == %{"debian/13" => "a"}

      # One that the owner names has nothing yet. In the other one it is as if the image
      # had come after Macus looked which ones to put there.
      run(ctx, fn -> {:ok, _} = Projects.set(ctx.uid, ["mine"]) end)
      ProjectIncus.put!(ctx.incus, ["mine"], ProjectIncus.project())
      ProjectIncus.put!(ctx.incus, ["macus", "images"], %{})
      ProjectIncus.put!(ctx.incus, ["macus", "aliases"], %{})
      assert [%{waiting: :projects, projects: ["macus", "mine"]}] = show(ctx)
      listed!(ctx)
      assert aliases(ctx, "macus") == %{"debian/13" => "a"}

      assert get_in(ProjectIncus.projects(ctx.incus), ["macus", "images", print("a")])[
               "properties"
             ][@mark] == Integer.to_string(id)

      assert {ImageServer.asked(ctx.server), ProjectIncus.asked(ctx.incus)} == asked
    end

    test "changes nothing if the second of two projects fails", ctx do
      projects!(ctx, ~w(agents builds))
      publish!(ctx, %{"debian/13" => %{@first => "a"}})
      before = ProjectIncus.projects(ctx.incus)
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      # Three projects with two looks, then four requests for each image.
      ProjectIncus.stop_at!(ctx.incus, 6 + 8 + 2, :refused)
      assert confirm(ctx, id) == {:error, {:not_copied, "debian/13", "builds", :not_done}}
      nothing!(ctx, before)
      assert versions(ctx) == [{"a", "failed", false}]
      # No image is left without a version, and it can be added again.
      assert run(ctx, &Images.gone/0) == %{names: ["debian/13"], fingerprints: [print("a")]}
      do!(ctx, %{"add" => "debian/13"})
      assert letters(ctx, "builds") == ["a"]
    end

    test "says so if the version is gone from the server by then", ctx do
      before = ProjectIncus.projects(ctx.incus)
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      ProjectIncus.offer!(ctx.incus, [print("c")])

      assert {503, %{"error" => %{"message" => message}}} =
               control(ctx, :post, "", %{"plan" => id, "confirm" => true})

      assert message =~ "Incus did not get debian/13 for the project default"
      assert message =~ "may not have this version any more"
      nothing!(ctx, before)
    end

    test "never uses an alias of the owner, in any of the projects", ctx do
      own = %{"target" => print("e"), "description" => "mine"}
      ProjectIncus.put!(ctx.incus, ["tools", "images", print("e")], ProjectIncus.image())
      ProjectIncus.put!(ctx.incus, ["tools", "aliases", "debian/13"], own)
      before = ProjectIncus.projects(ctx.incus)
      assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
      assert message =~ "The project tools has an alias debian/13 that Macus did not make"
      nothing!(ctx, before)

      # Or if it comes only after the question.
      ProjectIncus.drop!(ctx.incus, ["tools", "aliases", "debian/13"])
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      ProjectIncus.put!(ctx.incus, ["tools", "aliases", "debian/13"], own)
      assert confirm(ctx, id) == {:error, {:alias_taken, "tools", "debian/13"}}
      nothing!(ctx, before)
      assert writes(ctx) == []

      # Or after the copies. Then it stays, and the owner sees what is missing.
      ProjectIncus.drop!(ctx.incus, ["tools", "aliases", "debian/13"])
      do!(ctx, %{"add" => "debian/13"})
      ProjectIncus.put!(ctx.incus, ["tools", "aliases", "debian/13"], own)
      listed!(ctx)
      assert aliases(ctx, "tools") == %{"debian/13" => "e"}
      assert aliases(ctx, "agents") == %{"debian/13" => "a"}
      assert [%{waiting: :projects, projects: ["tools"]}] = show(ctx)
    end

    test "stops at a project in which Incus refuses each create", ctx do
      config = &%{"restricted" => &1, "restricted.images.servers" => &2}

      for restricted <- ["true", "1"], servers <- ["example.com", @host, " "] do
        ProjectIncus.put!(ctx.incus, ["builds", "config"], config.(restricted, servers))
        assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
        assert message =~ "Agents cannot create containers in the project builds"
        assert message =~ "incus project unset macus:builds restricted.images.servers"
        refute message =~ "Add that server"
      end

      assert writes(ctx) == []

      # Without the restriction the setting means nothing.
      ProjectIncus.put!(ctx.incus, ["builds", "config"], config.("false", "example.com"))
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})

      # Or if it comes only after the question.
      ProjectIncus.put!(ctx.incus, ["builds", "config"], config.("true", @host))
      assert confirm(ctx, id) == {:error, {:incus, {"builds", :creates_refused}}}
      assert writes(ctx) == []
      assert versions(ctx) == []
      ProjectIncus.put!(ctx.incus, ["builds", "config"], config.("true", ""))
      do!(ctx, %{"add" => "debian/13"})
      assert ProjectIncus.asked(ctx.incus) == [{"default", print("a")}]
    end

    test "needs the image server only where Macus keeps the images", ctx do
      config = &%{"restricted" => "true", "restricted.images.servers" => &1}
      ProjectIncus.put!(ctx.incus, ["default", "config"], config.("example.com, other.example"))
      assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
      assert message =~ "The project default does not allow images from #{@host}"
      assert message =~ "restricted.images.servers"
      assert writes(ctx) == []

      ProjectIncus.put!(ctx.incus, ["default", "config"], config.("example.com, #{@host}"))
      do!(ctx, %{"add" => "debian/13"})
      assert letters(ctx, "builds") == ["a"]
      assert ProjectIncus.asked(ctx.incus) == [{"default", print("a")}]
    end

    test "counts `default` as a project of agents if the owner named it", ctx do
      run(ctx, fn -> {:ok, _} = Projects.set(ctx.uid, ["default"]) end)
      config = %{"restricted" => "true", "restricted.images.servers" => @host}
      ProjectIncus.put!(ctx.incus, ["default", "config"], config)
      assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
      assert message =~ "Agents cannot create containers in the project default"
    end

    test "says which project or what of Incus is missing", ctx do
      ProjectIncus.drop!(ctx.incus, ["builds"])
      assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
      assert message =~ "Incus has no project builds"
      images!(ctx, :none)
      assert {503, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "debian/13"})
      assert message =~ "Incus does not answer"
    end

    test "allows at most 16 names", ctx do
      names = for n <- 1..17, do: "fixture/#{n}"
      letters = for n <- 1..17, do: String.at("123456789abcdefgh", n - 1)
      # A fingerprint has only these letters, so two names can mean the same image.
      letters = Enum.map(letters, &if(&1 in ["g", "h"], do: "f", else: &1))
      publish!(ctx, Map.new(Enum.zip(names, letters), fn {n, l} -> {n, %{@first => l}} end))

      for name <- Enum.take(names, 16), do: do!(ctx, %{"add" => name})
      assert {409, %{"error" => %{"message" => message}}} = plan(ctx, %{"add" => "fixture/17"})
      assert message =~ "At most 16 images"
      assert length(show(ctx)) == 16
    end

    test "a stop in between leaves nothing that counts, and nothing goes on by itself", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      # While `builds` gets it.
      ProjectIncus.stop_at!(ctx.incus, 8 + 8 + 2, :after)
      test = self()

      {pid, ref} =
        spawn_monitor(fn -> send(test, {:answer, confirm(ctx, id)}) end)

      assert_receive :stopped
      :ok = stop_supervised(Macus.Incus.Images)
      assert_receive {:answer, {:error, :images_unknown}}
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      assert versions(ctx) == [{"a", "copying", false}]

      asked = {ImageServer.asked(ctx.server), ProjectIncus.asked(ctx.incus)}
      images!(ctx)
      assert versions(ctx) == [{"a", "failed", false}]
      assert show(ctx) == []
      listed!(ctx)
      for project <- ~w(default agents builds tools), do: assert(letters(ctx, project) == [])
      assert {ImageServer.asked(ctx.server), ProjectIncus.asked(ctx.incus)} == asked
    end

    test "a lost answer of Incus is not repeated", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "debian/13"})
      ProjectIncus.stop_at!(ctx.incus, 8 + 2, :lost)
      assert {:ok, [_]} = confirm(ctx, id)
      assert Enum.count(writes(ctx), &(&1 == {"POST", "images", "default"})) == 1
    end
  end

  describe "an update" do
    setup ctx do
      do!(ctx, %{"add" => "debian/13"})
      do!(ctx, %{"add" => "alpine/3.23"})
      listed!(ctx)
      :ok
    end

    test "has nothing to do without a newer version", ctx do
      assert {200, %{"plan" => nil, "images" => [], "gone" => []}} = plan(ctx, %{"update" => nil})
      assert {200, %{"plan" => nil}} = plan(ctx, %{"add" => "debian/13"})
      # An older one on the server is none.
      publish!(ctx, %{
        "debian/13" => %{"20261201_05:24" => "c"},
        "alpine/3.23" => %{@first => "b"}
      })

      assert {200, %{"plan" => nil}} = plan(ctx, %{"update" => nil})
    end

    test "takes all new versions with one command, and the name moves last", ctx do
      publish!(ctx, %{
        "debian/13" => %{@first => "a", @second => "c"},
        "alpine/3.23" => %{@second => "d"}
      })

      {plan, _} = do!(ctx, %{"update" => nil})
      assert Enum.map(plan["images"], & &1["name"]) == ["alpine/3.23", "debian/13"]
      assert hd(plan["images"])["replaces"] == "2026-12-29T05:24:00.000000Z"
      assert letters(ctx, "tools") == ~w(a b c d)
      # The old ones still work.
      assert aliases(ctx, "tools") == %{"alpine/3.23" => "b", "debian/13" => "a"}
      listed!(ctx, ~w(a b))
      assert aliases(ctx, "tools") == %{"alpine/3.23" => "b", "debian/13" => "a"}
      assert run(ctx, &Store.ExOSBaselines.images/0) |> Enum.map(&String.first/1) == ~w(c d b a)
      listed!(ctx)
      assert aliases(ctx, "tools") == %{"alpine/3.23" => "d", "debian/13" => "c"}
      # The one before stays on the list, so nothing is deleted.
      assert letters(ctx, "tools") == ~w(a b c d)
    end

    test "of one name leaves the others", ctx do
      publish!(ctx, %{"debian/13" => %{@second => "c"}, "alpine/3.23" => %{@second => "d"}})
      {plan, _} = do!(ctx, %{"update" => "alpine/3.23"})
      assert [%{"name" => "alpine/3.23"}] = plan["images"]

      assert ["a", "d"] =
               run(ctx, &Images.current/0)
               |> Enum.map(&String.first(&1.fingerprint))
               |> Enum.sort()
    end

    test "goes on for the others if the server has one image no more", ctx do
      publish!(ctx, %{"alpine/3.23" => %{@second => "d"}})
      {plan, _} = do!(ctx, %{"update" => nil})
      assert plan["gone"] == ["debian/13"]
      assert [%{"name" => "alpine/3.23"}] = plan["images"]
      assert {404, _} = plan(ctx, %{"update" => "debian/13"})
      assert {200, %{"images" => images}} = control(ctx, :get, "")

      assert Enum.map(images, &{&1["name"], &1["newer"]["state"]}) == [
               {"alpine/3.23", "none"},
               {"debian/13", "gone"}
             ]
    end

    test "changes nothing at all if one of two images fails", ctx do
      publish!(ctx, %{"debian/13" => %{@second => "c"}, "alpine/3.23" => %{@second => "d"}})
      {200, %{"plan" => id}} = plan(ctx, %{"update" => nil})
      ProjectIncus.offer!(ctx.incus, [print("d")])
      before = {ProjectIncus.projects(ctx.incus), run(ctx, &Images.current/0)}
      assert confirm(ctx, id) == {:error, {:not_copied, "debian/13", "default", :not_done}}
      assert {ProjectIncus.projects(ctx.incus), run(ctx, &Images.current/0)} == before
    end

    test "is refused if the images changed after the question", ctx do
      publish!(ctx, %{"debian/13" => %{@second => "c"}, "alpine/3.23" => %{@second => "d"}})
      {200, %{"plan" => id}} = plan(ctx, %{"update" => nil})

      assert {200, %{"removed" => "debian/13"}} =
               control(ctx, :post, "/remove", %{"name" => "debian/13"})

      assert confirm(ctx, id) == {:error, :images_changed}
      assert letters(ctx, "agents") == ~w(a b)
    end

    test "gives up if the owner removes the image during the copies", ctx do
      publish!(ctx, %{"debian/13" => %{@second => "c"}, "alpine/3.23" => %{@first => "b"}})
      {200, %{"plan" => id}} = plan(ctx, %{"update" => nil})

      ProjectIncus.meanwhile!(ctx.incus, 8 + 2, fn ->
        {200, _} = control(ctx, :post, "/remove", %{"name" => "debian/13"})
      end)

      assert confirm(ctx, id) == {:error, :images_changed}
      assert Enum.map(run(ctx, &Images.current/0), & &1.name) == ["alpine/3.23"]
      for project <- ~w(default agents builds tools), do: assert("c" not in letters(ctx, project))
    end
  end

  describe "what nobody needs any more" do
    test "is deleted only if Macus copied it, and only after no list names it", ctx do
      # The owner had this one in two projects, in one of them with another alias.
      ProjectIncus.put!(ctx.incus, ["default", "images", print("a")], ProjectIncus.image())
      ProjectIncus.put!(ctx.incus, ["agents", "images", print("a")], ProjectIncus.image())
      do!(ctx, %{"add" => "debian/13"})
      do!(ctx, %{"add" => "alpine/3.23"})
      assert versions(ctx) == [{"a", "current", false}, {"b", "current", true}]
      listed!(ctx)
      own = %{"target" => print("b"), "description" => "mine"}
      ProjectIncus.put!(ctx.incus, ["tools", "aliases", "mine"], own)

      for name <- ["debian/13", "alpine/3.23"],
          do: assert({200, _} = control(ctx, :post, "/remove", %{"name" => name}))

      assert show(ctx) == []
      listed!(ctx)
      # The names go at once. exOS can still have the versions.
      assert aliases(ctx, "agents") == %{}
      assert aliases(ctx, "tools") == %{"mine" => "b"}
      for project <- ~w(default agents builds tools), do: assert(letters(ctx, project) == ~w(a b))

      # What the baseline does as soon as exOS does not need them.
      run(ctx, fn ->
        vm = %{cpus: 4, memory_bytes: 4_294_967_296, disk_bytes: 34_359_738_368}
        host = %{host: "vz", target: "local", gateway: "macus"}
        found = %{sha256: nil, report: nil}
        {:ok, {:send, _}} = Store.ExOSBaselines.reconcile(host, vm, found)
        assert Store.ExOSBaselines.images() == []
      end)

      listed!(ctx)
      assert letters(ctx, "default") == ["a"]
      assert letters(ctx, "agents") == ["a"]
      assert letters(ctx, "builds") == []
      # Deleting it would delete the alias of the owner too.
      assert letters(ctx, "tools") == ["b"]
      assert aliases(ctx, "tools") == %{"mine" => "b"}
    end

    test "gets no name any more, also if it is removed during the look", ctx do
      do!(ctx, %{"add" => "debian/13"})

      # Two requests for `default`, and then the first one for a project.
      ProjectIncus.meanwhile!(ctx.incus, 3, fn ->
        {200, _} = control(ctx, :post, "/remove", %{"name" => "debian/13"})
      end)

      listed!(ctx)
      for project <- ~w(agents builds tools), do: assert(aliases(ctx, project) == %{})
      refute Enum.any?(writes(ctx), fn {_method, path, _} -> path =~ "aliases" end)
    end

    test "is not touched in a project that is closed", ctx do
      do!(ctx, %{"add" => "debian/13"})
      listed!(ctx)
      run(ctx, fn -> {:ok, _} = Projects.set(ctx.uid, ["agents"]) end)
      publish!(ctx, %{"debian/13" => %{@second => "c"}})
      before = ProjectIncus.projects(ctx.incus)["tools"]
      do!(ctx, %{"update" => nil})
      listed!(ctx)
      assert ProjectIncus.projects(ctx.incus)["tools"] == before
      assert aliases(ctx, "agents") == %{"debian/13" => "c"}
    end
  end

  test "nothing connects to the image server but these commands", ctx do
    asked = fn ->
      {length(ImageServer.asked(ctx.server)), length(ProjectIncus.asked(ctx.incus))}
    end

    # No image, so there is nothing to compare.
    assert {200, %{"images" => []}} = control(ctx, :get, "")
    assert {404, _} = plan(ctx, %{"update" => "debian/13"})
    listed!(ctx)
    images!(ctx)
    assert asked.() == {0, 0}
    do!(ctx, %{"add" => "debian/13"})
    assert asked.() == {2, 1}
    publish!(ctx, %{"debian/13" => %{@second => "c"}})
    for _ <- 1..2, do: listed!(ctx)
    images!(ctx)
    listed!(ctx)
    run(ctx, fn -> {:ok, _} = Projects.set(ctx.uid, ["agents"]) end)
    listed!(ctx)
    assert asked.() == {2, 1}
    # The list only reads.
    assert {200, %{"images" => [image], "image_server_problem" => nil}} = control(ctx, :get, "")

    assert image["newer"] == %{
             "state" => "available",
             "fingerprint" => print("c"),
             "released_at" => "2027-01-01T05:24:00.000000Z"
           }

    assert image["fingerprint"] == print("a")
    assert asked.() == {4, 1}
    assert {200, _} = control(ctx, :post, "/remove", %{"name" => "debian/13"})
    listed!(ctx)
    assert asked.() == {4, 1}
  end

  test "without any document of exOS it is not known that a removed image is gone", ctx do
    do!(ctx, %{"add" => "debian/13"})
    run(ctx, fn -> {:ok, _} = WorkloadRoutes.change(ctx.uid, "exos") end)
    assert run(ctx, &Store.OwnerGrants.active/0) == nil
    assert %{confirmed: false} = remove(ctx, "debian/13")
    assert run(ctx, &Images.leaving/0) == ["debian/13"]
  end

  test "it is recorded once that exOS has a version in its baseline", ctx do
    do!(ctx, %{"add" => "debian/13"})
    assert run(ctx, &Images.allowed/0) == []
    listed!(ctx, [])
    assert run(ctx, &Images.allowed/0) == []
    for _ <- 1..3, do: listed!(ctx)
    assert run(ctx, &Images.allowed/0) == [{"debian/13", print("a")}]

    # Another image makes Macus look at all of them again.
    publish!(ctx, %{"alpine/3.23" => %{@first => "b"}})
    do!(ctx, %{"add" => "alpine/3.23"})
    listed!(ctx)
    assert [{"alpine/3.23", _}, {"debian/13", _}] = run(ctx, &Images.allowed/0)

    events = Event.of(ImageVersion)
    names = run(ctx, fn -> events |> Repo.all() |> Enum.map(& &1.name) end)
    assert Enum.count(names, &(&1 == "list")) == 2
  end

  test "the list is there when the image server takes longer than a connection may wait", ctx do
    do!(ctx, %{"add" => "debian/13"})
    {:ok, silent} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
    {:ok, port} = :inet.port(silent)
    opts = [address: "127.0.0.1", port: port, timeout_ms: 1_500]
    images!(%{ctx | server: %{ctx.server | opts: opts}})

    [spec] = Macus.Control.child_specs(ctx.store)
    start_supervised!(spec)
    listener = {Macus.Control, Configuration.gateway_dir(ctx.state)}
    options = :ranch.get_protocol_options(listener)
    # The catalog has as long as the connection, so there is no time left for the answer.
    assert options.idle_timeout <= Images.Catalog.longest()
    :ok = :ranch.set_protocol_options(listener, %{options | idle_timeout: 300})

    path = Macus.Control.path(ctx.state)
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    request = "GET /control/agent-images HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
    :ok = :gen_tcp.send(socket, request)
    assert "HTTP/1.1 200 " <> _ = answer = read(socket, "")
    [_head, body] = String.split(answer, "\r\n\r\n", parts: 2)
    assert %{"images" => [%{"name" => "debian/13"}]} = body = Jason.decode!(body)
    assert body["image_server_problem"] =~ @host
  end

  defp read(socket, read) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read(socket, read <> data)
      {:error, :closed} -> read
    end
  end

  test "the list is there without the image server and without Incus", ctx do
    do!(ctx, %{"add" => "debian/13"})
    ImageServer.answer!(ctx.server, "/streams/v1/index.json", %{raw: ""})
    assert {200, %{"images" => [image]} = body} = control(ctx, :get, "")
    assert image["newer"] == %{"state" => "unknown"}
    assert image["waiting_for"] == "baseline"
    assert body["image_server_problem"] =~ "#{@host} does not answer"
    images!(ctx, :none)
    listed!(ctx)
    assert [%{waiting: :projects, projects: lacking}] = show(ctx)
    assert lacking == ~w(agents builds default tools)
    :ok = stop_supervised(Macus.Incus.Images)
    assert {503, _} = control(ctx, :get, "")
    assert {503, %{"error" => %{"message" => text}}} = plan(ctx, %{"add" => "debian/13"})
    assert text =~ "still starting"
  end

  describe "with agents on exOS" do
    setup ctx do
      {:ok, key} = Key.create(ctx.state, ctx.uid)
      run(ctx, fn -> ExOSIdentity.adopt_host!("vz") end)
      names = [gateway: "macus", audience: "vz", target: "local", domain: "macus.internal"]
      {:ok, exos} = Client.new(ctx.state, ctx.uid, [key: key] ++ names)

      seed = %{
        "version" => 1,
        "host_id" => "vz",
        "domain" => "macus.internal",
        "targets" => ["vz", "local"],
        "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(key)]}]
      }

      policy = start_supervised!({ExOSPolicy, []})
      path = Configuration.exos_socket(ctx.state)
      start_supervised!({ExOSRouter, path: path, seed: seed, handler: ExOSPolicy.handler(policy)})
      vm = BaselineAppliance.start!(ctx.state)
      BaselineAppliance.run!(vm, "vz")
      {:ok, runtime} = Macus.Runtime.Client.new(ctx.state, ctx.uid)
      ctx = Map.merge(ctx, %{exos: exos, policy: policy, vm: vm, runtime: runtime})

      do!(ctx, %{"add" => "debian/13"})
      for _ <- 1..2, do: baseline!(ctx)

      # One may ask for changes, and one only looks.
      with_grants(ctx, fn ->
        for name <- ~w(claude codex), do: connect!(ctx, name, name == "claude")
        for name <- ~w(claude codex), do: StoreFixtures.access!(ctx.state, ctx.uid, name)
        run(ctx, fn -> {:ok, 1} = WorkloadRoutes.change(ctx.uid, "exos") end)
        connect!(ctx, "claude", true)
      end)

      for _ <- 1..3, do: both!(ctx)
      assert granted(ctx) == ["a"]
      ctx
    end

    def exos(client), do: {:ok, client}

    defp with_grants(ctx, fun) do
      client = {__MODULE__, :exos, [ctx.exos]}
      opts = [state: ctx.state, uid: ctx.uid, client: client, interval_ms: 3_600_000]
      {OwnerGrantsDelivery, opts} |> start_supervised!() |> :sys.get_state()
      result = fun.()
      :ok = stop_supervised(OwnerGrantsDelivery)
      result
    end

    defp connect!(ctx, name, changes) do
      run(ctx, fn ->
        {:ok, _, client} = OwnerGrantsDelivery.add(ctx.state, ctx.uid, name, changes, [])
        {:ok, _, _} = Agents.complete(ctx.uid, name, client.bearer_token.token_id)
      end)
    end

    # One look of Macus at the appliance, and one of exOS at its file.
    defp baseline!(ctx) do
      outcome = BaselineDelivery.bring_in_line(ctx.state, ctx.runtime)
      wait(ctx)
      BaselineAppliance.look(ctx.vm)

      with %{"document" => %{"state" => "active"}} <- BaselineAppliance.get(ctx.vm, :report) do
        file = BaselineAppliance.get(ctx.vm, :file)
        ExOSPolicy.set(ctx.policy, baseline: Jason.decode!(file))
      end

      outcome
    end

    defp grants!(ctx), do: with_grants(ctx, fn -> :ok end)

    defp both!(ctx) do
      baseline!(ctx)
      grants!(ctx)
    end

    defp entry(ctx) do
      Enum.find(
        ExOSPolicy.document(ctx.policy)["grants"],
        &String.starts_with?(&1["id"], "macus:changes:claude:")
      )
    end

    defp granted(ctx),
      do: entry(ctx)["images"] |> Enum.map(&String.first/1) |> Enum.sort()

    defp tokens(ctx) do
      run(ctx, fn ->
        Repo.all(from t in Macus.Store.BearerToken, select: {t.token_id, t.current_state})
      end)
    end

    defp agreement(ctx) do
      run(ctx, fn ->
        Repo.one!(from g in Grant, where: g.access == "changes" and g.current_state == "active")
      end)
    end

    test "a new image follows all steps in their order, for the agent that may create", ctx do
      tokens = tokens(ctx)
      {plan, [entry]} = do!(ctx, %{"add" => "alpine/3.23"})
      # The one that only looks is not named, and gets nothing.
      assert plan["agents"] == ["claude"]
      assert entry.waiting == :baseline
      assert agreement(ctx).images == ["alpine/3.23", "debian/13"]
      assert granted(ctx) == ["a"]
      assert aliases(ctx, "agents") == %{"debian/13" => "a"}

      grants!(ctx)
      assert granted(ctx) == ["a"]
      assert baseline!(ctx) == :delivered
      assert aliases(ctx, "agents") == %{"debian/13" => "a"}
      assert baseline!(ctx) == :active
      # exOS allows it now, so the name is there. The agreement comes next.
      assert aliases(ctx, "agents") == %{"alpine/3.23" => "b", "debian/13" => "a"}
      assert granted(ctx) == ["a"]
      assert [%{name: "alpine/3.23", waiting: :grants}, %{waiting: nil}] = show(ctx)
      grants!(ctx)
      assert granted(ctx) == ["a", "b"]
      assert [%{waiting: nil, agents: ["claude"]}, %{waiting: nil}] = show(ctx)
      assert ExOSPolicy.allowed(ctx.policy, "agent:codex") |> Enum.all?(&(elem(&1, 0) != @create))
      assert ExOSPolicy.beyond(ctx.policy) == []
      # Nobody has to connect again.
      assert tokens(ctx) == tokens
    end

    test "a new version replaces the oldest one only after exOS confirmed it", ctx do
      for {letter, serial} <- [{"c", @second}, {"d", "20270102_05:24"}] do
        publish!(ctx, %{"debian/13" => %{serial => letter}})
        do!(ctx, %{"update" => nil})
        # A create by the name works at any time.
        for _ <- 1..4 do
          both!(ctx)
          assert aliases(ctx, "agents")["debian/13"] in granted(ctx)
        end
      end

      assert aliases(ctx, "agents") == %{"debian/13" => "d"}
      assert granted(ctx) == ["c", "d"]

      assert versions(ctx) == [
               {"a", "dropped", true},
               {"c", "previous", true},
               {"d", "current", true}
             ]

      for project <- ~w(default agents builds tools), do: assert(letters(ctx, project) == ~w(c d))
      assert [%{waiting: nil}] = show(ctx)
    end

    test "a removed image leaves the agreement at once, and the baseline last", ctx do
      do!(ctx, %{"add" => "alpine/3.23"})
      for _ <- 1..3, do: both!(ctx)
      # Nobody asks exOS, so Macus does not say that it is done.
      assert remove(ctx, "debian/13") == %{name: "debian/13", confirmed: false, same: []}
      assert {200, %{"removing" => ["debian/13"]} = list} = control(ctx, :get, "")
      assert [%{"name" => "alpine/3.23"}] = list["images"]
      assert agreement(ctx).images == ["alpine/3.23"]
      grants!(ctx)
      assert granted(ctx) == ["b"]
      assert {200, %{"removing" => []}} = control(ctx, :get, "")
      assert letters(ctx, "agents") == ["a", "b"]
      for _ <- 1..4, do: both!(ctx)
      assert letters(ctx, "agents") == ["b"]
      assert aliases(ctx, "agents") == %{"alpine/3.23" => "b"}
    end

    test "the owner is told that exOS confirmed it, or that it did not", ctx do
      do!(ctx, %{"add" => "alpine/3.23"})
      for _ <- 1..3, do: both!(ctx)

      # This process looks only once an hour, so it was woken.
      with_grants(ctx, fn ->
        assert {200, answer} = control(ctx, :post, "/remove", %{"name" => "debian/13"})

        assert answer == %{
                 "removed" => "debian/13",
                 "route" => "exos",
                 "confirmed_by_exos" => true,
                 "same_version" => []
               }

        assert granted(ctx) == ["b"]

        # exOS can have taken the document, and nobody knows.
        ExOSPolicy.set(ctx.policy, put: :held)
        assert %{confirmed: false} = remove(ctx, "alpine/3.23", 300)
        assert "alpine/3.23" in run(ctx, &Images.leaving/0)
      end)

      ExOSPolicy.set(ctx.policy, put: :answered)
      for _ <- 1..3, do: grants!(ctx)
      assert run(ctx, &Images.leaving/0) == []
    end

    test "an image in a document without an answer is not called gone", ctx do
      do!(ctx, %{"add" => "alpine/3.23"})
      for _ <- 1..2, do: baseline!(ctx)
      ExOSPolicy.set(ctx.policy, put: :held)
      grants!(ctx)
      # The one before it, which exOS still seems to have, does not name it.
      refute is_map_key(run(ctx, &Store.OwnerGrants.active/0).names["images"], print("b"))
      assert %{confirmed: false} = remove(ctx, "alpine/3.23")
      assert "alpine/3.23" in run(ctx, &Images.leaving/0)
    end

    test "a removed image that another name has too is not waited for", ctx do
      publish!(ctx, %{"debian/13" => %{@second => "c"}, "debian/trixie" => %{@second => "c"}})
      do!(ctx, %{"update" => nil})
      do!(ctx, %{"add" => "debian/trixie"})
      for _ <- 1..3, do: both!(ctx)
      assert granted(ctx) == ["a", "c"]

      # The version before is only of the removed one, so exOS has to lose that one.
      assert remove(ctx, "debian/13") ==
               %{name: "debian/13", confirmed: false, same: ["debian/trixie"]}

      for _ <- 1..3, do: both!(ctx)
      assert granted(ctx) == ["c"]
      assert run(ctx, &Images.leaving/0) == []
      assert aliases(ctx, "agents") == %{"debian/trixie" => "c"}

      # The other way round nothing of it has to leave.
      do!(ctx, %{"add" => "debian/13"})
      for _ <- 1..3, do: both!(ctx)

      assert remove(ctx, "debian/trixie") ==
               %{name: "debian/trixie", confirmed: true, same: ["debian/13"]}

      assert granted(ctx) == ["c"]
      assert %{confirmed: false, same: []} = remove(ctx, "debian/13")
    end

    test "exOS is asked at once for the baseline and the grants without a removed image", ctx do
      # In place of the two processes, which look every 30 seconds.
      key = {Macus.ExOS.SeedDelivery, Configuration.gateway_dir(ctx.state)}
      grants = {OwnerGrantsDelivery, Configuration.gateway_dir(ctx.state)}
      for key <- [key, grants], do: {:ok, _} = Registry.register(Store.registry(), key, nil)
      task = Task.async(fn -> remove(ctx, "debian/13", 10_000) end)
      assert_receive {:"$gen_cast", :check}

      # The first look at exOS brings nothing, and the next one does. The command sees that.
      assert_receive {:"$gen_call", from, :check}
      Registry.unregister(Store.registry(), grants)
      GenServer.reply(from, :ok)
      grants!(ctx)
      assert %{confirmed: true} = Task.await(task, 20_000)
    end

    test "an image that is allowed again is not shown as removed", ctx do
      assert %{confirmed: false} = remove(ctx, "debian/13")
      publish!(ctx, %{"debian/13" => %{@second => "c"}})
      do!(ctx, %{"add" => "debian/13"})
      assert granted(ctx) == ["a"]
      assert run(ctx, &Images.leaving/0) == ["debian/13"]
      assert {200, %{"images" => [_], "removing" => []}} = control(ctx, :get, "")
    end

    test "on the direct path exOS confirms nothing, and nobody waits", ctx do
      run(ctx, fn -> {:ok, 2} = WorkloadRoutes.change(ctx.uid, "direct") end)
      assert granted(ctx) == ["a"]
      assert {200, answer} = control(ctx, :post, "/remove", %{"name" => "debian/13"})
      assert %{"route" => "direct", "confirmed_by_exos" => nil} = answer
      assert {200, %{"removing" => []}} = control(ctx, :get, "")
    end

    test "another agent that may create meanwhile was not in the question", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "alpine/3.23"})
      with_grants(ctx, fn -> connect!(ctx, "codex", true) end)
      assert confirm(ctx, id) == {:error, :images_changed}
      assert writes(ctx) |> Enum.count(&(elem(&1, 0) == "POST" and elem(&1, 1) == "images")) == 4
      {plan, _} = do!(ctx, %{"add" => "alpine/3.23"})
      assert plan["agents"] == ["claude", "codex"]
    end

    test "nor one that may create only during the copies", ctx do
      {200, %{"plan" => id}} = plan(ctx, %{"add" => "alpine/3.23"})

      answer =
        with_grants(ctx, fn ->
          ProjectIncus.meanwhile!(ctx.incus, 8 + 2, fn -> connect!(ctx, "codex", true) end)
          confirm(ctx, id)
        end)

      assert answer == {:error, :images_changed}
      assert [%{name: "debian/13"}] = show(ctx)
      for project <- ~w(default agents builds tools), do: assert(letters(ctx, project) == ["a"])
    end

    test "an agent that comes later agrees to the images of that time", ctx do
      with_grants(ctx, fn -> connect!(ctx, "codex", true) end)

      images =
        run(ctx, fn ->
          Repo.all(
            from g in Grant,
              where: g.access == "changes" and g.current_state == "active",
              select: {g.principal, g.images}
          )
        end)

      assert {"agent:codex", ["debian/13"]} in images
    end

    test "an agreement without the name gets it with the same command", ctx do
      run(ctx, fn -> Repo.update_all(Grant, set: [images: []]) end)
      assert {200, %{"plan" => id, "images" => []}} = plan(ctx, %{"update" => nil})
      assert is_binary(id)
      count = length(writes(ctx))
      assert {:ok, _} = confirm(ctx, id)
      assert agreement(ctx).images == ["debian/13"]
      assert length(writes(ctx)) == count
    end

    test "who did what is in the records", ctx do
      events =
        run(ctx, fn ->
          grant = agreement(ctx)
          {:ok, _} = Images.remove!(ctx.uid, "debian/13")

          for event <- Repo.all(from e in Event.of(grant), order_by: e.id, preload: :actor),
              event.name in ["widen", "narrow"],
              do: {event.name, event.actor.key}
        end)

      assert List.last(events) == {"narrow", Macus.Auth.owner_key(ctx.uid)}
    end
  end

  test "a made alias has the description that says so", ctx do
    do!(ctx, %{"add" => "debian/13"})
    listed!(ctx)

    assert get_in(ProjectIncus.projects(ctx.incus), ["agents", "aliases", "debian/13"]) == %{
             "target" => print("a"),
             "description" => @made
           }

    id = run(ctx, fn -> Repo.get_by!(Project, name: "agents").id end)

    assert get_in(ProjectIncus.projects(ctx.incus), ["agents", "images", print("a")])[
             "properties"
           ][@mark] == Integer.to_string(id)
  end
end
