defmodule Macus.TestSupport.ProjectIncus do
  @moduledoc """
  A scripted Incus that keeps projects, their default profile, images and aliases, as
  Incus 7.0.1 does by its source. No real Incus takes part.

  What matters for `Macus.Incus.Project`:

    * A new project has an empty profile `default`.
    * An image comes from any other project that has it. If none has it, the operation
      fails.
    * With `simplestreams` it comes from the image server, which here is the list of
      `offer!/2`. `downloads/1` says what came from there. Incus asks the server also for
      an image that it has, but loads the file only once.
    * A restricted project with `restricted.images.servers` takes no other image, also none
      without a server.
    * A project with an image or anything else in it is not deleted, and nothing here
      knows `force`.
    * A write with an old ETag is refused.

  `stop_at!/3` decides what happens at one request, counted from the next one on:
  `:before` and `:after` leave it without an answer for ever, before or after it took
  effect, and tell the test. `:lost` carries it out and gives no valid answer, and
  `:refused` does not and answers with an error. `:no_etag` leaves the ETag out.
  """

  use Agent

  alias Macus.TestSupport.IncusBackend
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context}

  @owner {:macus, "project-incus"}
  @operation "a0000000-0000-4000-8000-000000000001"

  @doc "Starts it with a socket in the private directory `root`. Returns it and a client."
  def start!(root) do
    {:ok, incus} = Agent.start_link(fn -> world(%{}) end)
    socket = Path.join(root, "incus.sock")

    IncusBackend.start!(socket, self(),
      extensions: ["projects", "instance_all_projects"],
      script: &if(&1.path != "/1.0", do: answer(incus, &1))
    )

    context = Context.new!(owner: @owner, identity: :test, ready?: fn -> true end)
    {:ok, client} = Incus.connect(Connection.unix!(socket, owner: @owner), context)
    {incus, client}
  end

  defp world(projects),
    do: %{
      projects: projects,
      log: [],
      stop: nil,
      count: 0,
      operation: nil,
      version: 0,
      offered: [],
      asked: [],
      downloads: [],
      instances: []
    }

  @doc "Begins again with `projects`, and forgets the requests."
  def reset!(incus, projects), do: Agent.update(incus, fn _ -> world(projects) end)

  @doc "A project of somebody else, or one that Macus made with `fields`."
  def project(fields \\ %{}) do
    Map.merge(
      %{
        "description" => "",
        "config" => %{},
        "profile" => %{"description" => "", "config" => %{}, "devices" => %{}},
        "images" => %{},
        "aliases" => %{},
        "other" => []
      },
      fields
    )
  end

  @doc "An image without a mark."
  def image, do: %{"properties" => %{"os" => "Debian"}, "auto_update" => false}

  def projects(incus), do: Agent.get(incus, & &1.projects)
  def put!(incus, path, value), do: Agent.update(incus, &put_in(&1, [:projects | path], value))

  def drop!(incus, path),
    do: Agent.update(incus, &(pop_in(&1, [:projects | path]) |> elem(1)))

  @doc "The instances of all projects, as Incus lists them with their profiles applied."
  def instances!(incus, instances), do: Agent.update(incus, &%{&1 | instances: instances})

  @doc "The requests so far, as `{method, path, project, body}`."
  def log(incus), do: Agent.get(incus, &Enum.reverse(&1.log))
  def writes(incus), do: Enum.reject(log(incus), &(elem(&1, 0) == "GET"))

  @doc "The image server has these fingerprints from now on."
  def offer!(incus, fingerprints),
    do: Agent.update(incus, &%{&1 | offered: fingerprints})

  @doc "The fingerprints whose files came from the image server."
  def downloads(incus), do: Agent.get(incus, &Enum.reverse(&1.downloads))

  @doc "Those that Incus asked the image server for, in which project."
  def asked(incus), do: Agent.get(incus, &Enum.reverse(&1.asked))

  def stop_at!(incus, number, how) do
    test = self()
    Agent.update(incus, &%{&1 | stop: {number, how, test}, count: 0})
  end

  @doc "Runs `fun` in the middle of request `number`, before Incus carries it out."
  def meanwhile!(incus, number, fun) when is_function(fun, 0), do: stop_at!(incus, number, fun)

  defp answer(incus, request) do
    how =
      Agent.get_and_update(incus, fn world ->
        count = world.count + 1
        entry = {request.method, request.path, query(request)["project"], body(request)}
        world = %{world | count: count, log: [entry | world.log]}

        case world.stop do
          {^count, how, test} -> {{how, test}, world}
          _ -> {nil, world}
        end
      end)

    case how do
      {:before, test} ->
        stopped(test)

      {:after, test} ->
        carry_out(incus, request)
        stopped(test)

      {:lost, _test} ->
        carry_out(incus, request)
        {:binary, 200, %{}, "no envelope"}

      {:refused, _test} ->
        {:error, 500, "refused by the test"}

      {:no_etag, _test} ->
        {:sync, 200, data, %{"etag" => _}} = carry_out(incus, request)
        {:sync, 200, data, %{}}

      {fun, _test} when is_function(fun) ->
        fun.()
        carry_out(incus, request)

      nil ->
        carry_out(incus, request)
    end
  end

  defp stopped(test) do
    send(test, :stopped)
    Process.sleep(:infinity)
  end

  defp query(request), do: URI.decode_query(request.qs)
  defp body(%{body: ""}), do: nil
  defp body(%{body: body}), do: Jason.decode!(body)

  defp carry_out(incus, request) do
    parts = request.path |> String.split("/", trim: true) |> Enum.map(&URI.decode/1) |> tl()
    query = query(request)
    if query["force"], do: raise("Macus must never force Incus")
    call = {request.method, parts, query["project"]}

    Agent.get_and_update(incus, fn world ->
      case request(call, request, world) do
        {:write, answer, world} -> {answer, %{world | version: world.version + 1}}
        answer -> {answer, world}
      end
    end)
  end

  # Projects.

  defp request({"GET", ["projects"], _}, _request, world),
    do: {:sync, for({name, project} <- world.projects, do: shown(name, project))}

  defp request({"GET", ["projects", name], _}, _request, world) do
    with %{} = project <- world.projects[name] || missing(), do: found(shown(name, project))
  end

  defp request({"POST", ["projects"], _}, request, world) do
    body = body(request)

    if world.projects[body["name"]] do
      {:error, 409, "This \"projects\" entry already exists"}
    else
      profile = %{
        "description" => "Default Incus profile for project #{body["name"]}",
        "config" => %{},
        "devices" => %{}
      }

      fields = body |> Map.take(["description", "config"]) |> Map.put("profile", profile)
      {:write, {:sync, %{}}, put_in(world.projects[body["name"]], project(fields))}
    end
  end

  defp request({"DELETE", ["projects", name], _}, _request, world) do
    case world.projects[name] do
      nil ->
        missing()

      project ->
        if length(used_by(name, project)) == 1,
          do: {:write, {:sync, %{}}, update_in(world.projects, &Map.delete(&1, name))},
          else: {:error, 500, "Only empty projects can be removed."}
    end
  end

  defp request({"GET", ["operations", @operation], _}, _request, world) do
    {status, code} = if world.operation == "", do: {"Success", 200}, else: {"Failure", 400}
    {:sync, operation(status, code, world.operation)}
  end

  defp request({"GET", ["instances"], _}, request, world) do
    %{"all-projects" => "true", "recursion" => "1"} = query(request)
    {:sync, world.instances}
  end

  # Everything else is in a project.
  defp request({method, parts, name}, request, world) do
    case world.projects[name] do
      nil -> missing()
      project -> inside({method, parts}, project, name, request, world)
    end
  end

  defp inside({"GET", ["profiles", "default"]}, project, _name, _request, _world),
    do: project["profile"] |> Map.put("name", "default") |> found()

  defp inside({"PUT", ["profiles", "default"]}, project, name, request, world) do
    unchanged(request, Map.put(project["profile"], "name", "default"), fn ->
      {:write, {:sync, %{}}, put_in(world.projects[name]["profile"], body(request))}
    end)
  end

  defp inside({"GET", ["images"]}, project, _name, _request, _world),
    do: {:sync, for({fingerprint, _} <- project["images"], do: image(project, fingerprint))}

  defp inside({"POST", ["images"]}, project, name, request, world) do
    %{"source" => %{"fingerprint" => fingerprint} = source} = body = body(request)

    # As imageDownload of Incus, which needs no server only with this protocol.
    server? = %{"direct" => false, "simplestreams" => true}[source["protocol"]]
    server = if server?, do: "https://images.linuxcontainers.org", else: ""
    if source["server"] != server, do: raise("no such server")
    if server? and source["image_type"] != "container", do: raise("no container")
    known = known(world, fingerprint)
    world = if server?, do: update_in(world.asked, &[{name, fingerprint} | &1]), else: world

    {world, known} =
      if server? and known == nil and fingerprint in world.offered,
        do: {update_in(world.downloads, &[fingerprint | &1]), image()},
        else: {world, known}

    cond do
      refused?(project["config"], server) ->
        {:write, accepted(), %{world | operation: "Image server isn't allowed in this project"}}

      server? and fingerprint not in world.offered ->
        {:write, accepted(), %{world | operation: "The requested image couldn't be found"}}

      project["images"][fingerprint] ->
        {:write, accepted(), %{world | operation: ""}}

      known ->
        image = %{
          "properties" => Map.merge(known["properties"], body["properties"] || %{}),
          "auto_update" => body["auto_update"],
          "profiles" => body["profiles"] || ["default"]
        }

        world = put_in(world.projects[name]["images"][fingerprint], image)
        {:write, accepted(), %{world | operation: ""}}

      true ->
        {:write, accepted(), %{world | operation: "unsupported protocol scheme"}}
    end
  end

  defp inside({"GET", ["images", "aliases", alias]}, project, _name, _request, _world) do
    with %{} = entry <- project["aliases"][alias] || missing(),
         do: found(Map.merge(entry, %{"name" => alias, "type" => "container"}))
  end

  defp inside({"POST", ["images", "aliases"]}, project, name, request, world) do
    {alias, entry} = Map.pop(body(request), "name")

    if project["aliases"][alias] || !project["images"][entry["target"]],
      do: {:error, 409, "Alias \"#{alias}\" already exists"},
      else: {:write, {:sync, %{}}, put_in(world.projects[name]["aliases"][alias], entry)}
  end

  defp inside({"PUT", ["images", "aliases", alias]}, project, name, request, world) do
    entry = Map.merge(project["aliases"][alias], %{"name" => alias, "type" => "container"})

    unchanged(request, entry, fn ->
      {:write, {:sync, %{}}, put_in(world.projects[name]["aliases"][alias], body(request))}
    end)
  end

  defp inside({"GET", ["images", fingerprint]}, project, _name, _request, _world) do
    if project["images"][fingerprint],
      do: found(image(project, fingerprint)),
      else: missing()
  end

  defp inside({"DELETE", ["images", fingerprint]}, project, name, _request, world) do
    if project["images"][fingerprint] do
      aliases = Map.reject(project["aliases"], &(elem(&1, 1)["target"] == fingerprint))

      world =
        update_in(world.projects[name], fn project ->
          %{
            project
            | "aliases" => aliases,
              "images" => Map.delete(project["images"], fingerprint)
          }
        end)

      {:write, accepted(), %{world | operation: ""}}
    else
      missing()
    end
  end

  defp inside({"DELETE", ["images", "aliases", alias]}, project, name, _request, world) do
    if project["aliases"][alias],
      do:
        {:write, {:sync, %{}}, update_in(world.projects[name]["aliases"], &Map.delete(&1, alias))},
      else: missing()
  end

  defp known(world, fingerprint),
    do: Enum.find_value(world.projects, fn {_, project} -> project["images"][fingerprint] end)

  # AllowImageDownload
  defp refused?(config, server) do
    servers = config["restricted.images.servers"] || ""
    host = String.replace_prefix(server, "https://", "")

    config["restricted"] == "true" and servers != "" and
      host not in (servers |> String.split(",") |> Enum.map(&String.trim/1))
  end

  defp image(project, fingerprint) do
    aliases =
      for {name, %{"target" => ^fingerprint} = entry} <- project["aliases"],
          do: %{"name" => name, "description" => entry["description"]}

    Map.merge(project["images"][fingerprint], %{
      "fingerprint" => fingerprint,
      "type" => "container",
      "aliases" => aliases
    })
  end

  defp shown(name, project) do
    %{
      "name" => name,
      "description" => project["description"],
      "config" => project["config"],
      "used_by" => used_by(name, project)
    }
  end

  defp used_by(name, project) do
    images = for {fingerprint, _} <- project["images"], do: "images/#{fingerprint}"

    for path <- ["profiles/default" | images] ++ project["other"],
        do: "/1.0/#{path}?project=#{name}"
  end

  defp found(data), do: {:sync, 200, data, %{"etag" => etag(data)}}
  defp missing, do: {:error, 404, "Not found"}

  defp etag(data), do: ~s("#{:erlang.phash2(data)}")

  defp unchanged(request, data, write) do
    if request.headers["if-match"] == etag(data),
      do: write.(),
      else: {:error, 412, "Precondition failed"}
  end

  defp accepted, do: {:async, operation("Running", 103, "")}

  defp operation(status, code, error) do
    %{
      "id" => @operation,
      "class" => "task",
      "description" => "Images",
      "created_at" => "2026-12-31T00:00:00Z",
      "updated_at" => "2026-12-31T00:00:00Z",
      "status" => status,
      "status_code" => code,
      "resources" => %{},
      "metadata" => %{},
      "may_cancel" => false,
      "err" => error,
      "location" => "none"
    }
  end
end
