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
  """

  alias Macus.{Configuration, PrivatePath}

  @file_name "docker.json"
  @max_bytes 65_536

  @type t :: %{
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
             {:ok, document} <- Jason.decode(bytes),
             {:ok, record} <- parse(document) do
          {:ok, record}
        else
          _ -> {:error, :invalid}
        end
    end
  end

  defp parse(
         %{
           "schema_version" => 1,
           "enabled" => enabled,
           "project" => project,
           "instance" => instance
         } = document
       )
       when is_boolean(enabled) and is_binary(project) and is_binary(instance) do
    catalog_id = Map.get(document, "catalog_id")
    fingerprint = Map.get(document, "fingerprint")

    if (is_nil(catalog_id) or is_binary(catalog_id)) and
         (is_nil(fingerprint) or is_binary(fingerprint)) do
      {:ok,
       %{
         enabled: enabled,
         project: project,
         instance: instance,
         catalog_id: catalog_id,
         fingerprint: fingerprint
       }}
    else
      :error
    end
  end

  defp parse(_document), do: :error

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

    with :ok <- PrivatePath.private_dir(Configuration.gateway_dir(state), uid) do
      PrivatePath.replace(path(state), Jason.encode_to_iodata!(document) ++ ["\n"])
    else
      _ -> {:error, :unwritable}
    end
  end
end
