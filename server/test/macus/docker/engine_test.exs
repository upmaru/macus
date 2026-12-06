defmodule Macus.Docker.EngineTest do
  # Each test has its own Incus socket, engine listener and state directory.
  use ExUnit.Case, async: true

  alias Macus.Configuration
  alias Macus.Docker.{Engine, EngineCatalog, Readiness, State}
  alias Macus.TestSupport.{FakeEngine, IncusBackend}

  @fingerprint String.duplicate("a1", 32)
  @old String.duplicate("0f", 32)
  @marker "user.opsmaru.containers.role"

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "macus-engine-#{n}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    state_dir = Path.join(root, "state")
    File.mkdir!(state_dir)
    File.chmod!(state_dir, 0o700)
    {:ok, state} = Configuration.new(state_dir)
    File.mkdir!(Configuration.gateway_dir(state))
    File.chmod!(Configuration.gateway_dir(state), 0o700)
    %File.Stat{uid: uid} = File.lstat!(state_dir)
    on_exit(fn -> File.rm_rf!(root) end)

    # Unix socket paths are short: keep it out of the nested root.
    socket = Path.join(System.tmp_dir!(), "me-#{n}.sock")
    world = start_supervised!({Agent, fn -> world() end})

    IncusBackend.start!(socket, self(),
      extensions: ["certificate_update", "instances", "projects"],
      script: &incus(world, &1)
    )

    engine = FakeEngine.start!(self())

    config = %{
      state: state,
      uid: uid,
      owner_key: "owner-#{n}",
      incus_socket: socket,
      catalog: fn -> {:ok, catalog()} end,
      shares: fn -> {:ok, []} end,
      dialer: FakeEngine.dialer(engine),
      ensure_timeout: 10_000,
      observe_timeout: 2_000
    }

    %{config: config, world: world, state: state, uid: uid}
  end

  defp catalog do
    %EngineCatalog{
      id: "docker-engine-29.10.0-1",
      fingerprint: @fingerprint,
      archive_name: "engine.tar.xz",
      archive_url: "https://example.invalid/engine.tar.xz",
      archive_bytes: 1,
      docker_version: "29.10.0",
      helper_path: "/usr/local/libexec/macus/docker-exec-bridge",
      helper_sha256: String.duplicate("b2", 32),
      lock_sha256: String.duplicate("c3", 32),
      build: %{}
    }
  end

  defp start_engine!(config) do
    name = :"engine_#{System.unique_integer([:positive])}"
    start_supervised!({Engine, name: name, config: config})
    name
  end

  # --- The scripted guest ---------------------------------------------------

  # What the guest holds, and how its next mutations behave: `:ok`, `:lost`
  # (applied, then a 500 in place of the answer) or `:wait_lost` (applied,
  # the operation wait fails).
  defp world do
    %{
      project: false,
      instance: nil,
      created_project: nil,
      create_project: :ok,
      create_instance: :ok,
      update_devices: :ok,
      ops: 0
    }
  end

  defp put_world(world, fun), do: Agent.update(world, fun)

  defp incus(world, %{method: method, path: path, body: body}) do
    Agent.get_and_update(world, fn w -> route(method, path, body, w) end)
  end

  defp route("GET", "/1.0/projects/macus-docker", _body, %{project: true} = w),
    do: {{:sync, %{"name" => "macus-docker", "config" => %{}}}, w}

  defp route("GET", "/1.0/projects/macus-docker", _body, w),
    do: {{:error, 404, "Project not found"}, w}

  defp route("POST", "/1.0/projects", body, w) do
    w = %{w | project: true, created_project: Jason.decode!(body)}

    case w.create_project do
      :lost -> {{:error, 500, "connection lost"}, w}
      :ok -> {{:sync, %{}}, w}
    end
  end

  defp route("GET", "/1.0/instances/engine", _body, %{instance: nil} = w),
    do: {{:error, 404, "Instance not found"}, w}

  defp route("GET", "/1.0/instances/engine", _body, w), do: {{:sync, w.instance}, w}

  defp route("GET", "/1.0/instances/engine/state", _body, %{instance: nil} = w),
    do: {{:error, 404, "Instance not found"}, w}

  defp route("GET", "/1.0/instances/engine/state", _body, w),
    do: {{:sync, %{"status" => w.instance["status"]}}, w}

  defp route("POST", "/1.0/instances", _body, %{create_instance: :image_missing} = w),
    do: {{:error, 404, "Image not found"}, w}

  defp route("POST", "/1.0/instances", body, w) do
    request = Jason.decode!(body)

    instance = %{
      "name" => request["name"],
      "type" => "container",
      "status" => "Stopped",
      "config" =>
        Map.put(request["config"], "volatile.base_image", request["source"]["fingerprint"]),
      "devices" => request["devices"] || %{},
      "profiles" => request["profiles"]
    }

    w = %{w | instance: instance}

    case w.create_instance do
      :lost -> {{:error, 500, "connection lost"}, w}
      :wait_lost -> async(w, :lost)
      :ok -> async(w, :ok)
    end
  end

  defp route("PUT", "/1.0/instances/engine/state", body, w) do
    "start" = Jason.decode!(body)["action"]
    async(%{w | instance: %{w.instance | "status" => "Running"}}, :ok)
  end

  # `update_devices`: `:ok`, `:wait_lost` (applied, the wait fails) or
  # `:lost` (not applied, the wait fails).
  defp route("PUT", "/1.0/instances/engine", body, w) do
    request = Jason.decode!(body)

    w =
      if w.update_devices == :lost,
        do: w,
        else: %{w | instance: %{w.instance | "devices" => request["devices"]}}

    async(w, if(w.update_devices == :ok, do: :ok, else: :lost))
  end

  defp route("GET", "/1.0/operations/" <> rest, _body, w) do
    id = rest |> String.split("/") |> hd()

    case Map.get(w, {:op, id}) do
      :lost -> {{:error, 500, "connection lost"}, w}
      _ -> {{:sync, operation(id, "Success", 200)}, w}
    end
  end

  defp route(_method, _path, _body, w), do: {nil, w}

  defp async(w, outcome) do
    id = "op-#{w.ops + 1}"
    w = w |> Map.put(:ops, w.ops + 1) |> Map.put({:op, id}, outcome)
    {{:async, operation(id, "Running", 103)}, w}
  end

  defp operation(id, status, code) do
    %{
      "id" => id,
      "class" => "task",
      "description" => "Engine",
      "created_at" => "2026-12-05T00:00:00Z",
      "updated_at" => "2026-12-05T00:00:00Z",
      "status" => status,
      "status_code" => code,
      "resources" => %{"instances" => ["/1.0/instances/engine"]},
      "metadata" => %{},
      "may_cancel" => false,
      "err" => "",
      "location" => "none"
    }
  end

  defp running(fingerprint, devices \\ %{}) do
    %{
      "name" => "engine",
      "type" => "container",
      "status" => "Running",
      "config" => %{
        @marker => "engine",
        "security.nesting" => "true",
        "volatile.base_image" => fingerprint
      },
      "devices" => devices,
      "profiles" => ["default"]
    }
  end

  # Mutating Incus requests received so far, in order.
  defp mutations do
    receive do
      {:incus, method, path, _qs, _headers} when method in ["POST", "PUT", "PATCH", "DELETE"] ->
        [{method, path} | mutations()]

      {:incus, _method, _path, _qs, _headers} ->
        mutations()
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # --- Ensure ---------------------------------------------------------------

  test "first ensure creates the project and the engine and records the state", ctx do
    engine = start_engine!(ctx.config)

    assert {:ok, status} = Engine.ensure(engine)

    assert status == %{
             project: "macus-docker",
             instance: "engine",
             minimum: "1.24",
             maximum: "1.57",
             outdated: false
           }

    assert [
             {"POST", "/1.0/projects"},
             {"POST", "/1.0/instances"},
             {"PUT", "/1.0/instances/engine/state"}
           ] = mutations()

    world = Agent.get(ctx.world, & &1)

    assert world.created_project["config"] == %{
             "features.images" => "false",
             "features.profiles" => "false",
             "features.storage.volumes" => "true",
             "features.networks" => "false"
           }

    assert world.instance["config"]["boot.autostart"] == "true"
    assert world.instance["config"][@marker] == "engine"
    assert world.instance["profiles"] == ["default"]
    assert_received {:incus_request_body, "POST", "/1.0/instances", create}

    assert %{"source" => %{"type" => "image", "fingerprint" => @fingerprint}} =
             Jason.decode!(create)

    assert_received {:engine, "GET", "/_ping", _}
    assert_received {:engine, "GET", "/version", _}

    assert {:ok,
            %{
              enabled: true,
              project: "macus-docker",
              instance: "engine",
              catalog_id: "docker-engine-29.10.0-1",
              fingerprint: @fingerprint
            }} = State.load(ctx.state, ctx.uid)
  end

  test "a repeat ensure changes nothing", ctx do
    engine = start_engine!(ctx.config)
    assert {:ok, _} = Engine.ensure(engine)
    flush()

    assert {:ok, %{outdated: false}} = Engine.ensure(engine)
    assert mutations() == []
  end

  test "an engine from another fingerprint is reported outdated and left unchanged", ctx do
    put_world(ctx.world, &%{&1 | project: true, instance: running(@old)})
    engine = start_engine!(ctx.config)

    assert {:ok, %{outdated: true}} = Engine.ensure(engine)
    assert mutations() == []
    assert {:ok, %{fingerprint: @old}} = State.load(ctx.state, ctx.uid)
    assert Agent.get(ctx.world, & &1.instance["config"]["volatile.base_image"]) == @old
  end

  test "without a measured catalog entry nothing reaches Incus", ctx do
    config = %{ctx.config | catalog: fn -> {:error, {:unavailable, :missing}} end}
    engine = start_engine!(config)

    assert {:error, :unavailable} = Engine.ensure(engine)
    refute_received {:incus, _, _, _, _}
    refute_received {:engine, _, _, _}
    assert {:ok, nil} = State.load(ctx.state, ctx.uid)
  end

  test "a missing pinned image fails setup without trying another source", ctx do
    put_world(ctx.world, &%{&1 | project: true, create_instance: :image_missing})
    engine = start_engine!(Map.delete(ctx.config, :catalog))
    assert {:ok, catalog} = EngineCatalog.current()

    assert {:error, :runtime_not_ready} = Engine.ensure(engine)
    assert mutations() == [{"POST", "/1.0/instances"}]
    assert_received {:incus_request_body, "POST", "/1.0/instances", create}
    assert Jason.decode!(create)["source"] == EngineCatalog.spec_source(catalog)
    refute_received {:engine, _, _, _}
    assert {:ok, nil} = State.load(ctx.state, ctx.uid)
  end

  test "an uncertain project create is observed, not replayed", ctx do
    put_world(ctx.world, &%{&1 | create_project: :lost})
    engine = start_engine!(ctx.config)

    assert {:ok, _} = Engine.ensure(engine)
    assert [{"POST", "/1.0/projects"}, {"POST", "/1.0/instances"} | _] = mutations()
  end

  test "an uncertain engine create is reconciled by reading the instance", ctx do
    put_world(ctx.world, &%{&1 | create_instance: :lost})
    engine = start_engine!(ctx.config)

    assert {:error, :uncertain} = Engine.ensure(engine)
    assert {:ok, nil} = State.load(ctx.state, ctx.uid)
    flush()

    # The create was applied: the next ensure finds and starts the engine
    # instead of creating it again.
    assert {:ok, %{outdated: false}} = Engine.ensure(engine)
    assert mutations() == [{"PUT", "/1.0/instances/engine/state"}]
  end

  test "a lost operation wait is reconciled by reading the instance", ctx do
    put_world(ctx.world, &%{&1 | create_instance: :wait_lost})
    engine = start_engine!(ctx.config)

    assert {:error, :uncertain} = Engine.ensure(engine)
    flush()
    assert {:ok, _} = Engine.ensure(engine)
    refute {"POST", "/1.0/instances"} in mutations()
  end

  test "share devices follow the runtime configuration", ctx do
    shares = :persistent_term
    key = {__MODULE__, make_ref()}
    shares.put(key, [%{name: "code", read_only: false}])
    config = %{ctx.config | shares: fn -> {:ok, shares.get(key)} end}
    engine = start_engine!(config)

    assert {:ok, _} = Engine.ensure(engine)

    assert %{"macus-share-code" => %{"type" => "disk", "readonly" => "false"} = device} =
             Agent.get(ctx.world, & &1.instance["devices"])

    assert device["source"] == device["path"]
    flush()

    shares.put(key, [])
    put_world(ctx.world, fn w -> put_in(w.instance["devices"]["root"], %{"type" => "disk"}) end)
    assert {:ok, _} = Engine.ensure(engine)
    assert mutations() == [{"PUT", "/1.0/instances/engine"}]
    assert Agent.get(ctx.world, & &1.instance["devices"]) == %{"root" => %{"type" => "disk"}}
    :persistent_term.erase(key)
  end

  test "a share update Incus did not confirm counts only once the devices are read back",
       ctx do
    key = {__MODULE__, make_ref()}
    :persistent_term.put(key, [])
    config = %{ctx.config | shares: fn -> {:ok, :persistent_term.get(key)} end}
    engine = start_engine!(config)
    assert {:ok, _} = Engine.ensure(engine)

    :persistent_term.put(key, [%{name: "code", read_only: true}])
    put_world(ctx.world, &%{&1 | update_devices: :wait_lost})
    assert {:ok, _} = Engine.ensure(engine)

    :persistent_term.put(key, [])
    put_world(ctx.world, &%{&1 | update_devices: :lost})
    assert {:error, :uncertain} = Engine.ensure(engine)
    assert Map.has_key?(Agent.get(ctx.world, & &1.instance["devices"]), "macus-share-code")
    :persistent_term.erase(key)
  end

  test "ensure publishes the snapshot to the readiness cache", ctx do
    readiness = :"readiness_#{System.unique_integer([:positive])}"
    config = Map.put(ctx.config, :readiness, readiness)

    start_supervised!(
      {Readiness, name: readiness, observe: fn -> {:error, :engine_not_ready} end}
    )

    engine = start_engine!(config)
    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, snapshot, true} = Readiness.current(readiness)
    assert snapshot.capabilities.minimum == "1.24"
    assert snapshot.capabilities.maximum == "1.57"
    assert snapshot.target.instance == "engine"
  end

  # --- Observe --------------------------------------------------------------

  test "a probe whose bridge dial fails is remembered, not retried in a loop", ctx do
    :ok =
      State.write(ctx.state, ctx.uid, %{
        enabled: true,
        project: "macus-docker",
        instance: "engine",
        catalog_id: "docker-engine-29.10.0-1",
        fingerprint: @fingerprint
      })

    put_world(ctx.world, &%{&1 | project: true, instance: running(@fingerprint)})
    readiness = :"readiness_#{System.unique_integer([:positive])}"
    # The production dialer: the scripted guest refuses its exec.
    config = %{ctx.config | dialer: Macus.Docker.Dialer.dialer("/usr/libexec/bridge", readiness)}
    observed = :counters.new(1, [])

    start_supervised!(
      {Readiness,
       name: readiness,
       observe: fn ->
         :counters.add(observed, 1, 1)
         Engine.observe(config)
       end}
    )

    assert {:error, :engine_not_ready} = Readiness.check(readiness, 5_000)
    Process.sleep(300)
    assert :counters.get(observed, 1) == 1
    assert {:error, :engine_not_ready} = Readiness.check(readiness, 5_000)
    assert :counters.get(observed, 1) == 1

    # The snapshot a request uses still invalidates on its own dial failure.
    assert {Macus.Docker.Dialer, %{readiness: ^readiness}} = config.dialer
    assert {Macus.Docker.Dialer, %{readiness: nil}} = Macus.Docker.Dialer.probe(config.dialer)
  end

  test "observe reports each state without changing anything", ctx do
    assert {:error, :not_set_up} = Engine.observe(ctx.config)

    :ok =
      State.write(ctx.state, ctx.uid, %{
        enabled: true,
        project: "macus-docker",
        instance: "engine",
        catalog_id: "docker-engine-29.10.0-1",
        fingerprint: @fingerprint
      })

    assert {:error, :engine_missing} = Engine.observe(ctx.config)

    put_world(
      ctx.world,
      &%{&1 | project: true, instance: %{running(@fingerprint) | "status" => "Stopped"}}
    )

    assert {:error, :engine_stopped} = Engine.observe(ctx.config)

    put_world(ctx.world, &%{&1 | instance: running(@fingerprint)})
    assert {:ok, %{capabilities: %{maximum: "1.57"}}} = Engine.observe(ctx.config)

    dead = %{ctx.config | dialer: {FakeEngine.Dialer, %{port: 1}}}
    assert {:error, :engine_not_ready} = Engine.observe(dead)

    gone = %{ctx.config | incus_socket: ctx.config.incus_socket <> ".missing"}
    assert {:error, :runtime_not_ready} = Engine.observe(gone)

    assert mutations() == []
  end
end
