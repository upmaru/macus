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
  `system:macus`. Everything is imported in one transaction, which records
  the `imported` fact and a receipt of the original filenames and their
  SHA-256 digests in `store_info`; only after it commits is each file moved
  to `<name>.imported` — an exclusive link onto the destination, which
  refuses an existing destination atomically, then the unlink of the source
  — and the receipt is marked complete. Nothing is deleted.

  A file that is not a regular file of the owner without group or other
  access, or that does not parse, aborts the import before the transaction:
  every file stays in place and the server does not start.

  A start that finds a pending receipt — a crash between the commit and the
  last move — resumes the moves before serving: every entry is verified
  against its recorded digest first, a file already renamed is accepted only
  while its digest matches and the original is absent, an interrupted move
  whose two names hold one inode is finished by unlinking the source alone,
  and cleanup is marked complete only after every destination matches.
  Refuse missing pairs, conflicts, unexpected or changed files, unreadable
  receipts and unmarked populated stores. A failure during cleanup can
  leave earlier moves in place. Restart resumes the pending receipt. Once the
  import is recorded and its cleanup complete, a start that finds any of
  these files again refuses, so two sources never diverge.

  A store the earlier release imported holds the `imported` marker without a
  receipt. Such a marker stays valid when no original file remains; when an
  original is present the start refuses and names it, because without a
  recorded digest the cleanup cannot safely resume. A receipt is never
  inferred and the import is never repeated.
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
  @receipt "import_receipt"
  @id ~r/\A[0-9a-f]{16}\z/
  @hex64 ~r/\A[0-9a-f]{64}\z/
  @record_tables ["bearer_tokens", "trust_tokens", "docker_engines", "setup_runs"]

  @doc "The files the import reads, by name, in the state's gateway directory."
  @spec files() :: [String.t()]
  def files, do: @files

  @doc """
  Imports the state's JSON stores unless the import was recorded, and
  resumes the renames of a pending receipt before anything else. Returns
  the imported counts, or the reason of a refusal: `{:import_malformed,
  path, reason}` for a file it cannot import, `{:import_unimported, path}`
  when the import is recorded and a legacy file is back, and the recovery
  refusals `describe/1` explains.
  """
  @spec run(Configuration.t(), non_neg_integer(), DateTime.t()) ::
          {:ok, map()} | {:error, term()}
  def run(%Configuration{} = state, uid, now) do
    present = present(state)

    with {:ok, facts} <- facts() do
      cond do
        facts.receipt && !facts.marker ->
          {:error, {:import_receipt_orphan}}

        pending?(facts.receipt) ->
          recover(state, uid, facts.receipt, present, now)

        facts.receipt ->
          # Cleanup is complete: the receipt names the files and their
          # renamed copies; a legacy file or an unnamed copy now refuses.
          receipted = MapSet.new(facts.receipt["entries"], & &1["file"])

          with :ok <- legacy_sources(state, present),
               :ok <- unexpected_destination(state, receipted) do
            {:ok, %{}}
          end

        facts.marker ->
          # The earlier release's marker: valid while no original file
          # remains; a receipt is never inferred for it.
          with :ok <- legacy_sources(state, present), do: {:ok, %{}}

        true ->
          case populated() do
            [] -> import(state, uid, present, now)
            tables -> {:error, {:import_unrecorded, tables}}
          end
      end
    end
  end

  defp pending?(%{"completed_at" => nil}), do: true
  defp pending?(_receipt), do: false

  # The import facts of the store: the marker and the receipt, both written
  # by the import transaction. A receipt the build cannot read is refused.
  defp facts do
    rows =
      Repo.query!("SELECT key, value FROM store_info WHERE key IN (?, ?)", [@marker, @receipt]).rows

    with {:ok, receipt} <- receipt(rows) do
      {:ok, %{marker: Enum.any?(rows, fn [key, _] -> key == @marker end), receipt: receipt}}
    end
  end

  defp receipt(rows) do
    case Enum.find_value(rows, fn [key, value] -> key == @receipt && value end) do
      nil ->
        {:ok, nil}

      value ->
        case parse_receipt(value) do
          {:ok, document} -> {:ok, document}
          {:error, reason} -> {:error, {:import_receipt_invalid, reason}}
        end
    end
  end

  defp parse_receipt(value) do
    with {:ok, %{"entries" => entries, "completed_at" => completed_at} = document}
         when map_size(document) == 2 and is_list(entries) <- Jason.decode(value),
         true <- Enum.all?(entries, &entry?/1),
         files = Enum.map(entries, & &1["file"]),
         true <- length(Enum.uniq(files)) == length(files) || {:error, "a receipt file repeats"},
         true <- valid_completed(completed_at) || {:error, "completed_at is not a time"} do
      {:ok, document}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "not a receipt document with entries and completed_at"}
    end
  end

  defp entry?(%{"file" => file, "sha256" => digest} = entry),
    do: map_size(entry) == 2 and file in @files and hex64?(digest)

  defp entry?(_entry), do: false

  defp valid_completed(nil), do: true
  defp valid_completed(value), do: time?(value)

  # The import is recorded: a file of the import now is new legacy input.
  defp legacy_sources(_state, []), do: :ok
  defp legacy_sources(state, [name | _]), do: {:error, {:import_unimported, path(state, name)}}

  # The record tables the import writes, plus the setup runs, so a store
  # that holds records without a marker or receipt is refused, not imported.
  defp populated do
    Enum.filter(@record_tables, fn table ->
      Repo.query!("SELECT 1 FROM #{table} LIMIT 1").num_rows == 1
    end)
  end

  defp present(state) do
    Enum.filter(@files, &named?(path(state, &1)))
  end

  defp path(state, name), do: Path.join(Configuration.gateway_dir(state), name)

  defp import(state, uid, present, now) do
    with {:ok, documents, digests} <- read_all(state, uid, present),
         :ok <- free_targets(state),
         {:ok, counts} <- store(documents, present, digests, now),
         {:ok, _} <- resume(state, uid, now) do
      {:ok, counts}
    end
  end

  # After the commit the committed receipt is the only source for the
  # renames: the same verified path a resumed import uses, so a crash
  # anywhere in the renames leaves exactly the state recovery handles.
  defp resume(state, uid, now) do
    with {:ok, %{receipt: receipt}} when not is_nil(receipt) <- facts() do
      recover(state, uid, receipt, present(state), now)
    else
      _ -> {:error, :receipt_missing}
    end
  end

  defp read_all(state, uid, present) do
    Enum.reduce_while(present, {:ok, %{}, %{}}, fn name, {:ok, documents, digests} ->
      path = path(state, name)

      with {:ok, bytes} <- read(path, uid),
           {:ok, value} <- parse(name, {:ok, bytes}) do
        {:cont, {:ok, Map.put(documents, name, value), Map.put(digests, name, sha256(bytes))}}
      else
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

  # A `.imported` file already in place would collide with the rename or
  # hold a copy the import never made; refuse before anything is written.
  defp free_targets(state) do
    case Enum.find(@files, &named?(path(state, &1) <> ".imported")) do
      nil -> :ok
      name -> {:error, {:import_malformed, path(state, name), "#{name}.imported already exists"}}
    end
  end

  defp store(documents, present, digests, now) do
    entries = Enum.map(present, &%{"file" => &1, "sha256" => Map.fetch!(digests, &1)})

    Repo.transaction(fn ->
      system = Actor.system() || Repo.rollback(:no_system_actor)
      redemptions = Map.new(Map.get(documents, @redemptions, []), &{&1["id"], &1})

      counts = %{
        bearer_tokens: each(Map.get(documents, @bearer, []), &bearer(&1, system)),
        trust_tokens: each(Map.get(documents, @trust, []), &trust(&1, redemptions, system)),
        docker_engine: each(List.wrap(documents[@docker]), &docker(&1, system))
      }

      case Repo.insert_all("store_info", [
             %{key: @marker, value: DateTime.to_iso8601(now), inserted_at: now, updated_at: now},
             %{key: @receipt, value: receipt_document(entries), inserted_at: now, updated_at: now}
           ]) do
        {2, _} -> counts
        other -> Repo.rollback({:import_facts_unsaved, other})
      end
    end)
  end

  defp receipt_document(entries),
    do: Jason.encode!(%{"entries" => entries, "completed_at" => nil})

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

  # After the commit. A move that fails leaves that file un-imported, so
  # the receipt stays pending and the next start resumes it.
  defp rename_all(moves, uid) do
    Enum.reduce_while(moves, :ok, fn move, :ok ->
      case perform(move, uid) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # The move itself. link(2) places the source's inode at the destination
  # and fails atomically when the destination exists, so the rename never
  # replaces a file; the unlink that completes the move can be interrupted,
  # and recovery recognises the interrupted pair by their shared inode.
  # Every mutation re-verifies the recorded digest first, so a file changed
  # since the verification stops the resumption instead of moving it.
  defp perform({:move, source, destination, digest}, uid) do
    with :ok <- verified(source, uid, digest) do
      real = PrivatePath.system_alias(source)
      target = PrivatePath.system_alias(destination)

      case :file.make_link(real, target) do
        :ok -> complete(source, destination, digest, uid)
        {:error, :eexist} -> {:error, {:import_conflict, destination, "the destination exists"}}
        {:error, reason} -> {:error, {:import_rename_failed, source, reason}}
      end
    end
  end

  # The source of an interrupted move: the destination already holds the
  # file on the same inode, so only the source is removed.
  defp perform({:unlink, source, destination, digest}, uid),
    do: complete(source, destination, digest, uid)

  # Removing the original after the link: the same verified path a fresh
  # move and an interrupted pair take. Both names, their shared inode and
  # the recorded digest are verified before the unlink.
  defp complete(source, destination, digest, uid) do
    with true <- same_inode(source, destination),
         :ok <- verified(source, uid, digest),
         :ok <- verified(destination, uid, digest) do
      unlink(PrivatePath.system_alias(source), source)
    else
      false -> {:error, {:import_conflict, destination, "the pair no longer holds one inode"}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp unlink(real, source) do
    case File.rm(real) do
      :ok -> :ok
      {:error, reason} -> {:error, {:import_rename_failed, source, reason}}
    end
  end

  # Both names of one interrupted move hold the same inode on the same
  # device. Distinct files with identical bytes are not such a pair.
  defp same_inode(source, destination) do
    with {:ok, %File.Stat{inode: inode, major_device: device}} <-
           File.lstat(PrivatePath.system_alias(source)),
         {:ok, %File.Stat{inode: other, major_device: other_device}} <-
           File.lstat(PrivatePath.system_alias(destination)) do
      inode == other and device == other_device
    else
      _ -> false
    end
  end

  # Only :enoent means absent: any other entry, including a dangling
  # symbolic link, holds the name, and an unexplainable check error fails
  # closed.
  defp named?(path) do
    case File.lstat(PrivatePath.system_alias(path)) do
      {:ok, _} -> true
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  # The receipt of a committed import is complete: every destination of the
  # rename is in place. Written after the renames, so a crash before it
  # leaves the receipt pending and the next start resumes.
  defp mark_complete(now) do
    Repo.transaction(fn ->
      value =
        case Repo.query!("SELECT value FROM store_info WHERE key = ?", [@receipt]).rows do
          [[value]] -> value
          _ -> Repo.rollback(:receipt_missing)
        end

      document = Jason.decode!(value) |> Map.put("completed_at", DateTime.to_iso8601(now))

      updated =
        Repo.query!("UPDATE store_info SET value = ?, updated_at = ? WHERE key = ?", [
          Jason.encode!(document),
          now,
          @receipt
        ])

      if updated.num_rows == 1, do: :ok, else: Repo.rollback(:receipt_missing)
    end)
  end

  # A pending receipt takes precedence over the marker: verify every entry
  # before touching a file, finish the moves, confirm every destination and
  # the absence of every original, confirm no unexpected input appeared, and
  # only then mark cleanup complete. Earlier moves survive a later failure.
  defp recover(state, uid, receipt, present, now) do
    entries = receipt["entries"]
    receipted = MapSet.new(entries, & &1["file"])

    with :ok <- unexpected(state, present, receipted),
         {:ok, moves} <- verify(state, uid, entries),
         :ok <- rename_all(moves, uid),
         :ok <- settled(state, uid, entries),
         :ok <- unexpected(state, present(state), receipted),
         {:ok, _} <- mark_complete(now) do
      {:ok, %{}}
    end
  end

  # Inputs the recorded import does not name: a legacy file or a renamed
  # copy the receipt does not hold. Check before and after moving files.
  defp unexpected(state, present, receipted) do
    with :ok <- unexpected_source(present, receipted, state),
         :ok <- unexpected_destination(state, receipted) do
      :ok
    end
  end

  defp unexpected_source(present, receipted, state) do
    case Enum.find(present, &(not MapSet.member?(receipted, &1))) do
      nil -> :ok
      name -> {:error, {:import_unexpected_source, path(state, name)}}
    end
  end

  # A renamed copy of a file the import never named was moved by hand.
  defp unexpected_destination(state, receipted) do
    case Enum.find(@files -- MapSet.to_list(receipted), &named?(path(state, &1) <> ".imported")) do
      nil -> :ok
      name -> {:error, {:import_unexpected_source, path(state, name) <> ".imported"}}
    end
  end

  # Before the receipt is cleared, every entry must hold its destination
  # with the recorded digest and no original: the moves are done and nothing
  # reappeared in their place. A failure leaves the receipt pending for the
  # next start.
  defp settled(state, uid, entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      source = path(state, entry["file"])
      destination = source <> ".imported"

      cond do
        named?(source) ->
          {:halt, {:error, {:import_conflict, source, "the original reappeared"}}}

        not named?(destination) ->
          {:halt, {:error, {:import_missing, destination, "the renamed file is missing"}}}

        true ->
          case verified(destination, uid, entry["sha256"]) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  end

  # Verify every entry first: exactly one of the source and the destination
  # exists, carrying the recorded digest — or both names hold one inode, an
  # interrupted move whose destination is already in place. The moves start
  # only once every entry holds, so a refusal moves nothing.
  defp verify(state, uid, entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, moves} ->
      source = path(state, entry["file"])
      destination = source <> ".imported"

      case {named?(source), named?(destination)} do
        {true, true} ->
          if same_inode(source, destination) do
            case verified(destination, uid, entry["sha256"]) do
              :ok ->
                {:cont, {:ok, [{:unlink, source, destination, entry["sha256"]} | moves]}}

              {:error, reason} ->
                {:halt, {:error, reason}}
            end
          else
            {:halt,
             {:error,
              {:import_conflict, destination,
               "#{entry["file"]} and #{entry["file"]}.imported both exist"}}}
          end

        {false, false} ->
          {:halt,
           {:error,
            {:import_missing, source,
             "neither #{entry["file"]} nor #{entry["file"]}.imported exists"}}}

        {true, false} ->
          case verified(source, uid, entry["sha256"]) do
            :ok ->
              {:cont, {:ok, [{:move, source, destination, entry["sha256"]} | moves]}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end

        # Already renamed: accepted only while the digest matches.
        {false, true} ->
          case verified(destination, uid, entry["sha256"]) do
            :ok -> {:cont, {:ok, moves}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, moves} -> {:ok, Enum.reverse(moves)}
      error -> error
    end
  end

  defp verified(path, uid, digest) do
    case read(path, uid) do
      {:ok, bytes} ->
        if sha256(bytes) == digest do
          :ok
        else
          {:error, {:import_digest_mismatch, path}}
        end

      {:error, reason} ->
        {:error, {:import_unsafe_source, path, reason}}
    end
  end

  defp sha256(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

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
      pending(
        "#{path} could not finish moving to #{Path.basename(path)}.imported (#{:file.format_error(reason)})"
      )

  def describe({:import_failed, reason}),
    do: "the import was rolled back, nothing was stored: #{inspect(reason)}"

  def describe({:import_receipt_invalid, reason}),
    do:
      "the import receipt in server/macus.db cannot be read (#{reason}). Preserve the database and both sets of filenames for recovery."

  def describe({:import_receipt_orphan}),
    do:
      "server/macus.db holds an import receipt without the imported marker; the database was changed by hand, so the import is not guessed"

  def describe({:import_unexpected_source, path}),
    do:
      "#{path} is present although the recorded import does not name it. Check both original and .imported names before restarting. Earlier moves may have completed."

  def describe({:import_conflict, path, detail}),
    do: pending("#{path} conflicts (#{detail})")

  def describe({:import_missing, path, detail}),
    do: pending("#{path} cannot be resumed (#{detail})")

  def describe({:import_digest_mismatch, path}),
    do: pending("#{path} does not match the digest the import recorded")

  def describe({:import_unsafe_source, path, reason}),
    do: pending("#{path} cannot be verified (#{reason})")

  def describe({:import_unrecorded, tables}),
    do:
      "the store holds rows in #{Enum.join(tables, ", ")} but no import marker or receipt; nothing was imported and no file was touched"

  def describe({:import_facts_unsaved, other}),
    do:
      "the import facts did not save (#{inspect(other)}); the transaction was rolled back, nothing was stored and every file was left in place"

  def describe(:receipt_missing),
    do:
      "The import receipt could not be confirmed. Preserve the database and files. Cleanup may be partial."

  def describe(_reason), do: nil

  defp pending(detail) do
    "#{detail}. Cleanup may be partial. The receipt remains pending. Resolve the problem and restart to resume."
  end
end
