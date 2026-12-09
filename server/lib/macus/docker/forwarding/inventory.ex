defmodule Macus.Docker.Forwarding.Inventory do
  @moduledoc false

  @ipv4_bindings ["", "0.0.0.0", "127.0.0.1"]
  @container_id ~r/\A[0-9a-f]{64}\z/

  @doc """
  Computes claims from dockerd's running-container list. An exposed port has
  no public port. Reject malformed published data as an unconfirmed snapshot.
  """
  def parse(containers) when is_list(containers) do
    with {:ok, claims} <- reduce(containers, &container/2) do
      {supported, unsupported} = Enum.split_with(Enum.uniq(claims), &supported?/1)

      {:ok,
       %{
         ports: Enum.group_by(supported, & &1.port),
         unsupported: Enum.sort_by(unsupported, &sort_key/1)
       }}
    end
  end

  def parse(_), do: {:error, :invalid_inventory}

  defp container(%{"State" => state}, claims)
       when state in ~w(created exited removing dead restarting),
       do: {:ok, claims}

  defp container(%{"State" => state, "Id" => id, "Ports" => ports}, claims)
       when state in ["running", "paused"] and is_binary(id) and is_list(ports) do
    if Regex.match?(@container_id, id) do
      Enum.reduce_while(ports, {:ok, claims}, fn mapping, {:ok, acc} ->
        step(binding(mapping, id, acc))
      end)
    else
      {:error, :invalid_inventory}
    end
  end

  defp container(_, _), do: {:error, :invalid_inventory}

  defp binding(
         %{"PublicPort" => port, "PrivatePort" => private, "Type" => type} = mapping,
         id,
         acc
       )
       when port in 1..65_535 and private in 1..65_535 and is_binary(type) do
    address = Map.get(mapping, "IP", "")

    if is_binary(address) do
      {:ok,
       [
         %{
           container_id: id,
           port: port,
           container_port: private,
           protocol: type,
           engine_address: address
         }
         | acc
       ]}
    else
      {:error, :invalid_inventory}
    end
  end

  defp binding(%{"PrivatePort" => port, "Type" => type} = mapping, _, acc)
       when port in 1..65_535 and is_binary(type) and not is_map_key(mapping, "PublicPort"),
       do: {:ok, acc}

  defp binding(_, _, _), do: {:error, :invalid_inventory}

  defp reduce(items, reducer),
    do: Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} -> step(reducer.(item, acc)) end)

  defp step({:ok, _} = next), do: {:cont, next}
  defp step({:error, _} = error), do: {:halt, error}

  defp supported?(%{protocol: "tcp", engine_address: address}), do: address in @ipv4_bindings
  defp supported?(_), do: false

  defp sort_key(claim),
    do:
      {claim.port, claim.protocol, claim.engine_address, claim.container_id, claim.container_port}
end
