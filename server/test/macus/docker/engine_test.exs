defmodule Macus.Docker.EngineTest do
  # Each test has its own Incus socket, engine listener and state directory.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.Docker.{Engine, EngineCatalog, Maintenance, Native, Readiness, State}
  alias Macus.TestSupport.{FakeEngine, IncusBackend}
  alias Opsmaru.Containers.Context, as: DockerContext
  alias Opsmaru.Containers.Native.NetworkRegistry
  alias Opsmaru.Containers.Native.Target, as: NativeTarget
  alias Opsmaru.Incus
  alias Opsmaru.Incus.Server

  @fingerprint String.duplicate("a1", 32)
  @old String.duplicate("0f", 32)
  @marker "user.opsmaru.containers.role"
  @native_marker "user.macus.docker.native"
  @native_profile %{
    "name" => "default",
    "description" => "A Macus profile",
    "config" => %{"user.untouched" => "preserve"},
    "devices" => %{}
  }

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
      extensions: ["certificate_update", "instances", "projects", "instance_oci"],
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
      native_project: nil,
      native_profile: @native_profile,
      native_profile_etag: ~s("macus-native-profile"),
      profile_update: :ok,
      maintenance_error: false,
      create_instance: :ok,
      update_devices: :ok,
      ops: 0
    }
  end

  defp put_world(world, fun), do: Agent.update(world, fun)

  defp incus(world, %{path: "/1.0/profiles/default", qs: qs} = request) do
    if URI.decode_query(qs)["project"] == "macus-containers" do
      Agent.get_and_update(world, fn w -> profile_request(request, w) end)
    end
  end

  defp incus(world, %{method: "GET", path: path, qs: qs})
       when path in ["/1.0/instances", "/1.0/images"] do
    if URI.decode_query(qs)["project"] == "macus-containers" do
      if Agent.get(world, & &1.maintenance_error),
        do: {:error, 500, "fixture backend details must stay private"},
        else: {:sync, []}
    end
  end

  defp incus(world, %{method: method, path: path, body: body}) do
    Agent.get_and_update(world, fn w -> route(method, path, body, w) end)
  end

  defp profile_request(%{method: "GET"}, w),
    do: {{:sync, 200, w.native_profile, %{"etag" => w.native_profile_etag}}, w}

  defp profile_request(%{method: "PUT", headers: headers, body: body}, w) do
    if headers["if-match"] == w.native_profile_etag do
      case w.profile_update do
        :raced ->
          root = %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "3GiB"}
          devices = Map.put(w.native_profile["devices"], "root", root)
          profile = Map.put(w.native_profile, "devices", devices)

          {{:error, 412, "Profile concurrently edited"},
           %{w | profile_update: :lost, native_profile: profile, native_profile_etag: ~s("other")}}

        outcome ->
          profile = Map.merge(w.native_profile, Jason.decode!(body))
          w = %{w | native_profile: profile}

          case outcome do
            :lost -> {{:error, 500, "connection lost"}, w}
            :ok -> {{:sync, %{}}, w}
          end
      end
    else
      {{:error, 412, "missing or stale ETag"}, w}
    end
  end

  defp route("GET", "/1.0/projects/macus-docker", _body, %{project: true} = w),
    do: {{:sync, %{"name" => "macus-docker", "config" => %{}}}, w}

  defp route("GET", "/1.0/projects/macus-docker", _body, w),
    do: {{:error, 404, "Project not found"}, w}

  defp route("GET", "/1.0/projects/macus-containers", _body, %{native_project: project} = w)
       when is_map(project),
       do: {{:sync, project}, w}

  defp route("GET", "/1.0/projects/macus-containers", _body, %{native_project: :unavailable} = w),
    do: {{:error, 500, "Project read unavailable"}, w}

  defp route("GET", "/1.0/projects/macus-containers", _body, w),
    do: {{:error, 404, "Project not found"}, w}

  defp route("POST", "/1.0/projects", body, w) do
    project = Jason.decode!(body)

    if project["name"] == "macus-containers" do
      {{:sync, %{}}, %{w | native_project: project}}
    else
      w = %{w | project: true, created_project: project}

      case w.create_project do
        :lost -> {{:error, 500, "connection lost"}, w}
        :ok -> {{:sync, %{}}, w}
      end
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

  test "ensure builds the isolated native target and schedules its scoped maintenance", ctx do
    readiness = :native_wiring_test_readiness
    start_supervised!({Readiness, name: readiness, observe: fn -> {:error, :unavailable} end})

    config =
      ctx.config
      |> Map.put(:readiness, readiness)
      |> Map.put(:native_template, native_template(ctx.config))

    engine = start_engine!(config)
    assert {:ok, _} = Engine.ensure(engine)

    assert {:ok, %{target: %{client: nested, native: %NativeTarget{client: native}}}, true} =
             Readiness.current(readiness)

    assert nested.connection.project == "macus-docker"
    assert native.connection.project == "macus-containers"
    assert nested.connection.address == native.connection.address
    assert nested.context == native.context
    assert native.connection.request_context == nil

    world = Agent.get(ctx.world, & &1)

    assert world.native_project["config"] == %{
             "features.images" => "true",
             "features.profiles" => "true",
             "features.storage.volumes" => "true",
             "features.networks" => "false",
             @native_marker => "true"
           }

    assert world.native_profile["config"] == @native_profile["config"]

    assert world.native_profile["devices"] == %{
             "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "1GiB"},
             "eth0" => %{"type" => "nic", "network" => "incusbr0"}
           }

    flush()
    assert {:ok, %{target: %{native: %NativeTarget{}}}} = Engine.observe(config)
    assert mutations() == []

    maintenance = start_supervised!({Maintenance, readiness: readiness})
    send(maintenance, :maintain)
    assert_receive {:incus, "GET", "/1.0/instances", instances_query, _}, 1_000
    assert URI.decode_query(instances_query)["project"] == "macus-containers"
    assert_receive {:incus, "GET", "/1.0/images", images_query, _}, 1_000
    assert URI.decode_query(images_query)["project"] == "macus-containers"
  end

  test "maintenance reports separate native failures without logging backend details", ctx do
    readiness = :native_maintenance_log_readiness
    start_supervised!({Readiness, name: readiness, observe: fn -> {:error, :unavailable} end})

    config =
      ctx.config
      |> Map.put(:readiness, readiness)
      |> Map.put(:native_template, native_template(ctx.config))

    assert {:ok, _} = config |> start_engine!() |> Engine.ensure()
    put_world(ctx.world, &%{&1 | maintenance_error: true})
    maintenance = start_supervised!({Maintenance, readiness: readiness})

    log =
      capture_log(fn ->
        send(maintenance, :maintain)
        assert_receive {:incus, "GET", "/1.0/images", _, _}, 1_000
        assert :sys.get_state(maintenance) == readiness
      end)

    assert log =~ "stopped container cleanup failed (native, HTTP 500)"
    assert log =~ "unused image cleanup failed (native, HTTP 500)"
    refute log =~ "fixture backend details must stay private"
  end

  test "profile retries a rejected ETag and preserves a root size changed by the owner", ctx do
    put_world(ctx.world, &%{&1 | profile_update: :raced})
    config = Map.put(ctx.config, :native_template, native_template(ctx.config))
    engine = start_engine!(config)

    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, %{target: %{native: %NativeTarget{}}}} = Engine.observe(config)

    profile = Agent.get(ctx.world, & &1.native_profile)
    assert profile["devices"]["root"]["size"] == "3GiB"
    assert profile["devices"]["eth0"]["network"] == "incusbr0"
    assert profile["config"] == @native_profile["config"]
  end

  test "an unowned native project or an unverified shim leaves Docker nested", ctx do
    put_world(
      ctx.world,
      &%{&1 | native_project: %{"name" => "macus-containers", "config" => %{}}}
    )

    config = Map.put(ctx.config, :native_template, native_template(ctx.config))

    assert {:ok, _} = config |> start_engine!() |> Engine.ensure()
    assert {:ok, %{target: %{native: nil}}} = Engine.observe(config)
    refute_received {:incus, "PUT", "/1.0/profiles/default", _, _}

    path = Path.join(System.tmp_dir!(), "macus-bad-shim-#{System.unique_integer([:positive])}")
    File.write!(path, "unverified")
    on_exit(fn -> File.rm(path) end)
    assert Native.prepare(ctx.config, path) == nil
    assert {:ok, %{target: %{native: nil}}} = Engine.observe(ctx.config)
  end

  test "a missing shim permits nested fallback only after confirming project ownership", ctx do
    engine = start_engine!(ctx.config)

    put_world(ctx.world, &%{&1 | native_project: :unavailable})
    assert {:error, :native_engine_not_ready} = Engine.ensure(engine)
    assert State.load(ctx.state, ctx.uid) == {:ok, nil}

    put_world(ctx.world, &%{&1 | native_project: nil})
    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, record} = State.load(ctx.state, ctx.uid)
    assert {:ok, %{target: %{native: nil}}} = Engine.observe(ctx.config)
    assert Agent.get(ctx.world, & &1.native_project) == nil
    stop_supervised!(Engine)

    configured = Map.put(ctx.config, :native_template, native_template(ctx.config))
    assert {:ok, _} = configured |> start_engine!() |> Engine.ensure()
    assert {:ok, %{target: %{native: %NativeTarget{}}}} = Engine.observe(configured)
    assert State.load(ctx.state, ctx.uid) == {:ok, record}
    stop_supervised!(Engine)

    engine = start_engine!(ctx.config)
    flush()
    assert {:error, :native_shim_unavailable} = Engine.observe(ctx.config)
    assert {:error, :native_shim_unavailable} = Engine.ensure(engine)
    assert mutations() == []
    assert State.load(ctx.state, ctx.uid) == {:ok, record}

    put_world(ctx.world, fn w ->
      project = put_in(w.native_project, ["config", "features.images"], "false")
      %{w | native_project: project}
    end)

    assert {:error, :native_shim_unavailable} = Engine.observe(ctx.config)
  end

  test "an ambiguous native project read or incomplete owned profile refuses readiness", ctx do
    config = Map.put(ctx.config, :native_template, native_template(ctx.config))
    engine = start_engine!(config)
    put_world(ctx.world, &%{&1 | native_project: :unavailable})

    assert {:error, :native_engine_not_ready} = Engine.ensure(engine)
    assert State.load(ctx.state, ctx.uid) == {:ok, nil}

    put_world(ctx.world, &%{&1 | native_project: nil})
    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, record} = State.load(ctx.state, ctx.uid)
    assert {:ok, %{target: %{native: %NativeTarget{}}}} = Engine.observe(config)

    project = Agent.get(ctx.world, & &1.native_project)
    put_world(ctx.world, &%{&1 | native_project: :unavailable})
    flush()
    assert {:error, :native_engine_not_ready} = Engine.observe(config)
    assert mutations() == []

    put_world(ctx.world, &%{&1 | native_project: project, native_profile: @native_profile})
    flush()
    assert {:error, :native_engine_not_ready} = Engine.observe(config)
    assert mutations() == []

    incompatible =
      put_in(@native_profile, ["devices"], %{
        "root" => nil,
        "eth0" => %{"type" => "nic", "network" => "incusbr0"}
      })

    put_world(ctx.world, &%{&1 | native_profile: incompatible})
    assert {:error, :native_engine_not_ready} = Engine.observe(config)
    assert mutations() == []
    assert State.load(ctx.state, ctx.uid) == {:ok, record}
  end

  test "only eligible non-Compose creates without a platform override select native", ctx do
    config = Map.put(ctx.config, :native_template, native_template(ctx.config))
    assert {:ok, _} = config |> start_engine!() |> Engine.ensure()
    assert {:ok, %{target: target, dialer: dialer}} = Engine.observe(config)
    context = %DockerContext{identity: :fixture, target: target, dialer: dialer}
    base = %{"Image" => "alpine:3.22"}
    request = %{route: %{"path" => "/containers/create"}, body: base, query: "name=web"}

    assert Macus.Docker.select_engine(context, request) == :native

    for options <- [
          %{"Labels" => %{"com.docker.compose.project" => "demo"}},
          %{"labels" => %{"com.docker.compose.project" => ""}},
          %{"AttachStdin" => true, "Tty" => true, "OpenStdin" => true},
          %{"HostConfig" => %{"PortBindings" => %{"80/tcp" => [%{"HostPort" => "8080"}]}}},
          %{"HostConfig" => %{"NetworkMode" => "project_default"}}
        ] do
      assert Macus.Docker.select_engine(context, %{request | body: Map.merge(base, options)}) ==
               :nested
    end

    # The CLI translates DOCKER_DEFAULT_PLATFORM into a create query.
    assert Macus.Docker.select_engine(context, %{
             request
             | query: "name=web&platform=linux%2Famd64"
           }) ==
             :nested

    assert Macus.Docker.select_engine(context, %{request | route: %{"path" => "/networks/create"}}) ==
             :nested

    assert Macus.Docker.select_engine(%{context | target: %{target | native: nil}}, request) ==
             :nested

    native = target.native
    {:ok, registry} = NetworkRegistry.new(Incus.project(native.client, "default"), native.client)
    context = %{context | target: %{target | native: %{native | proxy_registry: registry}}}

    for {protocol, engine} <- [{"tcp", :native}, {"udp", :nested}] do
      body = %{
        "Image" => "postgres:16",
        "HostConfig" => %{
          "PortBindings" => %{
            "5432/#{protocol}" => [%{"HostIp" => "127.0.0.1", "HostPort" => "0"}]
          }
        }
      }

      assert Macus.Docker.select_engine(context, %{request | body: body}) == engine
    end
  end

  defp native_template(config) do
    {connection, context} = Engine.connection(config)

    %NativeTarget{
      client: %Incus{connection: connection, context: context, server: %Server{}},
      init: %{
        "aarch64" => %{
          path: "/private/tmp/macus-fixture-native-init",
          sha256: NativeTarget.digests()["aarch64"]
        }
      }
    }
  end

  test "a repeat ensure preserves absent preferences in legacy state", ctx do
    engine = start_engine!(ctx.config)
    assert {:ok, _} = Engine.ensure(engine)
    flush()

    assert {:ok, %{outdated: false}} = Engine.ensure(engine)
    assert mutations() == []
    assert {:ok, record} = State.load(ctx.state, ctx.uid)
    refute Map.has_key?(record, :compose_placements)
    refute Map.has_key?(record, :forward_ports)
  end

  test "ensuring after engine process restart retains Compose and forwarding preferences", ctx do
    placements = %{"shop" => :nested, "shop-v2" => :nested}

    assert :ok =
             State.write(ctx.state, ctx.uid, %{
               enabled: true,
               project: "macus-docker",
               instance: "engine",
               catalog_id: "older-catalog",
               fingerprint: @old,
               compose_placements: placements,
               forward_ports: true
             })

    engine = start_engine!(ctx.config)
    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, %{capabilities: %{maximum: "1.57"}}} = Engine.observe(ctx.config)

    stop_supervised!(Engine)
    restarted = start_engine!(ctx.config)
    assert {:ok, %{outdated: false}} = Engine.ensure(restarted)

    assert {:ok,
            %{
              catalog_id: "docker-engine-29.10.0-1",
              compose_placements: ^placements,
              forward_ports: true
            }} = State.load(ctx.state, ctx.uid)
  end

  test "an unavailable Compose target retains the native placement across engine restart", ctx do
    engine = start_engine!(ctx.config)
    assert {:ok, _} = Engine.ensure(engine)
    assert {:ok, state} = State.load(ctx.state, ctx.uid)
    retained = Map.put(state, :compose_placements, %{"shop" => :native})
    assert :ok = State.write(ctx.state, ctx.uid, retained)

    stop_supervised!(Engine)
    restarted = start_engine!(ctx.config)
    assert {:error, :compose_unavailable} = Engine.ensure(restarted)
    assert {:error, :compose_unavailable} = Engine.observe(ctx.config)
    assert {:ok, ^retained} = State.load(ctx.state, ctx.uid)
  end

  test "an elapsed or unauthorized enrollment reaches no runtime, inventory or state writer",
       ctx do
    request = %{
      scopes: ["runtime.write"],
      credential: {:bearer, "revoked", "missing", ["runtime.write"]}
    }

    now = System.monotonic_time(:millisecond)

    assert {:reply, {:error, :busy}, _} =
             Engine.handle_call(
               {:enroll_compose, "test", request, now - 5},
               {self(), :tag},
               ctx.config
             )

    assert {:reply, {:error, :unauthorized}, _} =
             Engine.handle_call(
               {:enroll_compose, "test", request, now + 1_000},
               {self(), :tag},
               ctx.config
             )

    assert {:ok, nil} = State.load(ctx.state, ctx.uid)
    assert mutations() == []
  end

  test "malformed Compose placement blocks ensure before Incus access or a rewrite", ctx do
    contents =
      Jason.encode!(%{
        schema_version: 1,
        enabled: true,
        project: "macus-docker",
        instance: "engine",
        compose_placements: nil
      })

    path = State.path(ctx.state)
    File.write!(path, contents)
    File.chmod!(path, 0o600)
    engine = start_engine!(ctx.config)

    assert {:error, :invalid_state} = Engine.ensure(engine)
    assert {:error, :invalid_state} = Engine.observe(ctx.config)
    refute_received {:incus, _, _, _, _}
    refute_received {:engine, _, _, _}
    assert File.read!(path) == contents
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
