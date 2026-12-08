defmodule Macus.Docker.ComposeInventoryTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.{Compose, Engine}
  alias Macus.TestSupport.{FakeEngine, HTTPFixture, IncusBackend}
  alias Opsmaru.Containers.Native.{Container, NetworkRegistry, Target, Volume}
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

  defp fixture(opts \\ []) do
    scope = Path.join(System.tmp_dir!(), "ci-#{System.unique_integer([:positive])}")
    File.mkdir!(scope)
    on_exit(fn -> File.rm_rf!(scope) end)

    nested =
      start_supervised!(
        {HTTPFixture,
         transport: :gen_tcp,
         path: Path.join(scope, "d.sock"),
         handler: &nested_reply(&1, Keyword.get(opts, :warnings, []))}
      )

    socket = Path.join(scope, "i.sock")
    bridges = Keyword.get_lazy(opts, :owned_bridges, fn -> [owned_bridge()] end)

    IncusBackend.start!(socket, self(),
      extensions: ~w(projects network storage),
      script: &incus_reply(&1, bridges)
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

  defp nested_reply(%{method: "GET", target: target}, warnings) do
    case target do
      "/v1.57/containers/json?all=1" ->
        docker_ok([%{"State" => "exited", "Labels" => %{@label => "old-docker"}}])

      "/v1.57/networks" ->
        docker_ok([%{"Name" => "bridge", "Labels" => nil}])

      "/v1.57/volumes" ->
        docker_ok(%{
          "Volumes" => [%{"Labels" => %{@label => "old-docker"}}],
          "Warnings" => warnings
        })

      _ ->
        %{status: 404, body: %{"message" => "unexpected fixture target"}}
    end
  end

  defp nested_reply(_, _), do: %{status: 405, body: %{"message" => "read-only fixture"}}
  defp docker_ok(body), do: %{status: 200, body: body}

  defp incus_reply(%{method: "GET", path: "/1.0"}, _), do: nil

  defp incus_reply(%{method: "GET", path: "/1.0/instances"}, _),
    do: {:sync, [native_instance()]}

  defp incus_reply(%{method: "GET", path: "/1.0/projects/" <> @project}, _) do
    {:sync,
     %{
       "name" => @project,
       "config" => %{
         "features.storage.volumes" => "true",
         "features.networks" => "false",
         "restricted" => "true",
         "restricted.devices.nic" => "managed",
         "restricted.networks.access" => "incusbr0," <> @bridge
       }
     }}
  end

  defp incus_reply(%{method: "GET", path: "/1.0/storage-pools/default/volumes"}, _) do
    {:ok, volume} = Volume.prepare("old-native-volume", %{@label => "old-native"})

    row =
      volume
      |> Volume.create_body()
      |> Map.merge(%{"project" => @project, "used_by" => []})

    {:sync, [row]}
  end

  defp incus_reply(%{method: "GET", path: "/1.0/networks"}, owned_bridges) do
    bridge = %{"name" => "incusbr0", "type" => "bridge", "managed" => true, "config" => %{}}
    {:sync, [bridge | owned_bridges]}
  end

  defp incus_reply(_, _), do: {:error, 404, "unexpected fixture request"}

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
      labels: %{@label => "old-native"},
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
        (@key <> "labels") => Jason.encode!(%{@label => "old-native"}),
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
