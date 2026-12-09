defmodule Macus.TestSupport.ComposeGuest do
  @moduledoc false
  use Supervisor

  alias Macus.Docker.{Engine, Native, Readiness}
  alias Macus.{Build, NativeInit, Release}
  alias Macus.TestSupport.IncusBackend
  alias Opsmaru.Containers.Native.Images

  @workload "macus-containers"
  @pool "/1.0/storage-pools/default"
  @project "/1.0/projects/" <> @workload
  @etag ~s("compose-guest")
  @instance_operation "compose-instance-create"
  @exec_operation IncusBackend.exec_ok()
  @image_id "sha256:" <> String.duplicate("ab", 32)
  @image_fingerprint String.duplicate("cd", 32)
  @handoff_dir "/var/lib/opsmaru-containers/handoff/" <>
                 String.duplicate("ab", 32) <> ".fixture00001"
  @handoff_parts %{
    "metadata.tar" => "fixture OCI metadata",
    "rootfs.tar.gz" => "fixture OCI rootfs"
  }
  @import_operation "fixture-image-import"
  @handoff_exec_operations ~w(fixture-tools fixture-workspace fixture-convert fixture-cleanup)
  @bridge %{
    "name" => "incusbr0",
    "type" => "bridge",
    "managed" => true,
    "config" => %{"ipv4.address" => "10.80.0.1/24"}
  }
  @profile %{
    "name" => "default",
    "description" => "",
    "config" => %{"security.idmap.isolated" => "true"},
    "devices" => %{
      "root" => %{"type" => "disk", "path" => "/", "pool" => "default"},
      "eth0" => %{"type" => "nic", "network" => "incusbr0"}
    }
  }

  def extensions do
    ~w(certificate_update directory_manipulation instances instance_oci projects network network_acl network_state storage)
  end

  def state(cold_image? \\ false) do
    %{
      project: %{
        "name" => @workload,
        "description" => "",
        "config" => %{
          "features.images" => "true",
          "features.networks" => "false",
          "features.profiles" => "true",
          "features.storage.volumes" => "true",
          "user.macus.docker.native" => "true"
        }
      },
      networks: %{},
      acls: %{},
      containers: %{},
      volumes: %{},
      image_available?: not cold_image?
    }
  end

  def handoff_exec_outputs(delay) do
    for {operation, ms, stdout} <- [
          {"fixture-tools", 0, []},
          {"fixture-workspace", 0, [{:binary, @handoff_dir <> "\n"}]},
          {"fixture-convert", delay, []},
          {"fixture-cleanup", 0, []}
        ],
        {channel, output} <- [{"s1", stdout}, {"s2", []}],
        into: %{} do
      {{operation, channel}, {ms, output ++ [{:text, ""}]}}
    end
  end

  def docker_responses do
    %{
      {"GET", "/v1.57/containers/json?all=1"} => {200, []},
      {"GET", "/v1.57/networks"} => {200, []},
      {"GET", "/v1.57/volumes"} => {200, %{"Volumes" => [], "Warnings" => []}},
      {"GET", "/v1.57/images/busybox/json"} =>
        {200,
         %{
           "Id" => @image_id,
           "Architecture" => "arm64",
           "Config" => %{"Cmd" => ["true"], "Env" => []}
         }}
    }
  end

  # Reuse the release builder so the enrollment path verifies actual bytes.
  # This path is confined to the test directory and the ELF never executes.
  def shim!(root) do
    release = %{path: Path.join(root, "compose-release")}
    lib = Path.join(release.path, "lib")
    %{version: version} = Build.locked(:opsmaru_containers)
    File.mkdir_p!(Path.join(lib, "macus-fixture"))

    File.ln_s!(
      to_string(:code.lib_dir(:opsmaru_containers)),
      Path.join(lib, "opsmaru_containers-#{version}")
    )

    ^release = Release.bundle_native_init(release)
    Path.join([lib, "macus-fixture", "priv", NativeInit.relative_path()])
  end

  # Give the normal supervisor children a fixture-built shim while leaving
  # the application priv directory and the installed package untouched.
  def start_link({gateway, shim}) do
    supervisor = Macus.Docker.Supervisor
    Supervisor.start_link(__MODULE__, {gateway, shim}, name: supervisor)
  end

  @impl true
  def init({gateway, shim}) do
    {:ok, {flags, children}} = Macus.Docker.Supervisor.init(gateway)
    %{start: {Engine, :start_link, [opts]}} = Enum.find(children, &(&1.id == Engine))
    config = Keyword.fetch!(opts, :config)
    template = %Opsmaru.Containers.Native.Target{} = Native.prepare(config, shim)
    config = Map.put(config, :native_template, template)

    children =
      Enum.map(children, fn
        %{id: Engine} = child ->
          %{child | start: {Engine, :start_link, [Keyword.put(opts, :config, config)]}}

        %{id: Readiness, start: {Readiness, :start_link, [options]}} = child ->
          options = Keyword.put(options, :observe, fn -> Engine.observe(config) end)
          %{child | start: {Readiness, :start_link, [options]}}

        child ->
          child
      end)

    {:ok, {flags, children}}
  end

  def request(guest, %{method: method, path: path, qs: qs} = request) do
    project = URI.decode_query(qs) |> Map.get("project", "default")
    Agent.get_and_update(guest, &respond({method, path, project}, request, &1))
  end

  defp respond({"GET", @project, project}, _, world) when project in ["default", @workload],
    do: {resource(world.project), world}

  defp respond({"PUT", @project, "default"}, req, world) do
    update(req, world, fn body -> %{world | project: Map.merge(world.project, body)} end)
  end

  defp respond({"GET", "/1.0/profiles/default", @workload}, _, world),
    do: {resource(@profile), world}

  defp respond({"GET", "/1.0/profiles", @workload}, _, world), do: {{:sync, [@profile]}, world}

  defp respond({"GET", @pool, _}, _, world),
    do: {{:sync, %{"name" => "default", "driver" => "zfs", "status" => "Created"}}, world}

  defp respond({"GET", "/1.0/networks/incusbr0", "default"}, _, world),
    do: {resource(@bridge), world}

  defp respond({"GET", "/1.0/networks/incusbr0/state", "default"}, _, world) do
    {{:sync,
      %{
        "state" => "up",
        "addresses" => [
          %{"family" => "inet", "address" => "10.80.0.1", "netmask" => "24", "scope" => "global"}
        ]
      }}, world}
  end

  defp respond({"GET", "/1.0/instances", @workload}, _, world),
    do: {{:sync, Map.values(world.containers)}, world}

  defp respond({"GET", @pool <> "/volumes", @workload}, _, world),
    do: {{:sync, Map.values(world.volumes)}, world}

  defp respond({"GET", "/1.0/networks", "default"}, _, world),
    do: {{:sync, [@bridge | Map.values(world.networks)]}, world}

  defp respond({"GET", "/1.0/images", @workload}, _, %{image_available?: false} = world),
    do: {{:sync, []}, world}

  defp respond({"GET", "/1.0/images", @workload}, _, world),
    do:
      {{:sync,
        [
          %{
            "fingerprint" => @image_fingerprint,
            "properties" => Images.handoff_properties(@image_id)
          }
        ]}, world}

  defp respond({"GET", "/1.0/instances/engine/files", "macus-docker"}, req, world) do
    %{"path" => @handoff_dir <> "/" <> part} = URI.decode_query(req.qs)

    headers = %{
      "x-incus-type" => "file",
      "x-incus-mode" => "0644",
      "x-incus-uid" => "0",
      "x-incus-gid" => "0"
    }

    {{:binary, 200, headers, Map.fetch!(@handoff_parts, part)}, world}
  end

  defp respond({"POST", "/1.0/images", @workload}, req, %{image_available?: false} = world) do
    "multipart/form-data;" <> _ = req.headers["content-type"]
    true = Enum.all?(Map.values(@handoff_parts), &(:binary.match(req.body, &1) != :nomatch))

    {{:async, operation(@import_operation, "Running", 103, "task", %{})},
     %{world | image_available?: true}}
  end

  defp respond({"GET", "/1.0/operations/" <> operation, @workload}, _, world)
       when operation in [@import_operation, @import_operation <> "/wait"] do
    metadata = %{"fingerprint" => @image_fingerprint}
    {{:sync, operation(@import_operation, "Success", 200, "task", metadata)}, world}
  end

  defp respond({"POST", "/1.0/instances", @workload}, req, world) do
    {_, world} = create(world, :containers, req, %{"status" => "Stopped"})
    {{:async, operation(@instance_operation, "Running", 103, "task", %{})}, world}
  end

  defp respond({"GET", "/1.0/operations/" <> operation, @workload}, _, world)
       when operation in [@instance_operation, @instance_operation <> "/wait"],
       do: {{:sync, operation(@instance_operation, "Success", 200, "task", %{})}, world}

  defp respond({"POST", "/1.0/instances/engine/exec", "macus-docker"}, req, world) do
    %{"command" => command, "interactive" => false} =
      Jason.decode!(req.body)

    id = handoff_command(command)
    metadata = %{"fds" => %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}}
    {{:async, operation(id, "Running", 103, "websocket", metadata)}, world}
  end

  defp respond({"GET", "/1.0/operations/" <> operation, "macus-docker"}, _, world) do
    case String.replace_suffix(operation, "/wait", "") do
      id when id in [@exec_operation | @handoff_exec_operations] ->
        {{:sync, operation(id, "Success", 200, "websocket", %{"return" => 0})}, world}

      _ ->
        {nil, world}
    end
  end

  defp respond({"POST", @pool <> "/volumes/custom", @workload}, req, world),
    do: create(world, :volumes, req, %{"project" => @workload, "used_by" => []})

  defp respond({"POST", "/1.0/networks", "default"}, req, world),
    do:
      create(world, :networks, req, %{"status" => "Created", "managed" => true, "used_by" => []})

  defp respond({"POST", "/1.0/network-acls", "default"}, req, world),
    do: create(world, :acls, req, %{})

  defp respond({"PUT", "/1.0/networks/" <> name, "default"}, req, world) do
    update(req, world, fn body -> update_in(world.networks[name], &Map.merge(&1, body)) end)
  end

  defp respond({"GET", "/1.0/networks/" <> name, "default"}, _, world),
    do: {resource(world.networks[name]), world}

  defp respond({"GET", "/1.0/network-acls/" <> name, "default"}, _, world),
    do: {resource(world.acls[name]), world}

  defp respond({"GET", @pool <> "/volumes/custom/" <> name, @workload}, _, world),
    do: {resource(world.volumes[name]), world}

  defp respond({method, "/1.0/instances/oc-" <> rest, @workload}, _, world) do
    case String.split(rest, "/", parts: 2) do
      [id, "files"] when is_map_key(world.containers, "oc-" <> id) and method == "HEAD" ->
        {missing(), world}

      [id, "files"] when is_map_key(world.containers, "oc-" <> id) and method == "POST" ->
        {{:sync, %{}}, world}

      _ ->
        {nil, world}
    end
  end

  defp respond(_, _, world), do: {nil, world}

  defp handoff_command(["sh", "-c", "quiet fixture"]), do: @exec_operation
  defp handoff_command(["sh", "-c", _]), do: "fixture-tools"
  defp handoff_command(["sh", "-c", _, "handoff-workspace", _, _]), do: "fixture-workspace"

  defp handoff_command(["sh", "-c", _, "handoff", @image_id, "aarch64", @handoff_dir, _]),
    do: "fixture-convert"

  defp handoff_command(["rm", "-rf", @handoff_dir]), do: "fixture-cleanup"

  defp create(world, key, req, generated) do
    %{"name" => name} = body = Jason.decode!(req.body)
    body = allocate_bridge_address(body, key, world)
    {{:sync, %{}}, put_in(world[key][name], Map.merge(body, generated))}
  end

  defp allocate_bridge_address(
         %{"config" => %{"ipv4.address" => "auto"}} = body,
         :networks,
         world
       ) do
    put_in(body["config"]["ipv4.address"], "10.82.#{map_size(world.networks)}.1/24")
  end

  defp allocate_bridge_address(body, _key, _world), do: body

  defp update(%{headers: %{"if-match" => @etag}, body: body}, _world, fun),
    do: {{:sync, %{}}, fun.(Jason.decode!(body))}

  defp update(_, world, _), do: {{:error, 412, "stale fixture ETag"}, world}

  defp operation(id, status, code, class, metadata) do
    %{
      "id" => id,
      "class" => class,
      "status" => status,
      "status_code" => code,
      "resources" => %{},
      "metadata" => metadata,
      "err" => ""
    }
  end

  defp resource(nil), do: missing()
  defp resource(body), do: {:sync, 200, body, %{"etag" => @etag}}
  defp missing, do: {:error, 404, "not found"}
end
