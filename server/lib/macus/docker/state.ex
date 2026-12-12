defmodule Macus.Docker.State do
  @moduledoc """
  The Docker engine's state, kept in the server store
  (`Macus.Store.DockerEngine`):

      %{
        enabled: true,
        project: "macus-docker",
        instance: "engine",
        catalog_id: "docker-engine-29.10.0-1",
        fingerprint: "<the engine image fingerprint last ensured>"
      }

  Written by the engine lifecycle (`Macus.Docker.Engine`) after a
  successful ensure. `macus start` reads `enabled` through the control
  socket to decide whether to run its Docker stage. No record means Docker
  is not set up; a store that is not running is an error.
  The optional `compose_placements` map stores owner-local placement by
  exact Compose project name. `compose_default_native` records that setup
  qualified the installation for automatic native placement.
  The optional `forward_ports` boolean defaults to false when absent.

  `write/3` changes the record's fields and, because it is called only
  after a successful ensure, brings the governed engine state to `ready`
  (`absent` → `creating` → `ready`, `failed` → `creating` → `ready` or
  `stopped` → `ready`) as `system:macus`, all in one transaction.

  `parse/1` reads the former `server/docker.json` document, for the one-time
  import (`Macus.Store.Import`).
  """

  import Ecto.Query

  alias Jason.OrderedObject
  alias Macus.{Configuration, Repo, Store}
  alias Macus.Store.{Actor, DockerEngine, Governed}

  @file_name "docker.json"
  @key "engine"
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

  @doc "The former JSON record's path, imported once by `Macus.Store.Import`."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state), do: Path.join(Configuration.gateway_dir(state), @file_name)

  @doc "Reads the record: `{:ok, record}`, `{:ok, nil}` when absent, or `{:error, reason}`."
  @spec load(Configuration.t(), non_neg_integer()) ::
          {:ok, t() | nil} | {:error, :unsafe | :invalid}
  def load(%Configuration{} = state, _uid) do
    case Store.run(state, &engine/0) do
      nil -> {:ok, nil}
      %DockerEngine{current_state: "absent"} -> {:ok, nil}
      %DockerEngine{} = engine -> {:ok, to_record(engine)}
      {:error, _} -> {:error, :unsafe}
    end
  rescue
    _ -> {:error, :invalid}
  end

  @doc false
  def engine, do: Repo.one(from(e in DockerEngine, where: e.key == @key))

  @doc false
  def to_record(%DockerEngine{} = engine) do
    %{
      enabled: engine.enabled,
      project: engine.project,
      instance: engine.instance,
      catalog_id: engine.catalog_id,
      fingerprint: engine.fingerprint
    }
    |> put_optional(:compose_default_native, engine.compose_default_native)
    |> put_optional(:forward_ports, engine.forward_ports)
    |> put_optional(:compose_placements, placements(engine.compose_placements))
  end

  defp put_optional(record, _key, nil), do: record
  defp put_optional(record, key, value), do: Map.put(record, key, value)

  defp placements(nil), do: nil

  defp placements(map) do
    Map.new(map, fn
      {project, "native"} -> {project, :native}
      {project, "nested"} -> {project, :nested}
    end)
  end

  @doc """
  Reads a former `docker.json` document: `{:ok, record}` or `:error`.
  """
  @spec parse(binary()) :: {:ok, t()} | :error
  def parse(bytes) when is_binary(bytes) do
    with {:ok, document} <- Jason.decode(bytes, objects: :ordered_objects),
         {:ok, record} <- parse_document(document) do
      {:ok, record}
    else
      _ -> :error
    end
  end

  defp parse_document(%OrderedObject{values: fields}) do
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

  defp parse_document(_document), do: :error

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

  @doc """
  Replaces the record's fields and brings the engine to `ready` as
  `system:macus`, in one transaction. A malformed record changes nothing.
  """
  @spec write(Configuration.t(), non_neg_integer(), t()) :: :ok | {:error, :unwritable}
  def write(%Configuration{} = state, _uid, record) do
    with {:ok, attrs} <- attrs(record),
         {:ok, _engine} <- Store.run(state, fn -> save(attrs, "ready") end) do
      :ok
    else
      _ -> {:error, :unwritable}
    end
  rescue
    _ -> {:error, :unwritable}
  end

  @doc false
  # The record as the engine's ungoverned fields, or :error when malformed.
  def attrs(record) do
    document = %{}

    with true <-
           is_boolean(record.enabled) and is_binary(record.project) and is_binary(record.instance),
         true <- is_nil(record.catalog_id) or is_binary(record.catalog_id),
         true <- is_nil(record.fingerprint) or is_binary(record.fingerprint),
         {:ok, document} <- put_default(document, Map.fetch(record, :compose_default_native)),
         {:ok, document} <- put_placements(document, Map.fetch(record, :compose_placements)),
         {:ok, document} <- put_forwarding(document, Map.fetch(record, :forward_ports)),
         true <- byte_size(Jason.encode!(document)) <= @max_bytes do
      {:ok,
       %{
         enabled: record.enabled,
         project: record.project,
         instance: record.instance,
         catalog_id: record.catalog_id,
         fingerprint: record.fingerprint,
         compose_default_native: document["compose_default_native"],
         compose_placements: stringify(document["compose_placements"]),
         forward_ports: document["forward_ports"]
       }}
    else
      _ -> :error
    end
  end

  defp stringify(nil), do: nil
  defp stringify(placements), do: Map.new(placements, fn {k, v} -> {k, Atom.to_string(v)} end)

  @doc false
  # Upserts the engine's fields and walks it to `target` as the system
  # actor, in one transaction. Runs against the selected store repo.
  def save(attrs, target, opts \\ []) do
    Repo.transaction(fn ->
      with %Actor{} = system <- Actor.system() || {:error, :no_system_actor},
           {:ok, engine} <- upsert(attrs),
           {:ok, engine} <- walk(engine, system, target, opts) do
        engine
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp upsert(attrs) do
    case engine() do
      nil -> %DockerEngine{} |> DockerEngine.changeset(attrs) |> Repo.insert()
      engine -> engine |> DockerEngine.changeset(attrs) |> Repo.update()
    end
  end

  @paths %{
    {"absent", "ready"} => ["create", "finish"],
    {"creating", "ready"} => ["finish"],
    {"failed", "ready"} => ["retry", "finish"],
    {"stopped", "ready"} => ["start"],
    {"absent", "stopped"} => ["create", "finish", "stop"],
    {"ready", "stopped"} => ["stop"]
  }

  defp walk(%DockerEngine{current_state: target} = engine, _actor, target, _opts),
    do: {:ok, engine}

  defp walk(%DockerEngine{current_state: from} = engine, actor, target, opts) do
    @paths
    |> Map.get({from, target}, [])
    |> Enum.reduce_while({:ok, engine}, fn event, {:ok, engine} ->
      case Governed.transition(engine, actor, event, %{}, opts) do
        {:ok, engine} -> {:cont, {:ok, engine}}
        error -> {:halt, error}
      end
    end)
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
