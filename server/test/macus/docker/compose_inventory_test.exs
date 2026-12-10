defmodule Macus.Docker.ComposeInventoryTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.{Compose, Engine}
  alias Macus.TestSupport.{FakeEngine, HTTPFixture, IncusBackend}

  alias Opsmaru.Containers.Native.{
    Container,
    NetworkCreate,
    NetworkRegistry,
    NetworkRemove,
    Target,
    Volume
  }

  alias Opsmaru.Containers.Transport.Stream
  alias Opsmaru.Incus

  @project "macus-containers"
  @label "com.docker.compose.project"
  @bridge "ocn-aaaaaaaaaa"
  @key "user.opsmaru.containers."
  @nested_paths [
    "/v1.57/containers/json?all=1",
    "/v1.57/networks",
    "/v1.57/volumes"
  ]

  test "reserves the returned exact project after both engines verify all six inventories" do
    %{snapshot: snapshot, nested: nested} = fixture()
    record = %{compose_placements: %{"existing" => :nested}, maximum: "1.57"}

    assert {:ok, project, updated} = Compose.reserve(record, snapshot, "team_2", deadline())
    assert project =~ ~r/\Ateam_2-[0-9a-f]{24}\z/
    assert updated == %{record | compose_placements: %{"existing" => :nested, project => :native}}

    assert_nested_reads(nested)
    assert_native_reads()
  end

  test "rejects an HTTP 200 volume inventory with partial Docker warnings" do
    %{snapshot: snapshot, nested: nested} =
      fixture(warnings: ["a Docker volume driver could not list its volumes"])

    assert {:error, :inventory_unconfirmed} = Compose.reserve(%{}, snapshot, "team", deadline())

    assert_nested_reads(nested)
    refute_received {:incus, _, _, _, _}
  end

  test "refuses a project allowlist with a missing native bridge" do
    %{snapshot: snapshot, nested: nested} = fixture(owned_bridges: [])

    assert {:error, :inventory_unconfirmed} = Compose.reserve(%{}, snapshot, "team", deadline())

    assert_nested_reads(nested)
    assert_native_reads()
  end

  test "refuses an allowlisted native bridge with malformed ownership metadata" do
    malformed = put_in(owned_bridge()["config"][@key <> "labels"], "[]")
    %{snapshot: snapshot, nested: nested} = fixture(owned_bridges: [malformed])

    assert {:error, :inventory_unconfirmed} = Compose.reserve(%{}, snapshot, "team", deadline())

    assert_nested_reads(nested)
    assert_native_reads()
  end

  test "classifies an unused exact name when only neighboring project names exist" do
    %{snapshot: snapshot, nested: nested} = fixture()

    assert :unused = Compose.classify(snapshot, "old", deadline())

    assert_nested_reads(nested)
    assert_native_reads()
  end

  test "classifies a project retained only by a nested volume" do
    %{snapshot: snapshot} = fixture(nested_containers: [])

    assert :nested = Compose.classify(snapshot, "old-docker", deadline())
  end

  test "classifies a native project retained only by a stopped container" do
    %{snapshot: snapshot} = fixture(native_volumes: [])

    assert :native = Compose.classify(snapshot, "old-native-container-project", deadline())
  end

  test "classifies a native project retained only by a volume" do
    %{snapshot: snapshot} = fixture(native_instances: [])

    assert :native = Compose.classify(snapshot, "old-native-volume-project", deadline())
  end

  test "classifies a native project retained only by an owned bridge" do
    %{snapshot: snapshot} = fixture(native_instances: [], native_volumes: [])

    assert :native = Compose.classify(snapshot, "old-native-bridge-project", deadline())
  end

  test "classifies a project with an owned bridge and a nested stopped container as mixed" do
    %{snapshot: snapshot} =
      fixture(
        nested_containers: [
          %{"State" => "exited", "Labels" => %{@label => "old-native-bridge-project"}}
        ]
      )

    assert :mixed = Compose.classify(snapshot, "old-native-bridge-project", deadline())
  end

  test "a confirmed nested match does not hide a malformed native container" do
    invalid = %{"name" => "invalid", "config" => %{Container.role_key() => "container"}}
    %{snapshot: snapshot} = fixture(native_instances: [invalid])

    assert :unconfirmed = Compose.classify(snapshot, "old-docker", deadline())
  end

  test "a matching row does not hide invalid labels in the same inventory" do
    %{snapshot: snapshot} =
      fixture(
        nested_containers: [
          %{"State" => "exited", "Labels" => %{@label => "old-docker"}},
          %{"State" => "exited", "Labels" => %{@label => 1}}
        ]
      )

    assert :unconfirmed = Compose.classify(snapshot, "old-docker", deadline())
  end

  test "unavailable qualification or an incomplete backend reply cannot prove absence" do
    %{snapshot: snapshot, nested: nested} = fixture(owned_bridges: [])
    unavailable = put_in(snapshot.target.native, nil)

    assert :unconfirmed = Compose.classify(unavailable, "old", deadline())
    assert HTTPFixture.requests(nested) == []
    assert :unconfirmed = Compose.classify(snapshot, "old", deadline())
  end

  test "pending bridge creation or cleanup makes placement unconfirmed" do
    id = String.duplicate("a", 64)
    name = "unrelated_default"
    hash = Base.encode16(:crypto.hash(:sha256, name), case: :lower)

    pending = %{
      (@key <> "network_pending." <> hash) =>
        Jason.encode!(%{
          "id" => id,
          "name" => name,
          "step" => "acl",
          "digest" => String.duplicate("1", 64),
          "created" => "2026-12-01T12:00:00Z"
        })
    }

    removal = %{
      (@key <> "network_removal." <> id) =>
        Jason.encode!(%{
          "id" => id,
          "name" => name,
          "step" => "acl",
          "bridge" => @bridge,
          "acl" => @bridge <> "-acl"
        })
    }

    assert {:ok, [%{name: ^name}]} = NetworkCreate.reference_claims(pending)
    assert {:ok, [%{name: ^name}]} = NetworkRemove.reference_claims(removal)

    for claims <- [pending, removal] do
      %{snapshot: snapshot} = fixture(project_config: claims)
      assert :unconfirmed = Compose.classify(snapshot, "new-project", deadline())
    end
  end

  defp fixture(opts \\ []) do
    scope = Path.join(System.tmp_dir!(), "ci-#{System.unique_integer([:positive])}")
    File.mkdir!(scope)
    on_exit(fn -> File.rm_rf!(scope) end)

    nested =
      start_supervised!(
        {HTTPFixture,
         transport: :gen_tcp, path: Path.join(scope, "d.sock"), handler: &nested_reply(&1, opts)},
        id: {HTTPFixture, scope}
      )

    socket = Path.join(scope, "i.sock")

    IncusBackend.start!(socket, self(),
      extensions: ~w(projects network storage),
      script: &incus_reply(&1, opts)
    )

    {connection, context} =
      Engine.connection(%{incus_socket: socket, owner_key: "compose-inventory-fixture"})

    assert {:ok, base} = Incus.connect(connection, context)
    assert_receive {:incus, "GET", "/1.0", _, _}

    workload = Incus.project(base, @project)
    assert {:ok, registry} = NetworkRegistry.new(Incus.project(base, "default"), workload)

    native = %Target{
      client: workload,
      init: %{},
      network_registry: registry,
      storage_pool: "default",
      host_gateway: "10.80.0.1",
      events?: true
    }

    snapshot = %{
      target: %{native: native},
      capabilities: %{maximum: "1.57"},
      dialer: {__MODULE__.DockerSocket, HTTPFixture.endpoint(nested).socket}
    }

    %{snapshot: snapshot, nested: nested}
  end

  defp nested_reply(%{method: "GET", target: target}, opts) do
    case target do
      "/v1.57/containers/json?all=1" ->
        docker_ok(
          Keyword.get(opts, :nested_containers, [
            %{"State" => "exited", "Labels" => %{@label => "old-docker"}}
          ])
        )

      "/v1.57/networks" ->
        docker_ok([%{"Name" => "bridge", "Labels" => nil}])

      "/v1.57/volumes" ->
        docker_ok(%{
          "Volumes" => [%{"Labels" => %{@label => "old-docker"}}],
          "Warnings" => Keyword.get(opts, :warnings, [])
        })

      _ ->
        %{status: 404, body: %{"message" => "unexpected fixture target"}}
    end
  end

  defp nested_reply(_, _), do: %{status: 405, body: %{"message" => "read-only fixture"}}
  defp docker_ok(body), do: %{status: 200, body: body}

  defp incus_reply(%{method: "GET", path: "/1.0"}, _), do: nil

  defp incus_reply(%{method: "GET", path: "/1.0/instances"}, opts),
    do: {:sync, Keyword.get_lazy(opts, :native_instances, fn -> [native_instance()] end)}

  defp incus_reply(%{method: "GET", path: "/1.0/projects/" <> @project}, opts) do
    config = %{
      "features.storage.volumes" => "true",
      "features.networks" => "false",
      "restricted" => "true",
      "restricted.devices.nic" => "managed",
      "restricted.networks.access" => "incusbr0," <> @bridge
    }

    {:sync,
     %{"name" => @project, "config" => Map.merge(config, Keyword.get(opts, :project_config, %{}))}}
  end

  defp incus_reply(%{method: "GET", path: "/1.0/storage-pools/default/volumes"}, opts) do
    {:sync, Keyword.get_lazy(opts, :native_volumes, fn -> [native_volume()] end)}
  end

  defp incus_reply(%{method: "GET", path: "/1.0/networks"}, opts) do
    bridge = %{"name" => "incusbr0", "type" => "bridge", "managed" => true, "config" => %{}}
    {:sync, [bridge | Keyword.get_lazy(opts, :owned_bridges, fn -> [owned_bridge()] end)]}
  end

  defp incus_reply(_, _), do: {:error, 404, "unexpected fixture request"}

  defp native_volume do
    {:ok, volume} = Volume.prepare("old-native-volume", %{@label => "old-native-volume-project"})

    volume
    |> Volume.create_body()
    |> Map.merge(%{"project" => @project, "used_by" => []})
  end

  defp native_instance do
    id = String.duplicate("b", 64)

    attributes = %{
      id: id,
      name: "old-native-container",
      created: ~U[2026-12-01 12:00:00Z],
      image_id: "sha256:" <> String.duplicate("c", 64),
      image_ref: "example:latest",
      init: String.duplicate("d", 64),
      autoremove: false,
      labels: %{@label => "old-native-container-project"},
      config: %{}
    }

    %{
      "name" => Container.instance_name(id),
      "type" => "container",
      "status" => "Stopped",
      "config" => Container.keys(attributes)
    }
  end

  defp owned_bridge do
    %{
      "name" => @bridge,
      "type" => "bridge",
      "managed" => true,
      "config" => %{
        (@key <> "role") => "network",
        (@key <> "phase") => "ready",
        (@key <> "owner") => @project,
        (@key <> "id") => String.duplicate("a", 64),
        (@key <> "name") => "old-native_default",
        (@key <> "created") => "2026-12-01T12:00:00Z",
        (@key <> "labels") => Jason.encode!(%{@label => "old-native-bridge-project"}),
        (@key <> "ipam") => ~s({"Driver":"default","Config":[]})
      }
    }
  end

  defp assert_nested_reads(fixture) do
    assert Enum.map(HTTPFixture.requests(fixture), &{&1.method, &1.target, &1.body}) ==
             Enum.map(@nested_paths, &{"GET", &1, ""})
  end

  defp assert_native_reads do
    for {path, expected_query} <- [
          {"/1.0/instances",
           %{"project" => @project, "recursion" => "1", "instance-type" => "container"}},
          {"/1.0/projects/" <> @project, %{"project" => @project}},
          {"/1.0/storage-pools/default/volumes", %{"project" => @project, "recursion" => "1"}},
          {"/1.0/projects/" <> @project, %{"project" => "default"}},
          {"/1.0/networks", %{"project" => "default", "recursion" => "1"}}
        ] do
      assert_receive {:incus, "GET", ^path, query, _}
      assert URI.decode_query(query) == expected_query
    end

    refute_received {:incus, _, _, _, _}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 5_000

  defmodule DockerSocket do
    @moduledoc false
    @behaviour Opsmaru.Containers.Transport

    @impl true
    def dial(_, path, deadline) do
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      with {:ok, socket} <-
             :gen_tcp.connect(
               {:local, String.to_charlist(path)},
               0,
               [:binary, active: false],
               timeout
             ) do
        {:ok, %Stream{adapter: FakeEngine.Dialer, handle: socket}}
      end
    end
  end
end
