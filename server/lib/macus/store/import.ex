defmodule Macus.Store.Import do
  @moduledoc """
  The one-time import of the JSON stores earlier releases kept in
  `STATE/server/`, run by `Macus.Store.Boot` on the first start with the
  store:

    * `bearer-tokens.json`: each token as a `Macus.Store.BearerToken`,
      `revoked` when it has a revocation time and `active` otherwise;
    * `trust-tokens.json`, with `trust-token-redemptions.json`: each token
      as a `Macus.Store.TrustToken`, `redeemed` (by the recorded
      certificate) when a redemption names it, else `revoked` or `issued`;
    * `docker.json`: the Docker engine, `ready` when enabled and `stopped`
      otherwise.

  Expiry is left to `Macus.Store.Expiry`, which records it as
  `system:macus`. Every record gets a creation event `import` by
  `system:macus`. Everything is imported in one transaction, which also
  records the `imported` fact in `store_info`; only after it commits is each
  file renamed to `<name>.imported`. Nothing is deleted.

  A file that is not a regular file of the owner without group or other
  access, or that does not parse, aborts the import before the transaction:
  every file stays in place and the server does not start. Once the import
  is recorded, a start that finds any of these files again refuses, so two
  sources never diverge.
  """

  import Bitwise

  alias Macus.{Configuration, PrivatePath, Repo}
  alias Macus.Store.{Actor, BearerToken, DockerEngine, Governed, TrustToken}

  @bearer "bearer-tokens.json"
  @trust "trust-tokens.json"
  @redemptions "trust-token-redemptions.json"
  @docker "docker.json"
  @files [@bearer, @trust, @redemptions, @docker]
  @max_bytes 8 * 1_048_576
  @marker "imported"
  @id ~r/\A[0-9a-f]{16}\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/

  @doc "The files the import reads, by name, in the state's gateway directory."
  @spec files() :: [String.t()]
  def files, do: @files

  @doc """
  Imports the state's JSON stores unless the import was recorded. Returns
  the imported counts, `{:error, {:import_malformed, path, reason}}` for a
  file it cannot import, or `{:error, {:import_unimported, path}}` when the
  import was recorded and a file is back.
  """
  @spec run(Configuration.t(), non_neg_integer(), DateTime.t()) ::
          {:ok, map()} | {:error, term()}
  def run(%Configuration{} = state, uid, now) do
    present = present(state)

    case {imported?(), present} do
      {true, []} -> {:ok, %{}}
      {true, [name | _]} -> {:error, {:import_unimported, path(state, name)}}
      {false, _} -> import(state, uid, present, now)
    end
  end

  defp imported? do
    Repo.query!("SELECT 1 FROM store_info WHERE key = ?", [@marker]).num_rows == 1
  end

  defp present(state) do
    Enum.filter(@files, fn name ->
      match?({:ok, _}, File.lstat(PrivatePath.system_alias(path(state, name))))
    end)
  end

  defp path(state, name), do: Path.join(Configuration.gateway_dir(state), name)

  defp import(state, uid, present, now) do
    with {:ok, documents} <- read_all(state, uid, present),
         :ok <- free_targets(state, present),
         {:ok, counts} <- store(documents, now),
         :ok <- rename(state, present) do
      {:ok, counts}
    end
  end

  defp read_all(state, uid, present) do
    Enum.reduce_while(present, {:ok, %{}}, fn name, {:ok, acc} ->
      path = path(state, name)

      case read(path, uid) |> then(&parse(name, &1)) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, name, value)}}
        {:error, reason} -> {:halt, {:error, {:import_malformed, path, reason}}}
      end
    end)
  end

  defp read(path, uid) do
    real = PrivatePath.system_alias(path)

    case File.lstat(real) do
      {:ok, %File.Stat{type: :regular, uid: ^uid, mode: mode, size: size}}
      when band(mode, 0o077) == 0 and size <= @max_bytes ->
        File.read(real)

      {:ok, %File.Stat{type: :regular, uid: ^uid, size: size}} when size > @max_bytes ->
        {:error, "larger than #{@max_bytes} bytes"}

      {:ok, %File.Stat{type: :regular, uid: ^uid, mode: mode}} ->
        {:error, "mode #{Integer.to_string(band(mode, 0o7777), 8)} gives group or other access"}

      {:ok, %File.Stat{type: :regular}} ->
        {:error, "not owned by the owner"}

      {:ok, %File.Stat{type: type}} ->
        {:error, "not a regular file (#{type})"}

      {:error, reason} ->
        {:error, :file.format_error(reason) |> to_string()}
    end
  end

  defp parse(_name, {:error, reason}), do: {:error, reason}

  defp parse(@docker, {:ok, bytes}) do
    with {:ok, record} <- Macus.Docker.State.parse(bytes),
         {:ok, attrs} <- Macus.Docker.State.attrs(record) do
      {:ok, attrs}
    else
      _ -> {:error, "not a Docker engine state record"}
    end
  end

  defp parse(name, {:ok, bytes}) do
    {collection, valid?} =
      case name do
        @bearer -> {"tokens", &bearer?/1}
        @trust -> {"tokens", &trust?/1}
        @redemptions -> {"redemptions", &redemption?/1}
      end

    with {:ok, %{"schema_version" => 1, ^collection => records}} when is_list(records) <-
           Jason.decode(bytes),
         true <- Enum.all?(records, valid?) || {:error, "a record is malformed"},
         ids = Enum.map(records, & &1["id"]),
         true <- length(Enum.uniq(ids)) == length(ids) || {:error, "a record ID repeats"} do
      {:ok, records}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "not a schema 1 document with a #{collection} list"}
    end
  end

  defp bearer?(
         %{"id" => id, "verifier" => verifier, "principal" => principal, "scopes" => scopes} =
           record
       ) do
    id?(id) and hex64?(verifier) and Macus.Auth.Token.principal?(principal) and
      is_list(scopes) and Enum.all?(scopes, &is_binary/1) and
      time?(record["created_at"]) and nullable_time?(record["expires_at"]) and
      nullable_time?(record["revoked_at"])
  end

  defp bearer?(_record), do: false

  defp trust?(%{"id" => id, "verifier" => verifier, "name" => name} = record) do
    id?(id) and hex64?(verifier) and Macus.Auth.Token.principal?(name) and
      time?(record["created_at"]) and time?(record["expires_at"]) and
      nullable_time?(record["revoked_at"]) and
      Map.get(record, "type", "client") == "client" and
      Map.get(record, "restricted", false) == false and Map.get(record, "projects", []) == [] and
      (is_nil(record["client_fingerprint"]) or hex64?(record["client_fingerprint"])) and
      trust_scope(record) != :error
  end

  defp trust?(_record), do: false

  # Without "scopes" a token enrolls an Incus client; otherwise exactly one
  # known scope, and a Docker token is bound.
  defp trust_scope(record) do
    case Map.fetch(record, "scopes") do
      :error -> "incus"
      {:ok, ["incus"]} -> "incus"
      {:ok, ["docker"]} -> if is_binary(record["client_fingerprint"]), do: "docker", else: :error
      _ -> :error
    end
  end

  defp redemption?(%{"id" => id, "redeemed_at" => at, "fingerprint" => fingerprint}),
    do: id?(id) and time?(at) and hex64?(fingerprint)

  defp redemption?(_record), do: false

  defp id?(value), do: is_binary(value) and Regex.match?(@id, value)
  defp hex64?(value), do: is_binary(value) and Regex.match?(@hex64, value)
  defp time?(value), do: match?({:ok, _}, time(value))
  defp nullable_time?(nil), do: true
  defp nullable_time?(value), do: time?(value)

  defp time(nil), do: {:ok, nil}

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, 0} -> {:ok, DateTime.truncate(at, :second)}
      _ -> :error
    end
  end

  defp time(_value), do: :error

  defp time!(value) do
    {:ok, at} = time(value)
    at
  end

  # A `.imported` file already in place would be replaced by the rename;
  # refuse before anything is written instead.
  defp free_targets(state, present) do
    case Enum.find(
           present,
           &File.exists?(PrivatePath.system_alias(path(state, &1)) <> ".imported")
         ) do
      nil -> :ok
      name -> {:error, {:import_malformed, path(state, name), "#{name}.imported already exists"}}
    end
  end

  defp store(documents, now) do
    Repo.transaction(fn ->
      system = Actor.system() || Repo.rollback(:no_system_actor)
      redemptions = Map.new(Map.get(documents, @redemptions, []), &{&1["id"], &1})

      counts = %{
        bearer_tokens: each(Map.get(documents, @bearer, []), &bearer(&1, system)),
        trust_tokens: each(Map.get(documents, @trust, []), &trust(&1, redemptions, system)),
        docker_engine: each(List.wrap(documents[@docker]), &docker(&1, system))
      }

      Repo.insert_all("store_info", [
        %{key: @marker, value: DateTime.to_iso8601(now), inserted_at: now, updated_at: now}
      ])

      counts
    end)
  end

  defp each(records, fun) do
    Enum.each(records, fn record ->
      case fun.(record) do
        {:ok, _event} -> :ok
        {:error, reason} -> Repo.rollback({:import_failed, reason})
      end
    end)

    length(records)
  end

  defp bearer(record, system) do
    revoked_at = time!(record["revoked_at"])

    with {:ok, token} <-
           %{
             token_id: record["id"],
             verifier: record["verifier"],
             principal: record["principal"],
             scopes: record["scopes"],
             created_at: time!(record["created_at"]),
             expires_at: time!(record["expires_at"]),
             revoked_at: revoked_at,
             current_state: if(revoked_at, do: "revoked", else: "active")
           }
           |> BearerToken.changeset()
           |> Repo.insert() do
      Governed.created(BearerToken.Event, token, system, "import")
    end
  end

  defp trust(record, redemptions, system) do
    redemption = redemptions[record["id"]]
    revoked_at = time!(record["revoked_at"])

    state =
      cond do
        redemption -> "redeemed"
        revoked_at -> "revoked"
        true -> "issued"
      end

    with {:ok, token} <-
           %{
             token_id: record["id"],
             verifier: record["verifier"],
             name: record["name"],
             scope: trust_scope(record),
             client_fingerprint: record["client_fingerprint"],
             created_at: time!(record["created_at"]),
             expires_at: time!(record["expires_at"]),
             revoked_at: revoked_at,
             redeemed_at: redemption && time!(redemption["redeemed_at"]),
             redeemed_by: redemption && redemption["fingerprint"],
             current_state: state
           }
           |> TrustToken.changeset()
           |> Repo.insert() do
      Governed.created(TrustToken.Event, token, system, "import")
    end
  end

  defp docker(attrs, system) do
    with {:ok, engine} <-
           %DockerEngine{key: "engine"}
           |> DockerEngine.changeset(attrs)
           |> Ecto.Changeset.put_change(
             :current_state,
             if(attrs.enabled, do: "ready", else: "stopped")
           )
           |> Repo.insert() do
      Governed.created(DockerEngine.Event, engine, system, "import")
    end
  end

  # After the commit. A rename that fails leaves that file un-imported, so
  # the next start refuses and names it.
  defp rename(state, present) do
    Enum.reduce_while(present, :ok, fn name, :ok ->
      real = PrivatePath.system_alias(path(state, name))

      case File.rename(real, real <> ".imported") do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:import_rename_failed, path(state, name), reason}}}
      end
    end)
  end

  @doc "A one-line explanation of an import failure."
  @spec describe(term()) :: String.t() | nil
  def describe({:import_malformed, path, reason}),
    do:
      "#{path} cannot be imported (#{reason}); every file was left in place and nothing was stored"

  def describe({:import_unimported, path}),
    do:
      "#{path} is back although its contents were imported into server/macus.db; move it aside (the imported copy is #{Path.basename(path)}.imported)"

  def describe({:import_rename_failed, path, reason}),
    do:
      "#{path} was imported but could not be renamed to #{Path.basename(path)}.imported (#{:file.format_error(reason)}); rename it by hand"

  def describe({:import_failed, reason}),
    do: "the import was rolled back, nothing was stored: #{inspect(reason)}"

  def describe(_reason), do: nil
end
