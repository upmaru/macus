defmodule Macus.Docker.NativeComposeTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.{Engine, Native}
  alias Macus.TestSupport.IncusBackend
  alias Opsmaru.Containers.Native.Target
  alias Opsmaru.Incus

  @project "macus-containers"
  @marker "user.macus.docker.compose"
  @access "restricted.networks.access"
  @etag ~s("compose-etag")
  @fresh_etag ~s("compose-fresh-etag")
  @profile_etag ~s("profile-etag")
  @fresh_profile_etag ~s("profile-fresh-etag")
  @isolated_idmap "security.idmap.isolated"
  @profile %{
    "name" => "default",
    "description" => "The configured default profile",
    "config" => %{"user.note" => "preserved", @isolated_idmap => "true"},
    "devices" => %{
      "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"},
      "eth0" => %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
    }
  }
  @project_data %{
    "name" => @project,
    "description" => "The owner's project description",
    "config" => %{
      "features.images" => "true",
      "features.profiles" => "true",
      "features.storage.volumes" => "true",
      "features.networks" => "false",
      "user.macus.docker.native" => "true",
      "user.keep" => "keep this setting",
      @access => "existing-bridge"
    }
  }

  setup do
    socket = Path.join(System.tmp_dir!(), "nc-#{System.unique_integer([:positive])}.sock")
    world = start_supervised!({Agent, fn -> world() end})

    IncusBackend.start!(socket, self(),
      extensions: ~w(instance_oci projects network network_acl network_state storage),
      script: &respond(world, &1)
    )

    {connection, context} =
      Engine.connection(%{incus_socket: socket, owner_key: "native-compose-fixture"})

    assert {:ok, base} = Incus.connect(connection, context)
    %{base: base, world: world}
  end

  test "a target without an exact qualifying shim and a configured share cannot activate",
       %{base: base, world: world} do
    unqualified = %Target{
      client: Incus.project(base, @project),
      init: %{"aarch64" => %{path: "/unused", sha256: String.duplicate("0", 64)}}
    }

    assert {:error, :compose_unavailable} = Native.compose(base, unqualified, [], :enable)
    assert {:error, :compose_unavailable} = Native.compose(base, unqualified, [%{}], :enable)
    assert Agent.get(world, & &1.requests) == []
  end

  test "the ZFS pool and the inherited bridge's IPv4 are verified on the default registry",
       %{base: base, world: world} do
    assert {:ok, "10.80.0.1"} = Native.compose_guest_resources(base)

    assert Enum.map(Agent.get(world, &Enum.reverse(&1.requests)), &scoped_path/1) == [
             {"GET", "/1.0/storage-pools/default", "default"},
             {"GET", "/1.0/networks/incusbr0", "default"},
             {"GET", "/1.0/networks/incusbr0/state", "default"}
           ]

    Agent.update(world, &put_in(&1.pool["driver"], "dir"))
    assert {:error, :compose_unavailable} = Native.compose_guest_resources(base)

    Agent.update(world, fn state ->
      state
      |> put_in([:pool, "driver"], "zfs")
      |> put_in([:bridge_state, "addresses"], [
        %{"family" => "inet", "scope" => "global", "address" => "10.80.0.2", "netmask" => "24"}
      ])
    end)

    assert {:error, :compose_unavailable} = Native.compose_guest_resources(base)
    assert Agent.get(world, & &1.writes) == []
  end

  test "enable preserves owner settings and reconciles a lost project write once",
       %{base: base, world: world} do
    assert {:error, :compose_unavailable} = Native.compose_project(base, :observe)
    assert Agent.get(world, & &1.writes) == []
    Agent.update(world, &%{&1 | update: :lost})

    assert :ok = Native.compose_project(base, :enable)

    assert [%{body: body, headers: %{"if-match" => @etag}} = write] =
             Agent.get(world, & &1.writes)

    assert scoped_path(write) == {"PUT", "/1.0/projects/macus-containers", nil}
    assert body["description"] == @project_data["description"]

    assert %{
             @marker => "true",
             "restricted" => "true",
             "restricted.containers.privilege" => "isolated",
             "restricted.devices.nic" => "managed",
             "restricted.devices.disk" => "managed",
             "restricted.devices.proxy" => "allow",
             "features.storage.volumes" => "true",
             "user.keep" => "keep this setting",
             @access => "existing-bridge,incusbr0"
           } = body["config"]

    assert Enum.any?(Agent.get(world, & &1.requests), fn request ->
             request.path == "/1.0/instances" and
               URI.decode_query(request.qs) == %{"project" => @project}
           end)

    Agent.update(world, &%{&1 | instances: ["/1.0/instances/workload"]})
    assert :ok = Native.compose_project(base, :observe)
    assert :ok = Native.compose_project(base, :enable)
    assert Agent.get(world, & &1.writes) == [write]
  end

  test "only a rejected ETag retries and recomputes the full body from the new project",
       %{base: base, world: world} do
    Agent.update(world, &%{&1 | update: :precondition})
    assert :ok = Native.compose_project(base, :enable)

    assert [
             %{headers: %{"if-match" => @fresh_etag}, body: second},
             %{headers: %{"if-match" => @etag}, body: first}
           ] = Agent.get(world, & &1.writes)

    assert first["config"]["user.keep"] == "keep this setting"
    assert second["config"]["user.keep"] == "owner changed this concurrently"
    assert second["config"][@access] == "concurrent-bridge,incusbr0"
  end

  test "enable confirms the isolated profile before applying the isolated project policy",
       %{base: base, world: world} do
    Agent.update(world, fn state ->
      profile = Map.update!(state.profile, "config", &Map.delete(&1, @isolated_idmap))
      %{state | profile: profile, profiles: [profile], profile_update: :lost}
    end)

    assert {:error, :compose_unavailable} = Native.compose_project(base, :observe)
    assert Agent.get(world, &{&1.writes, &1.profile_writes}) == {[], []}
    assert :ok = Native.compose_project(base, :enable)

    state = Agent.get(world, & &1)
    assert [%{headers: %{"if-match" => @profile_etag}, body: body}] = state.profile_writes
    assert body == Map.delete(@profile, "name")

    assert Enum.map(Enum.reverse(state.mutations), &scoped_path/1) == [
             {"PUT", "/1.0/profiles/default", @project},
             {"PUT", "/1.0/projects/macus-containers", nil}
           ]

    assert :ok = Native.compose_project(base, :observe)

    # A previously marked project still refuses selection if its default
    # profile changes and an existing instance makes a repair ambiguous.
    Agent.update(world, fn state ->
      profile = Map.update!(state.profile, "config", &Map.delete(&1, @isolated_idmap))
      %{state | profile: profile, profiles: [profile], instances: ["/1.0/instances/existing"]}
    end)

    assert {:error, :compose_unavailable} = Native.compose_project(base, :observe)
    assert {:error, :compose_unavailable} = Native.compose_project(base, :enable)
    assert Agent.get(world, & &1.mutations) == state.mutations
  end

  test "profile readback must confirm an uncertain update before the project can change",
       %{base: base, world: world} do
    Agent.update(world, fn state ->
      profile = Map.update!(state.profile, "config", &Map.delete(&1, @isolated_idmap))
      %{state | profile: profile, profiles: [profile], profile_update: :unconfirmed}
    end)

    assert {:error, :compose_unavailable} = Native.compose_project(base, :enable)
    assert Agent.get(world, & &1.writes) == []
    assert [_] = Agent.get(world, & &1.profile_writes)
  end

  test "incompatible inventory, restrictions or ownership prevent project mutation",
       %{base: base, world: world} do
    for edited <- [
          %{world() | instances: ["/1.0/instances/existing-vm"]},
          %{world() | profiles: [@profile, %{"name" => "extra"}]},
          put_in(world(), [:profile, "config"], %{"security.privileged" => "true"}),
          put_in(world(), [:profile, "config", @isolated_idmap], "false"),
          %{
            world()
            | profile: update_in(@profile["config"], &Map.delete(&1, @isolated_idmap)),
              profile_etag: "*"
          },
          put_in(world(), [:project, "config", "restricted.containers.privilege"], "allow"),
          put_in(world(), [:project, "config", "restricted.storage-pools.access"], "different"),
          put_in(world(), [:project, "config", "user.macus.docker.native"], "false"),
          %{world() | etag: "*"}
        ] do
      Agent.update(world, fn _ -> edited end)
      assert {:error, :compose_unavailable} = Native.compose_project(base, :enable)
      assert Agent.get(world, & &1.mutations) == []
    end
  end

  defp world do
    %{
      project: @project_data,
      etag: @etag,
      profile: @profile,
      profile_etag: @profile_etag,
      profiles: [@profile],
      profile_update: :ok,
      profile_writes: [],
      instances: [],
      pool: %{"name" => "default", "driver" => "zfs", "status" => "Created"},
      bridge: %{
        "name" => "incusbr0",
        "type" => "bridge",
        "managed" => true,
        "config" => %{"ipv4.address" => "10.80.0.1/24"}
      },
      bridge_state: %{
        "state" => "up",
        "addresses" => [
          %{"family" => "inet", "scope" => "global", "address" => "10.80.0.1", "netmask" => "24"}
        ]
      },
      requests: [],
      writes: [],
      mutations: [],
      update: :ok
    }
  end

  defp respond(_world, %{path: "/1.0"}), do: nil

  defp respond(world, request) do
    Agent.get_and_update(world, fn state ->
      answer(scoped_path(request), request, %{state | requests: [request | state.requests]})
    end)
  end

  defp scoped_path(request) do
    project = URI.decode_query(request.qs)["project"]
    {request.method, request.path, project}
  end

  defp answer({"GET", "/1.0/projects/macus-containers", nil}, _, state),
    do: {{:sync, 200, state.project, %{"etag" => state.etag}}, state}

  defp answer({"GET", "/1.0/storage-pools/default", "default"}, _, state),
    do: {{:sync, state.pool}, state}

  defp answer({"GET", "/1.0/networks/incusbr0", "default"}, _, state),
    do: {{:sync, state.bridge}, state}

  defp answer({"GET", "/1.0/networks/incusbr0/state", "default"}, _, state),
    do: {{:sync, state.bridge_state}, state}

  defp answer({"GET", "/1.0/profiles/default", @project}, _, state),
    do: {{:sync, 200, state.profile, %{"etag" => state.profile_etag}}, state}

  defp answer({"GET", "/1.0/profiles", @project}, _, state),
    do: {{:sync, state.profiles}, state}

  defp answer({"GET", "/1.0/instances", @project}, _, state),
    do: {{:sync, state.instances}, state}

  defp answer({"PUT", "/1.0/projects/macus-containers", nil}, request, state) do
    request = %{request | body: Jason.decode!(request.body)}

    update(request, %{
      state
      | writes: [request | state.writes],
        mutations: [request | state.mutations]
    })
  end

  defp answer({"PUT", "/1.0/profiles/default", @project}, request, state) do
    request = %{request | body: Jason.decode!(request.body)}

    state = %{
      state
      | profile_writes: [request | state.profile_writes],
        mutations: [request | state.mutations]
    }

    case request.headers["if-match"] do
      etag when etag == state.profile_etag ->
        update_profile(request.body, state)

      _ ->
        {{:error, 412, "profile If-Match required"}, state}
    end
  end

  defp answer(_, _, state), do: {{:error, 404, "unexpected fixture request"}, state}

  defp update_profile(_body, %{profile_update: :unconfirmed} = state),
    do: {{:error, 500, "reply lost"}, state}

  defp update_profile(body, state) do
    response =
      if state.profile_update == :lost, do: {:error, 500, "reply lost"}, else: {:sync, %{}}

    profile = Map.merge(state.profile, body)

    {response,
     %{state | profile: profile, profiles: [profile], profile_etag: @fresh_profile_etag}}
  end

  defp update(%{headers: %{"if-match" => etag}}, %{etag: etag, update: :precondition} = state) do
    state =
      state
      |> put_in([:project, "config", "user.keep"], "owner changed this concurrently")
      |> put_in([:project, "config", @access], "concurrent-bridge")
      |> Map.merge(%{etag: @fresh_etag, update: :ok})

    {{:error, 412, "fixture project changed"}, state}
  end

  defp update(%{headers: %{"if-match" => etag}, body: body}, %{etag: etag} = state) do
    response = if state.update == :lost, do: {:error, 500, "reply lost"}, else: {:sync, %{}}
    {response, %{state | project: Map.merge(state.project, body), etag: @fresh_etag, update: :ok}}
  end

  defp update(_, state), do: {{:error, 412, "If-Match required"}, state}
end
