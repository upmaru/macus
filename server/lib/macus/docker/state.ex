defmodule Macus.Docker.State do
  @moduledoc """
  `<state-dir>/server/docker.json`, owner-private and replaced atomically:

      {
        "schema_version": 1,
        "enabled": true,
        "project": "macus-docker",
        "instance": "engine",
        "catalog_id": "docker-engine-29.10.0-1",
        "fingerprint": "<the engine image fingerprint last ensured>"
      }

  Written by the engine lifecycle (`Macus.Docker.Engine`) after a
  successful ensure. `macus start` reads `enabled` to decide whether to run
  its Docker stage. A missing file means Docker is not set up; an unsafe or
  malformed one is an error, never rewritten from scratch by a read.
  The optional `compose_placements` object stores owner-local placement by
  exact Compose project name. `compose_default_native` records that setup
  qualified the installation for automatic native placement.
  The optional `forward_ports` boolean defaults to false when absent.
  """

  alias Jason.OrderedObject
  alias Macus.{Configuration, PrivatePath}

  @file_name "docker.json"
  @max_bytes 65_536

  @type placements :: %{optional(String.t()) => :native | :nested}

  @type t :: %{
          optional(:compose_default_native) => boolean(),
          optional(:compose_placements) => placements(),
          optional(:forward_ports) => boolean(),
          enabled: boolean(),
          project: String.t(),
          instance: String.t(),
          catalog_id: String.t() | nil,
          fingerprint: String.t() | nil
        }

  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state), do: Path.join(Configuration.gateway_dir(state), @file_name)

  @doc "Reads the record: `{:ok, record}`, `{:ok, nil}` when absent, or `{:error, reason}`."
  @spec load(Configuration.t(), non_neg_integer()) ::
          {:ok, t() | nil} | {:error, :unsafe | :invalid}
  def load(%Configuration{} = state, uid) do
    path = path(state)

    case PrivatePath.private_entry(path, uid, :regular) do
      {:error, :enoent} ->
        {:ok, nil}

      {:error, _} ->
        {:error, :unsafe}

      :ok ->
        with {:ok, %File.Stat{size: size}} when size <= @max_bytes <- File.stat(path),
             {:ok, bytes} <- File.read(path),
             {:ok, document} <- Jason.decode(bytes, objects: :ordered_objects),
             {:ok, record} <- parse(document) do
          {:ok, record}
        else
          _ -> {:error, :invalid}
        end
    end
  end

  defp parse(%OrderedObject{values: fields}) do
    with %{
           "schema_version" => 1,
           "enabled" => enabled,
           "project" => project,
           "instance" => instance
         } = document
         when is_boolean(enabled) and is_binary(project) and is_binary(instance) <-
           Map.new(fields),
         catalog_id when is_nil(catalog_id) or is_binary(catalog_id) <-
           Map.get(document, "catalog_id"),
         fingerprint when is_nil(fingerprint) or is_binary(fingerprint) <-
           Map.get(document, "fingerprint"),
         {:ok, record} <- read_placements(fields),
         {:ok, automatic} <- read_default(fields),
         {:ok, record} <- read_forwarding(fields, record) do
      {:ok,
       Map.merge(Map.merge(record, automatic), %{
         enabled: enabled,
         project: project,
         instance: instance,
         catalog_id: catalog_id,
         fingerprint: fingerprint
       })}
    else
      _ -> :error
    end
  end

  defp parse(_document), do: :error

  defp read_forwarding(fields, record) do
    case for({"forward_ports", value} <- fields, do: value) do
      [] -> {:ok, record}
      [value] when is_boolean(value) -> {:ok, Map.put(record, :forward_ports, value)}
      _ -> :error
    end
  end

  defp read_default(fields) do
    case for({"compose_default_native", value} <- fields, do: value) do
      [] -> {:ok, %{}}
      [value] when is_boolean(value) -> {:ok, %{compose_default_native: value}}
      _ -> :error
    end
  end

  # Read the ordered objects before converting them to maps, so a second
  # placement field or project key cannot override the first.
  defp read_placements(fields) do
    case for({"compose_placements", value} <- fields, do: value) do
      [] ->
        {:ok, %{}}

      [%OrderedObject{values: entries}] ->
        with {:ok, placements} <- Enum.reduce_while(entries, {:ok, %{}}, &decode_placement/2) do
          {:ok, %{compose_placements: placements}}
        end

      _ ->
        :error
    end
  end

  defp decode_placement({project, value}, {:ok, placements}) do
    with true <- valid_project?(project),
         false <- Map.has_key?(placements, project),
         {:ok, engine} <- placement_engine(value) do
      {:cont, {:ok, Map.put(placements, project, engine)}}
    else
      _ -> {:halt, :error}
    end
  end

  defp placement_engine("native"), do: {:ok, :native}
  defp placement_engine("nested"), do: {:ok, :nested}
  defp placement_engine(_), do: :error

  defp valid_project?(project) do
    is_binary(project) and String.valid?(project) and
      Regex.match?(~r/\A[a-z0-9][a-z0-9_-]*\z/, project)
  end

  @doc "Replaces the record atomically."
  @spec write(Configuration.t(), non_neg_integer(), t()) :: :ok | {:error, :unwritable}
  def write(%Configuration{} = state, uid, record) do
    document = %{
      "schema_version" => 1,
      "enabled" => record.enabled,
      "project" => record.project,
      "instance" => record.instance,
      "catalog_id" => record.catalog_id,
      "fingerprint" => record.fingerprint
    }

    with {:ok, document} <- put_default(document, Map.fetch(record, :compose_default_native)),
         {:ok, document} <- put_placements(document, Map.fetch(record, :compose_placements)),
         {:ok, document} <- put_forwarding(document, Map.fetch(record, :forward_ports)),
         {:ok, bytes} <- Jason.encode_to_iodata(document),
         data = [bytes, "\n"],
         true <- IO.iodata_length(data) <= @max_bytes,
         :ok <- PrivatePath.private_dir(Configuration.gateway_dir(state), uid) do
      PrivatePath.replace(path(state), data)
    else
      _ -> {:error, :unwritable}
    end
  end

  defp put_default(document, :error), do: {:ok, document}

  defp put_default(document, {:ok, value}) when is_boolean(value),
    do: {:ok, Map.put(document, "compose_default_native", value)}

  defp put_default(_, _), do: :error

  defp put_placements(document, :error), do: {:ok, document}

  defp put_placements(document, {:ok, placements})
       when is_map(placements) and not is_struct(placements) do
    if Enum.all?(placements, fn {project, engine} ->
         valid_project?(project) and engine in [:native, :nested]
       end) do
      {:ok, Map.put(document, "compose_placements", placements)}
    else
      :error
    end
  end

  defp put_placements(_document, _placements), do: :error

  defp put_forwarding(document, :error), do: {:ok, document}

  defp put_forwarding(document, {:ok, value}) when is_boolean(value),
    do: {:ok, Map.put(document, "forward_ports", value)}

  defp put_forwarding(_document, _value), do: :error
end
