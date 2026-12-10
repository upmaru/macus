defmodule Macus.Docker.Native do
  @moduledoc false
  # The fixed workload project has its own profile and images. The bridge
  # and pool are the same ones the Macus guest preseed creates.
  require Logger

  alias Macus.Docker.Engine
  alias Opsmaru.Containers.Native.Target
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context, Error, Model, Operation, Response, Server}

  @project "macus-containers"
  @project_ref %{"name" => @project}
  @owner_key "user.macus.docker.native"
  @profile_ref %{"name" => "default"}
  @project_config %{
    "features.images" => "true",
    "features.profiles" => "true",
    "features.storage.volumes" => "true",
    "features.networks" => "false",
    @owner_key => "true"
  }
  @pool "default"
  @bridge "incusbr0"
  @pool_ref %{"name" => @pool}
  @bridge_ref %{"name" => @bridge}
  @root %{"type" => "disk", "path" => "/", "pool" => @pool}
  @nic %{"type" => "nic", "network" => @bridge}

  @compose_access "restricted.networks.access"
  @isolated_idmap "security.idmap.isolated"
  @compose_config %{
    "user.macus.docker.compose" => "true",
    "restricted" => "true",
    "restricted.containers.privilege" => "isolated",
    "restricted.devices.nic" => "managed",
    "restricted.devices.disk" => "managed",
    "restricted.devices.proxy" => "allow"
  }

  # Verify the installed shim once without probing Incus. The target's
  # discovery will be replaced with the live connection before it is used.
  def prepare(config, path) do
    {connection, context} = Engine.connection(config)
    client = %Incus{connection: connection, context: context, server: %Server{}}

    case path && Target.new(Incus.project(client, @project), %{"aarch64" => path}) do
      {:ok, target} ->
        target

      error ->
        Logger.info("Macus native Docker unavailable: #{inspect(error || :no_init_shim)}")
        nil
    end
  end

  def ensure(base, nil), do: without_shim(base)

  def ensure(base, %Target{} = template) do
    client = Incus.project(base, @project)

    with true <- Incus.has_extension?(base, "instance_oci"),
         :ok <- ensure_project(base),
         :ok <- ensure_profile(client) do
      {:ok, with_client(template, client)}
    else
      false ->
        {:ok, nil}

      {:error, :project_foreign} ->
        Logger.warning(
          "Macus native Docker unavailable: project #{@project} is not owned by Macus"
        )

        {:ok, nil}

      error ->
        Logger.warning("Macus native Docker setup unavailable: #{inspect(error)}")
        {:error, :native_engine_not_ready}
    end
  end

  def observe(base, nil), do: without_shim(base)

  def observe(base, %Target{} = template) do
    client = Incus.project(base, @project)

    with true <- Incus.has_extension?(base, "instance_oci"),
         :ok <- project(base),
         {:ok, _profile, _etag, true} <- profile(client) do
      {:ok, with_client(template, client)}
    else
      false -> {:ok, nil}
      {:error, reason} when reason in [:project_missing, :project_foreign] -> {:ok, nil}
      # Never skip cross-engine checks when an owned project might already
      # hold native containers, even when its profile cannot be read.
      _ -> {:error, :native_engine_not_ready}
    end
  end

  # Only a verified native Compose target can reconcile the workload project.
  # The unqualified target remains usable for existing standalone routing.
  def compose(%Incus{} = base, %Target{} = native, [], mode) when mode in [:observe, :enable] do
    with true <- same_workload?(base, native.client),
         {:ok, shim} <- Target.shim(native, "aarch64"),
         true <- compose_shim?(shim),
         {:ok, gateway} <- compose_guest_resources(base),
         {:ok, target} <- compose_target(base, native, shim, gateway),
         :ok <- compose_project(base, mode) do
      {:ok, target}
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  def compose(_, _, _, _), do: {:error, :compose_unavailable}

  # Standalone port support uses the same restricted project policy as Compose.
  # A legacy project with workloads keeps its original capability until it
  # can be safely qualified by setup.
  def qualify_ports(%Incus{} = base, %Target{} = native, [], mode) do
    with true <- same_workload?(base, native.client),
         {:ok, shim} <- Target.shim(native, "aarch64"),
         true <- Target.mounts_supported?(shim),
         {:ok, _gateway} <- compose_guest_resources(base),
         registry = base |> Incus.project("default") |> clear_request_context(),
         options = [
           proxy_registry: registry,
           storage_pool: @pool,
           log: native.log,
           ports: native.ports
         ],
         {:ok, target} <- Target.new(native.client, %{"aarch64" => shim.path}, options),
         :ok <- compose_project(base, mode) do
      target
    else
      _ -> native
    end
  end

  def qualify_ports(_, native, _, _), do: native

  defp same_workload?(
         %Incus{
           connection: %Connection{
             owner: owner,
             transport: :unix,
             address: address,
             member: member
           },
           context: %Context{owner: owner, identity: identity}
         },
         %Incus{
           connection: %Connection{
             project: @project,
             owner: owner,
             transport: :unix,
             address: address,
             member: member
           },
           context: %Context{owner: owner, identity: identity}
         }
       )
       when not is_nil(owner) and not is_nil(identity),
       do: true

  defp same_workload?(_, _), do: false

  defp compose_shim?(%{sha256: digest} = shim) do
    Target.mounts_supported?(shim) and Target.attach_supported?(digest) and
      Target.generated_files?(shim) and Target.healthchecks?(shim) and
      Target.restart_policies?(shim)
  end

  defp compose_target(base, native, shim, gateway) do
    client = base |> Incus.project(@project) |> clear_request_context()
    registry = base |> Incus.project("default") |> clear_request_context()

    options =
      Enum.into(Map.take(native, [:log, :ports]),
        network_registry: registry,
        storage_pool: @pool,
        host_gateway: gateway,
        events: true
      )

    with {:ok, target} <- Target.new(client, %{"aarch64" => shim.path}, options),
         %{
           network_registry: %{client: ^registry, project: @project},
           storage_pool: @pool,
           host_gateway: ^gateway,
           events?: true,
           init: %{"aarch64" => ^shim}
         } <- target do
      {:ok, target}
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  @doc false
  def compose_guest_resources(base) do
    registry = Incus.project(base, "default")

    with true <- Enum.all?(~w(instance_oci network_acl), &Incus.has_extension?(registry, &1)),
         {:ok, %{"name" => @pool, "driver" => "zfs", "status" => "Created"}} <-
           resource_data(registry, "GetStoragePool", @pool_ref),
         {:ok, gateway, prefix} <- compose_bridge(registry),
         {:ok, %{"state" => "up", "addresses" => addresses}} when is_list(addresses) <-
           resource_data(registry, "GetNetworkState", @bridge_ref),
         true <- Enum.any?(addresses, &bridge_address?(&1, gateway, prefix)) do
      {:ok, gateway}
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp compose_bridge(registry) do
    with {:ok, %{"name" => @bridge, "type" => "bridge", "managed" => true, "config" => config}}
         when is_map(config) <- resource_data(registry, "GetNetwork", @bridge_ref),
         true <-
           config["bridge.driver"] in [nil, "", "native"] and
             config["bridge.external_interfaces"] in [nil, ""],
         cidr when is_binary(cidr) <- config["ipv4.address"],
         [gateway, prefix] <- String.split(cidr, "/", parts: 2),
         {:ok, {first, _, _, _}} <- :inet.parse_strict_address(String.to_charlist(gateway)),
         true <- first in 1..223 and first != 127,
         {bits, ""} when bits in 1..30 <- Integer.parse(prefix) do
      {:ok, gateway, Integer.to_string(bits)}
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp resource_data(client, method, args) do
    case Incus.call(client, method, args) do
      {:ok, %Response{metadata: %Model{data: data}}} -> {:ok, data}
      _ -> {:error, :compose_unavailable}
    end
  end

  defp bridge_address?(
         %{"family" => "inet", "scope" => "global", "address" => ip, "netmask" => mask},
         ip,
         mask
       ),
       do: true

  defp bridge_address?(_, _, _), do: false

  # Kept separate from file/capability discovery so the scoped typed Incus
  # reconciliation can be verified with a scripted guest under the old pin.
  @doc false
  def compose_project(%Incus{} = base, mode) when mode in [:observe, :enable] do
    compose_project(base, Incus.project(base, @project), mode, 3)
  end

  defp compose_project(base, client, mode, tries) do
    with {:ok, model, project_etag} <- project_resource(base),
         {:ok, %Model{data: project}} <- Model.writable(model),
         {:ok, desired_config} <- compose_config(project["config"]),
         {:ok, body, profile_etag, true} <- profile(client),
         {:ok, desired_profile} <- compose_profile(body) do
      desired_project = %{project | "config" => desired_config}

      cond do
        desired_project == project and desired_profile == body ->
          :ok

        mode == :enable ->
          case reconcile_compose_project(
                 base,
                 client,
                 {project, desired_project, project_etag},
                 {body, desired_profile, profile_etag}
               ) do
            :retry when tries > 1 -> compose_project(base, client, mode, tries - 1)
            :retry -> {:error, :compose_unavailable}
            result -> result
          end

        true ->
          {:error, :compose_unavailable}
      end
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp compose_config(config) do
    with true <- config["restricted.containers.lowlevel"] in [nil, "", "block"],
         true <- config["restricted.containers.nesting"] in [nil, "", "block"],
         true <-
           config["restricted.containers.privilege"] in [nil, "", "unprivileged", "isolated"],
         {:ok, pools} <- names(config["restricted.storage-pools.access"]),
         true <- pools == [] or @pool in pools,
         {:ok, access} <- names(config[@compose_access]) do
      access =
        if @bridge in access,
          do: config[@compose_access],
          else: Enum.join(access ++ [@bridge], ",")

      {:ok, config |> Map.merge(@compose_config) |> Map.put(@compose_access, access)}
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp names(nil), do: {:ok, []}

  defp names(value) when is_binary(value) do
    {:ok, value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
  end

  defp names(_), do: {:error, :compose_unavailable}

  defp compose_profile(
         %{
           "config" => config,
           "devices" => %{"root" => root, "eth0" => nic} = devices
         } = body
       )
       when is_map(config) and is_map(root) and is_map(nic) and map_size(devices) == 2 do
    allowed_config? =
      Map.keys(config)
      |> Enum.all?(fn key ->
        key == @isolated_idmap or (is_binary(key) and String.starts_with?(key, "user."))
      end)

    if allowed_config? and config[@isolated_idmap] in [nil, "true"] and
         Map.drop(root, ["size"]) == @root and
         (is_nil(root["size"]) or is_binary(root["size"])) and
         Map.drop(nic, ["name"]) == @nic and nic["name"] in [nil, "", "eth0"] do
      {:ok, put_in(body["config"][@isolated_idmap], "true")}
    else
      {:error, :compose_unavailable}
    end
  end

  defp compose_profile(_), do: {:error, :compose_unavailable}

  defp reconcile_compose_project(
         base,
         client,
         {project, desired_project, project_etag},
         {body, desired_profile, profile_etag}
       ) do
    with true <- project == desired_project or compose_etag?(project_etag),
         true <- body == desired_profile or compose_etag?(profile_etag),
         :ok <- empty_compose_project(client, body),
         :ok <- reconcile_compose_profile(client, body, desired_profile, profile_etag) do
      if project == desired_project do
        verify_compose_write(base, desired_project)
      else
        update_compose(base, "UpdateProject", @project_ref, desired_project, project_etag, fn ->
          verify_compose_write(base, desired_project)
        end)
      end
    else
      :retry -> :retry
      _ -> {:error, :compose_unavailable}
    end
  end

  defp empty_compose_project(client, body) do
    params = %{"instance_type" => ""}

    with {:ok, %Response{metadata: []}} <- Incus.call(client, "GetInstanceNames", params),
         {:ok, %Response{metadata: [%Model{data: %{"name" => "default"} = profile}]}} <-
           Incus.call(client, "GetProfiles", %{}),
         true <- Map.take(profile, Map.keys(body)) == body do
      :ok
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp reconcile_compose_profile(_, body, body, _etag), do: :ok

  defp reconcile_compose_profile(client, _body, desired, etag) do
    update_compose(client, "UpdateProfile", @profile_ref, desired, etag, fn ->
      case profile(client) do
        {:ok, ^desired, _, true} -> :ok
        _ -> {:error, :compose_unavailable}
      end
    end)
  end

  defp update_compose(client, method, ref, body, etag, verify) do
    case Incus.call(client, method, ref, body: body, etag: etag) do
      {:error, %Error{http_status: 412}} -> :retry
      result -> observe_write(client, result, verify)
    end
  end

  defp compose_etag?(etag) when is_binary(etag),
    do: etag == String.trim(etag) and etag not in ["", "*"]

  defp compose_etag?(_), do: false

  defp verify_compose_write(base, body) do
    with {:ok, model, _} <- project_resource(base),
         {:ok, %Model{data: ^body}} <- Model.writable(model) do
      :ok
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  # A nested-only target would skip the native names. Check ownership even
  # when no native target can be constructed from the installed shim.
  defp without_shim(base) do
    case project(base) do
      {:error, reason} when reason in [:project_missing, :project_foreign] -> {:ok, nil}
      :ok -> {:error, :native_shim_unavailable}
      {:error, :project_not_configured} -> {:error, :native_shim_unavailable}
      _ -> {:error, :native_engine_not_ready}
    end
  end

  defp with_client(template, client), do: %{template | client: clear_request_context(client)}

  defp clear_request_context(client),
    do: %{client | connection: %{client.connection | request_context: nil}}

  defp ensure_project(base) do
    case project(base) do
      {:error, :project_missing} ->
        result =
          Incus.call(base, "CreateProject", %{},
            body: %{
              "name" => @project,
              "description" => "Macus native Docker containers",
              "config" => @project_config
            }
          )

        observe_write(base, result, fn -> project(base) end)

      result ->
        result
    end
  end

  defp project(base) do
    with {:ok, _, _} <- project_resource(base), do: :ok
  end

  defp project_resource(base) do
    case Incus.call(base, "GetProject", @project_ref) do
      {:ok,
       %Response{
         metadata: %Model{data: %{"name" => @project, "config" => config}} = model,
         etag: etag
       }}
      when is_map(config) ->
        cond do
          config[@owner_key] != "true" ->
            {:error, :project_foreign}

          Map.take(config, Map.keys(@project_config)) != @project_config ->
            {:error, :project_not_configured}

          true ->
            {:ok, model, etag}
        end

      {:error, %Error{http_status: 404}} ->
        {:error, :project_missing}

      _ ->
        {:error, :project_unavailable}
    end
  end

  defp ensure_profile(client, attempts \\ 3) do
    case profile(client) do
      {:ok, _body, _etag, true} ->
        :ok

      {:ok, body, etag, false} when is_binary(etag) and etag != "" ->
        case Incus.call(client, "UpdateProfile", @profile_ref, body: body, etag: etag) do
          {:error, %Error{http_status: 412}} when attempts > 1 ->
            ensure_profile(client, attempts - 1)

          result ->
            observe_write(client, result, fn ->
              case profile(client) do
                {:ok, _body, _etag, true} -> :ok
                _ -> {:error, :profile_update_unconfirmed}
              end
            end)
        end

      {:ok, _body, _etag, false} ->
        {:error, :profile_missing_etag}

      {:error, _} = error ->
        error
    end
  end

  defp profile(client) do
    with {:ok, %Response{metadata: model, etag: etag}} <-
           Incus.call(client, "GetProfile", @profile_ref),
         {:ok, %Model{data: %{"devices" => devices} = body}} <- Model.writable(model),
         true <-
           is_map(devices) and compatible?(devices, "root", @root) and
             compatible?(devices, "eth0", @nic) do
      desired =
        devices
        |> Map.put_new("root", Map.put(@root, "size", "1GiB"))
        |> Map.put_new("eth0", @nic)

      {:ok, Map.put(body, "devices", desired), etag, desired == devices}
    else
      _ -> {:error, :profile_unavailable_or_conflicting}
    end
  end

  defp compatible?(devices, name, required) do
    case Map.fetch(devices, name) do
      :error -> true
      {:ok, device} when is_map(device) -> Map.take(device, Map.keys(required)) == required
      _ -> false
    end
  end

  # Converge by observing the exact resource, never repeating a write the
  # server may have applied. Only a rejected ETag above permits another write.
  defp observe_write(client, {:ok, %Response{type: "async"} = response}, observe) do
    with {:ok, operation} <- Operation.from_response(client, response) do
      Operation.wait(operation, timeout: 60_000)
    end

    observe.()
  end

  defp observe_write(_client, _result, observe), do: observe.()
end
