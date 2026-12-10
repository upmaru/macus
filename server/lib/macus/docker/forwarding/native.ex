defmodule Macus.Docker.Forwarding.Native do
  @moduledoc false

  alias Macus.Docker.Engine
  alias Macus.Docker.Forwarding.{Inventory, Relay}
  alias Opsmaru.Containers.Native, as: Containers
  alias Opsmaru.Containers.Transport.Stream

  @open_timeout 5_000
  @socket_options [
    :binary,
    packet: :raw,
    active: false,
    exit_on_close: false,
    buffer: 16_384,
    send_timeout: 30_000,
    send_timeout_close: true
  ]

  def snapshot(config) do
    deadline = now() + @open_timeout

    with {:ok, context} <- Engine.native_forwarding_context(config, deadline),
         :ok <- probe(context.socket, deadline),
         {:ok, inventory} <- inventory(context, deadline) do
      {:ok, context, inventory}
    end
  end

  defp probe(path, deadline) do
    with {:ok, socket} <- connect(path, deadline) do
      try do
        open(socket, 0, deadline)
      after
        :gen_tcp.close(socket)
      end
    end
  end

  def dial(context, %{port: port} = claim, deadline) do
    with :ok <- confirm(context, claim, deadline),
         {:ok, socket} <- connect(context.socket, deadline) do
      case open(socket, port, deadline) do
        :ok -> verify_open(socket, context, claim, deadline)
        {:error, reason} -> close(socket, reason)
      end
    end
  end

  defp verify_open(socket, context, claim, deadline) do
    case confirm(context, claim, deadline) do
      :ok -> {:ok, %Stream{adapter: Relay, handle: socket}}
      {:error, reason} -> close(socket, reason)
    end
  end

  defp connect(path, deadline) do
    case :gen_tcp.connect(
           {:local, String.to_charlist(path)},
           0,
           @socket_options,
           timeout(deadline)
         ) do
      {:ok, socket} -> {:ok, socket}
      {:error, _} -> {:error, :native_proxy_unavailable}
    end
  end

  defp open(socket, port, deadline) do
    with :ok <- :gen_tcp.send(socket, <<port::16>>),
         {:ok, <<0>>} <- :gen_tcp.recv(socket, 1, timeout(deadline)) do
      :ok
    else
      _ -> {:error, :native_proxy_unavailable}
    end
  end

  defp confirm(context, %{port: port} = claim, deadline) do
    with {:ok, inventory} <- inventory(context, deadline),
         [^claim] <- Map.get(inventory.ports, port) do
      :ok
    else
      _ -> {:error, :publication_changed}
    end
  end

  defp inventory(context, deadline) do
    with remaining when remaining > 0 <- timeout(deadline),
         {:ok, rows} <- Containers.published_ports(context.target, timeout: remaining) do
      parse(rows)
    else
      _ -> {:error, :native_inventory_unavailable}
    end
  end

  @doc false
  def parse(rows) when is_list(rows) do
    identities =
      Map.new(
        rows,
        &{&1.container_id, Map.take(&1, [:instance, :instance_uuid, :instance_generation])}
      )

    containers =
      for row <- rows, do: %{"Id" => row.container_id, "State" => "running", "Ports" => row.ports}

    with true <- map_size(identities) == length(rows),
         {:ok, inventory} <- Inventory.parse(containers) do
      tag = fn claim ->
        claim
        |> Map.merge(Map.fetch!(identities, claim.container_id))
        |> Map.put(:source, :native)
      end

      {:ok,
       %{
         ports: Map.new(inventory.ports, fn {port, claims} -> {port, Enum.map(claims, tag)} end),
         unsupported: Enum.map(inventory.unsupported, tag)
       }}
    else
      _ -> {:error, :native_inventory_unavailable}
    end
  end

  defp close(socket, reason) do
    :gen_tcp.close(socket)
    {:error, reason}
  end

  defp timeout(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
end
