defmodule Macus.Ingress.Routes do
  @moduledoc false

  alias Jason.OrderedObject
  alias Macus.{Configuration, PrivatePath}

  @port 8444
  @limit 32_768
  @names ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+macus\.internal\z/
  @id ~r/\A[0-9a-f]{64}\z/

  def port, do: @port
  def limit, do: @limit

  def parse(bytes) when byte_size(bytes) <= @limit do
    with {:ok, %OrderedObject{values: fields}} <- Jason.decode(bytes, objects: :ordered_objects),
         [{"enabled", enabled}, {"routes", rows}] <- Enum.sort(fields),
         true <- is_boolean(enabled) and is_list(rows) and length(rows) <= 32,
         {:ok, routes} <- validate(rows) do
      {:ok, %{enabled: enabled, routes: routes}}
    else
      _ -> {:error, :invalid}
    end
  end

  def parse(_), do: {:error, :invalid}

  defp validate(rows) do
    routes = Enum.map(rows, &route/1)

    if Enum.all?(routes, &is_map/1) and
         length(Enum.uniq_by(routes, & &1.host)) == length(routes) do
      {:ok, Enum.sort_by(routes, & &1.host)}
    else
      {:error, :invalid}
    end
  end

  defp route(%OrderedObject{values: fields}) do
    case Enum.sort(fields) do
      [{"container_id", id}, {"host", host}, {"port", port}]
      when is_binary(id) and is_binary(host) and byte_size(host) <= 253 and port in 1..65_535 and
             port != @port ->
        if Regex.match?(@names, host) and Regex.match?(@id, id),
          do: %{host: host, container_id: id, port: port}

      _ ->
        nil
    end
  end

  defp route(_), do: nil

  def load(state, uid) do
    path = path(state)

    with :ok <- PrivatePath.private_dir(Configuration.gateway_dir(state), uid),
         :ok <- PrivatePath.private_entry(path, uid, :regular),
         {:ok, %File.Stat{size: size}} when size <= @limit <- File.stat(path),
         {:ok, bytes} <- File.read(path) do
      parse(bytes)
    else
      {:error, :enoent} -> {:ok, nil}
      _ -> {:error, :invalid}
    end
  end

  def save(state, uid, desired) do
    with {:ok, _} <- load(state, uid),
         :ok <- PrivatePath.private_dir(Configuration.gateway_dir(state), uid),
         {:ok, bytes} <- Jason.encode_to_iodata(desired) do
      PrivatePath.replace(path(state), [bytes, "\n"])
    end
  end

  defp path(state), do: Path.join(Configuration.gateway_dir(state), "ingress.json")

  def confirm(routes, %{ports: ports}) do
    Enum.split_with(routes, fn route ->
      case Map.get(ports, route.port) do
        [%{container_id: id}] -> id == route.container_id
        _ -> false
      end
    end)
  end

  def claims(routes, %{ports: ports}) do
    Enum.map(routes, fn route ->
      [claim] = Map.fetch!(ports, route.port)
      {route.host, claim}
    end)
  end

  def guest(routes), do: Enum.map(routes, &Map.take(&1, [:host, :port]))
end
