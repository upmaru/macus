defmodule Macus.Docker.Compose do
  @moduledoc false

  alias Jason.OrderedObject
  alias Opsmaru.Containers.Docker.EngineRequest

  alias Opsmaru.Containers.Native.{
    Container,
    NetworkCreate,
    NetworkRegistry,
    NetworkRemove,
    Networks
  }

  @label "com.docker.compose.project"
  @network_owner "user.opsmaru.containers.owner"
  @prefix ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/

  def prefix(body) when byte_size(body) <= 256 do
    case Jason.decode(body, objects: :ordered_objects) do
      {:ok, %OrderedObject{values: []}} ->
        {:ok, "macus"}

      {:ok, %OrderedObject{values: [{"prefix", prefix}]}} when is_binary(prefix) ->
        if Regex.match?(@prefix, prefix), do: {:ok, prefix}, else: {:error, :invalid_prefix}

      _ ->
        {:error, :invalid_prefix}
    end
  end

  def prefix(_), do: {:error, :invalid_prefix}

  def enrolled?(record) do
    record
    |> Map.get(:compose_placements, %{})
    |> Enum.any?(fn {_, engine} -> engine == :native end)
  end

  def reserve(record, snapshot, prefix, deadline) do
    name = prefix <> "-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    placements = Map.get(record, :compose_placements, %{})

    with {:ok, native} <- configured(snapshot.target.native),
         false <- Map.has_key?(placements, name),
         :ok <- nested_clear(snapshot, name, deadline),
         :ok <- native_clear(native, name, deadline) do
      {:ok, name, Map.put(record, :compose_placements, Map.put(placements, name, :native))}
    else
      true -> {:error, :project_in_use}
      {:error, _} = error -> error
    end
  end

  defp configured(
         %{network_registry: %{}, storage_pool: pool, host_gateway: gateway, events?: true} =
           native
       )
       when is_binary(pool) and is_binary(gateway),
       do: {:ok, native}

  defp configured(_), do: {:error, :compose_unavailable}

  defp nested_clear(snapshot, project, deadline) do
    api = snapshot.capabilities.maximum

    with {:ok, 200, containers} when is_list(containers) <-
           EngineRequest.json(snapshot, "GET", "/v#{api}/containers/json?all=1", nil, deadline),
         {:ok, 200, networks} when is_list(networks) <-
           EngineRequest.json(snapshot, "GET", "/v#{api}/networks", nil, deadline),
         {:ok, 200, %{"Volumes" => volumes} = response} when is_list(volumes) or is_nil(volumes) <-
           EngineRequest.json(snapshot, "GET", "/v#{api}/volumes", nil, deadline),
         true <- response["Warnings"] in [nil, []] do
      rows = containers ++ networks ++ (volumes || [])
      rows |> Enum.map(&nested_labels/1) |> labels_clear(project)
    else
      _ -> {:error, :inventory_unconfirmed}
    end
  end

  defp nested_labels(%{"Labels" => nil}), do: %{}
  defp nested_labels(%{"Labels" => %{} = labels}), do: labels
  defp nested_labels(_), do: :invalid

  defp native_clear(native, project, deadline) do
    with {:ok, instances} <- native.backend.list_instances(native.client, deadline),
         :ok <- instances |> Enum.map(&instance_labels/1) |> labels_clear(project),
         {:ok, volumes} <-
           native.backend.list_volumes(native.client, native.storage_pool, deadline),
         :ok <- volumes |> Enum.map(& &1.labels) |> labels_clear(project),
         :ok <- network_clear(native.network_registry, project, deadline) do
      :ok
    else
      {:error, :project_in_use} = error -> error
      _ -> {:error, :inventory_unconfirmed}
    end
  end

  defp instance_labels(%{"config" => config} = row) when is_map(config) do
    if config[Container.role_key()] == "container" do
      case Container.from_instance(row) do
        {:ok, %{labels: labels}} -> labels
        :ignore -> :invalid
      end
    else
      %{}
    end
  end

  defp instance_labels(_), do: :invalid

  defp network_clear(registry, project, deadline) do
    with {:ok, config} <- NetworkRegistry.workload(registry, deadline),
         {:ok, []} <- NetworkCreate.reference_claims(config),
         {:ok, []} <- NetworkRemove.reference_claims(config),
         {:ok, networks} <- registry.backend.list_networks(registry.client, deadline) do
      access = MapSet.new(NetworkRegistry.access(config))

      with :ok <- verify_access(networks, registry.project, access) do
        networks
        |> Enum.map(&network_labels(&1, registry.project, access))
        |> labels_clear(project)
      end
    else
      _ -> {:error, :inventory_unconfirmed}
    end
  end

  defp verify_access(networks, owner, access) do
    expected = for "ocn-" <> _ = bridge <- access, into: MapSet.new(), do: bridge

    verified =
      for row <- networks,
          %{bridge: bridge} <- [Networks.owned(row, owner)],
          into: MapSet.new(),
          do: bridge

    if MapSet.subset?(expected, verified), do: :ok, else: {:error, :inventory_unconfirmed}
  end

  defp network_labels(%{"config" => %{@network_owner => owner}} = network, owner, access) do
    with %{bridge: bridge, labels: labels} <- Networks.owned(network, owner),
         true <- MapSet.member?(access, bridge) do
      labels
    else
      _ -> :invalid
    end
  end

  defp network_labels(%{"config" => config}, _, _) when is_map(config), do: %{}
  defp network_labels(_, _, _), do: :invalid

  defp labels_clear(labels, project) do
    Enum.reduce_while(labels, :ok, fn
      %{@label => ^project}, :ok ->
        {:halt, {:error, :project_in_use}}

      %{} = valid, :ok ->
        if valid_labels?(valid), do: {:cont, :ok}, else: {:halt, {:error, :inventory_unconfirmed}}

      _, :ok ->
        {:halt, {:error, :inventory_unconfirmed}}
    end)
  end

  defp valid_labels?(labels),
    do: Enum.all?(labels, fn {key, value} -> is_binary(key) and is_binary(value) end)
end
