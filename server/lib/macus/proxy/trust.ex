defmodule Macus.Proxy.Trust do
  @moduledoc """
  The gateway's own client-certificate trust store, one file per scope in
  the gateway directory:

    * `trusted-certificates.json`: certificates with the `incus` scope,
      owner-admin clients with full native access;
    * `trusted-docker-certificates.json`: certificates with the `docker`
      scope, which grants the Docker Engine API routes and nothing else.

  Each is

      {"schema_version": 1, "certificates": [entry, ...]}

  An entry is `%{"fingerprint", "name", "type", "certificate",
  "description", "created_at"}`: the lowercase hex SHA-256 of the DER
  certificate, a name, the type `"client"`, the PEM certificate, a
  description and an ISO 8601 UTC creation time. Restricted and project
  scoped certificates are never stored. Every record enrolled before scopes
  existed is in the first file and so keeps the `incus` scope.

  The scope is the file, not a field, so a Macus older than scopes reads
  only `trusted-certificates.json`: after a downgrade it neither treats a
  Docker certificate as an Incus client nor refuses the store. Entries
  returned here carry their scope set as `"scopes"` (`["incus"]` or
  `["docker"]`), which is never written. A certificate has one scope: a
  fingerprint is unique across both files, and a fingerprint in both makes
  the store malformed.

  This is gateway trust only. The guest's Incus trust store is never read
  or written here, and nothing the guest trusts grants gateway access.

  The gateway directory must already be owner-private (`Macus.PrivatePath`)
  and the store a 0600 regular file owned by the owner. Changes are
  serialized through this process and replace the file atomically, keeping
  every other entry and unknown field. A store that is unsafe, oversized or
  malformed in any entry trusts nothing and is never rewritten.

  ## Snapshots

  Per-request lookups (`lookup/3`, `lookup/4`, `snapshot/1`) do not read the
  files. This process keeps a parsed snapshot of each store in a protected
  ETS table that only it writes, keyed by gateway directory and owner. A
  lookup reads the table and `lstat`s the gateway directory and both store
  files, comparing them with the stamps taken when the snapshot was loaded:
  each file's device, inode, type, size, mode, owner, mtime and ctime, and
  the directory's device, inode, type, mode and owner. Any difference, an
  `lstat` error, or a file changed within the second its snapshot was taken
  (file times are whole seconds, so such a change could keep its stamp)
  reloads the snapshot through this process with the full private-path
  checks above. A burst of lookups after a change causes one reload.

  `update/3` replaces the snapshot before it replies, so a removed
  certificate is refused on the very next request. Hand edits and unsafe
  stores are caught on the next lookup. The ancestors of the gateway
  directory are checked when a store is first loaded, on every reload and
  every `revalidate_interval` (default 30 s), when this process reloads
  every cached store and drops those whose gateway directory is gone.

  A lookup that cannot get an answer from this process within 5 s trusts
  nothing. Without the table (this process not running) a lookup reads the
  files directly. `entries/1` and `load/1`, used for administration, always
  read the files.

  Every lookup runs in `:telemetry.span/3` as `[:macus, :proxy, :trust,
  :lookup]`, with `cache` (`:hit`, `:reload` or `:uncached`) and `result`
  (`:ok` or `:error`) in the stop metadata and `scope` when one was asked
  for. A lookup over 250 ms is logged as a warning. Neither names a
  certificate, entry or path.
  """

  use GenServer

  require Logger

  alias Macus.{Configuration, PrivatePath}

  @files %{"incus" => "trusted-certificates.json", "docker" => "trusted-docker-certificates.json"}
  @scopes ["incus", "docker"]
  @max_bytes 1_048_576
  @max_entries 1_024
  # The DER of an OID 1.2.840.10045.1.x (ANSI X9.62 id-fieldType).
  @field_type <<0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x01>>
  @fingerprint ~r/\A[0-9a-f]{64}\z/

  @revalidate_interval 30_000
  @reload_timeout 5_000
  @slow_lookup_ms 250
  @event [:macus, :proxy, :trust, :lookup]

  @type store :: %{state: Configuration.t(), uid: non_neg_integer()}
  @type scope :: String.t()

  @doc """
  Starts the store process. Options: `:name` (default this module, which
  also names its snapshot table) and `:revalidate_interval` in ms (default
  30,000).
  """
  def start_link(opts) do
    {init, opts} = Keyword.split(Keyword.put_new(opts, :name, __MODULE__), [:revalidate_interval])
    GenServer.start_link(__MODULE__, Keyword.put(init, :table, opts[:name]), opts)
  end

  @impl true
  def init(opts) do
    table = opts[:table]

    if is_atom(table),
      do: :ets.new(table, [:named_table, :protected, :set, read_concurrency: true])

    interval = Keyword.get(opts, :revalidate_interval, @revalidate_interval)

    unless is_integer(interval) and interval > 0,
      do: raise(ArgumentError, "revalidate_interval must be a positive integer")

    timer = Process.send_after(self(), :revalidate, interval)
    {:ok, %{table: if(is_atom(table), do: table), interval: interval, timer: timer}}
  end

  @doc "The store path of `scope` (default `\"incus\"`) for the selected state."
  @spec path(Configuration.t(), scope()) :: String.t()
  def path(%Configuration{} = state, scope \\ "incus") when scope in @scopes,
    do: Path.join(Configuration.gateway_dir(state), Map.fetch!(@files, scope))

  @doc "The scopes a certificate can hold."
  @spec scopes() :: [scope()]
  def scopes, do: @scopes

  @doc "The SHA-256 fingerprint of a DER certificate."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(der), do: Base.encode16(:crypto.hash(:sha256, der), case: :lower)

  # Reading

  @doc """
  Reads both files, as `%{scope => document}`. A missing file is empty;
  anything unsafe or malformed in either, or a fingerprint in both, is
  `{:error, reason}`.
  """
  @spec load(store()) :: {:ok, %{scope() => map()}} | {:error, atom()}
  def load(store) do
    Enum.reduce_while(@scopes, {:ok, %{}}, fn scope, {:ok, documents} ->
      case load(store, scope) do
        {:ok, document} -> {:cont, {:ok, Map.put(documents, scope, document)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, documents} ->
        fingerprints = for {_, d} <- documents, e <- d["certificates"], do: e["fingerprint"]

        if length(Enum.uniq(fingerprints)) == length(fingerprints),
          do: {:ok, documents},
          else: {:error, :invalid_store}

      error ->
        error
    end
  end

  defp load(%{state: state, uid: uid}, scope) do
    path = path(state, scope)

    with :ok <- PrivatePath.private_dir(Path.dirname(path), uid) do
      case PrivatePath.private_entry(path, uid, :regular) do
        :ok -> read(path)
        {:error, :enoent} -> {:ok, %{"schema_version" => 1, "certificates" => []}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp read(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, bytes} when byte_size(bytes) <= @max_bytes <- File.read(path),
         {:ok, %{"schema_version" => 1, "certificates" => entries} = document}
         when is_list(entries) <- Jason.decode(bytes),
         true <- length(entries) <= @max_entries,
         true <- Enum.all?(entries, &entry?/1),
         fingerprints = Enum.map(entries, & &1["fingerprint"]),
         true <- length(Enum.uniq(fingerprints)) == length(fingerprints) do
      {:ok, document}
    else
      _ -> {:error, :invalid_store}
    end
  end

  @doc """
  All entries with their `"scopes"`: the `incus` file's in store order,
  then the `docker` file's.
  """
  @spec entries(store()) :: {:ok, [map()]} | {:error, atom()}
  def entries(store) do
    with {:ok, documents} <- load(store), do: {:ok, merged(documents)}
  end

  defp merged(documents) do
    for scope <- @scopes,
        entry <- documents[scope]["certificates"],
        do: Map.put(entry, "scopes", [scope])
  end

  @doc """
  Finds the entry trusting this DER certificate, valid at `now`: the stored
  PEM must be exactly this certificate and within its validity period.
  """
  @spec lookup(store(), binary(), DateTime.t()) :: {:ok, map()} | :error
  def lookup(store, der, now) when is_binary(der) do
    measure(%{}, fn ->
      {cache, result} = cached(store)
      found = found(result, der, now)
      {found, %{cache: cache, result: outcome(found)}}
    end)
  end

  def lookup(_store, _der, _now), do: :error

  defp found({:ok, snapshot}, der, now), do: lookup_in(snapshot, der, now)
  defp found({:error, _}, _der, _now), do: :error

  @typedoc "`entries/1` indexed by fingerprint, read once (`snapshot/1`)."
  @opaque snapshot :: %{String.t() => map()}

  @doc """
  The store's current snapshot for checking many certificates
  (`lookup_in/3`, `lookup_in/4`): the entries of `entries/1` indexed by
  fingerprint, from this process's table when the files are unchanged.
  """
  @spec snapshot(store()) :: {:ok, snapshot()} | {:error, atom()}
  def snapshot(store) do
    measure(%{}, fn ->
      {cache, result} = cached(store)
      {result, %{cache: cache, result: outcome(result)}}
    end)
  end

  defp read_snapshot(store) do
    with {:ok, entries} <- entries(store),
         do: {:ok, Map.new(entries, &{&1["fingerprint"], &1})}
  end

  defp outcome({:ok, _}), do: :ok
  defp outcome(_), do: :error

  # The cached result for `store` when its stamps still match, else a
  # reload through the store process, or a direct read without its table.
  defp cached(%{state: %Configuration{} = state, uid: uid} = store) do
    key = {Configuration.gateway_dir(state), uid}

    case cache_entry(__MODULE__, key) do
      :no_table ->
        {:uncached, read_snapshot(store)}

      {:ok, entry} ->
        if current?(entry), do: {:hit, entry.result}, else: reload(__MODULE__, store)

      :none ->
        reload(__MODULE__, store)
    end
  end

  defp cached(_store), do: {:uncached, {:error, :invalid_store}}

  defp cache_entry(table, key) do
    case :ets.lookup(table, key) do
      [{^key, entry}] -> {:ok, entry}
      [] -> :none
    end
  rescue
    ArgumentError -> :no_table
  end

  defp reload(server, store) do
    if GenServer.whereis(server) == self() do
      {:uncached, read_snapshot(store)}
    else
      since = System.monotonic_time()
      {:reload, GenServer.call(server, {:reload, store, since}, @reload_timeout)}
    end
  catch
    :exit, _ -> {:reload, {:error, :unavailable}}
  end

  # Whether a snapshot still describes the disk: settled stamps that equal
  # fresh ones.
  defp current?(%{settled: true, stamps: stamps, store: store}), do: stamps(store) == stamps
  defp current?(_entry), do: false

  defp stamps(%{state: state}) do
    %{
      "dir" => stamp(Configuration.gateway_dir(state), :dir),
      "incus" => stamp(path(state, "incus"), :file),
      "docker" => stamp(path(state, "docker"), :file)
    }
  end

  defp stamp(path, kind) do
    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{} = stat} when kind == :dir ->
        {stat.major_device, stat.inode, stat.type, stat.mode, stat.uid}

      {:ok, %File.Stat{} = stat} ->
        {stat.major_device, stat.inode, stat.type, stat.size, stat.mode, stat.uid, stat.mtime,
         stat.ctime}

      {:error, :enoent} ->
        :absent

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A file changed in the second the load started could change again in
  # that second without changing its stamp.
  defp settled?(stamps, started) do
    Enum.all?(stamps, fn
      {_, {_, _, _, _, _, _, mtime, ctime}} -> max(mtime, ctime) < started
      _ -> true
    end)
  end

  defp measure(metadata, fun) do
    started = System.monotonic_time()

    value =
      :telemetry.span(@event, metadata, fn ->
        {value, stop} = fun.()
        {{value, stop}, Map.merge(metadata, stop)}
      end)

    {result, stop} = value
    elapsed = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

    if elapsed > @slow_lookup_ms do
      Logger.warning(
        "gateway trust lookup took #{elapsed} ms " <>
          "(cache: #{stop.cache}, scope: #{Map.get(metadata, :scope, "any")})"
      )
    end

    result
  end

  @doc "As `lookup/3`, against a snapshot."
  @spec lookup_in(snapshot(), binary(), DateTime.t()) :: {:ok, map()} | :error
  def lookup_in(snapshot, der, now) when is_map(snapshot) and is_binary(der) do
    with %{} = entry <- Map.get(snapshot, fingerprint(der)),
         {:ok, ^der} <- der(entry["certificate"]),
         true <- valid_at?(der, now) do
      {:ok, entry}
    else
      _ -> :error
    end
  end

  def lookup_in(_snapshot, _der, _now), do: :error

  @doc "As `lookup/4`, against a snapshot."
  @spec lookup_in(snapshot(), binary(), DateTime.t(), scope()) ::
          {:ok, map()} | {:error, :forbidden | :unauthenticated}
  def lookup_in(snapshot, der, now, scope) when scope in @scopes,
    do: scoped(lookup_in(snapshot, der, now), scope)

  @doc """
  As `lookup/3`, and the entry must hold `scope`: `{:error, :forbidden}`
  for a trusted certificate without it, else `{:error,
  :unauthenticated}`.
  """
  @spec lookup(store(), binary(), DateTime.t(), scope()) ::
          {:ok, map()} | {:error, :forbidden | :unauthenticated}
  def lookup(store, der, now, scope) when scope in @scopes and is_binary(der) do
    measure(%{scope: scope}, fn ->
      {cache, result} = cached(store)
      found = scoped(found(result, der, now), scope)
      {found, %{cache: cache, result: outcome(found)}}
    end)
  end

  def lookup(_store, _der, _now, scope) when scope in @scopes,
    do: {:error, :unauthenticated}

  defp scoped({:ok, entry}, scope),
    do: if(scope in entry["scopes"], do: {:ok, entry}, else: {:error, :forbidden})

  defp scoped(:error, _scope), do: {:error, :unauthenticated}

  # Changing

  @doc """
  Applies `change` to the current entries (as `entries/1` gives them) under
  the store's lock and writes the result. `change` returns `{:ok, entries,
  reply}` to write, `{:noop, reply}` or `{:error, status}`. Each entry is
  written to the file of its `"scopes"`, which must be one known scope
  (`incus` when absent); only a file whose entries changed is rewritten.
  """
  @spec update(store(), ([map()] -> {:ok, [map()], term()} | {:noop, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def update(store, change, server \\ __MODULE__),
    do: GenServer.call(server, {:update, store, change})

  @impl true
  def handle_call({:update, store, change}, _from, state) do
    reply =
      with {:ok, documents} <- load(store) do
        case change.(merged(documents)) do
          {:ok, entries, reply} when is_list(entries) ->
            with {:ok, split} <- split(entries),
                 :ok <- write_changed(store, documents, split),
                 do: {:ok, reply}

          {:noop, reply} ->
            {:ok, reply}

          {:error, reason} ->
            {:error, reason}
        end
      end

    refresh(state, store)
    {:reply, reply, state}
  end

  def handle_call({:reload, store, since}, _from, state) do
    entry =
      case state.table && cache_entry(state.table, key(store)) do
        {:ok, %{loaded: loaded} = entry} when loaded >= since -> entry
        {:ok, entry} -> if current?(entry), do: entry, else: refresh(state, store)
        _ -> refresh(state, store)
      end

    {:reply, entry.result, state}
  end

  @impl true
  def handle_info(:revalidate, state) do
    if state.table do
      for {key, %{store: store}} <- :ets.tab2list(state.table) do
        case refresh(state, store) do
          %{stamps: %{"dir" => :absent}} -> :ets.delete(state.table, key)
          _ -> :ok
        end
      end
    end

    # A revalidation sent by hand replaces the pending one.
    Process.cancel_timer(state.timer)
    {:noreply, %{state | timer: Process.send_after(self(), :revalidate, state.interval)}}
  end

  defp key(%{state: state, uid: uid}), do: {Configuration.gateway_dir(state), uid}

  # A full load with the private-path checks, recorded with the stamps
  # taken after its start. A change between the stamps and the read is seen
  # by the next lookup, as a different or unsettled stamp.
  defp refresh(state, %{state: %Configuration{}, uid: uid} = store) when is_integer(uid) do
    started = System.os_time(:second)
    loaded = System.monotonic_time()
    stamps = stamps(store)

    entry = %{
      result: read_snapshot(store),
      stamps: stamps,
      settled: settled?(stamps, started),
      loaded: loaded,
      store: store
    }

    if state.table, do: :ets.insert(state.table, {key(store), entry})
    entry
  end

  defp refresh(_state, _store), do: %{result: {:error, :invalid_store}}

  # The entries of each scope, without the in-memory "scopes" key.
  defp split(entries) do
    Enum.reduce_while(entries, {:ok, Map.new(@scopes, &{&1, []})}, fn entry, {:ok, acc} ->
      case Map.get(entry, "scopes", ["incus"]) do
        [scope] when scope in @scopes ->
          {:cont, {:ok, Map.update!(acc, scope, &[Map.delete(entry, "scopes") | &1])}}

        _ ->
          {:halt, {:error, :unwritable}}
      end
    end)
    |> case do
      {:ok, split} -> {:ok, Map.new(split, fn {scope, list} -> {scope, Enum.reverse(list)} end)}
      error -> error
    end
  end

  defp write_changed(store, documents, split) do
    fingerprints = for {_, list} <- split, entry <- list, do: entry["fingerprint"]

    if length(Enum.uniq(fingerprints)) == length(fingerprints) do
      Enum.reduce_while(@scopes, :ok, fn scope, :ok ->
        document = documents[scope]

        if document["certificates"] == split[scope] do
          {:cont, :ok}
        else
          case write(store, scope, Map.put(document, "certificates", split[scope])) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end
      end)
    else
      {:error, :unwritable}
    end
  end

  defp write(%{state: state} = store, scope, document) do
    path = path(state, scope)

    with true <- length(document["certificates"]) <= @max_entries,
         {:ok, bytes} <- Jason.encode(document),
         true <- byte_size(bytes) < @max_bytes,
         :ok <- PrivatePath.private_dir(Path.dirname(path), store.uid) do
      PrivatePath.replace(path, bytes <> "\n")
    else
      _ -> {:error, :unwritable}
    end
  end

  # Entries

  @doc "Builds a new entry for a DER certificate with `scope` (default `\"incus\"`)."
  @spec entry(binary(), String.t(), String.t(), DateTime.t(), scope()) :: map()
  def entry(der, name, description, now, scope \\ "incus") when scope in @scopes do
    %{
      "fingerprint" => fingerprint(der),
      "name" => name,
      "type" => "client",
      "certificate" => pem(der),
      "description" => description,
      "created_at" => now |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "scopes" => [scope]
    }
  end

  @doc "PEM encoding of a DER certificate."
  def pem(der), do: :public_key.pem_encode([{:Certificate, der, :not_encrypted}])

  @doc "The DER certificate in a single-certificate PEM."
  @spec der(term()) :: {:ok, binary()} | :error
  def der(pem) when is_binary(pem) and byte_size(pem) <= 65_536 do
    case :public_key.pem_decode(pem) do
      [{:Certificate, der, :not_encrypted}] -> if certificate?(der), do: {:ok, der}, else: :error
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def der(_pem), do: :error

  @doc """
  Whether `der` is an X.509 certificate: it parses, or only its spelled-out
  curve keeps OTP from parsing it (`explicit_curve?/1`). The second kind
  stays readable in the store, so one such entry, enrolled on OTP 27, does
  not make the store malformed for every other client. It is never valid
  (`valid_at?/2`), so it is neither enrolled nor trusted.
  """
  def certificate?(der) do
    _ = :public_key.pkix_decode_cert(der, :otp)
    true
  rescue
    _ -> explicit_curve?(der)
  end

  @doc """
  Whether the DER certificate or EC private key spells out the parameters
  of its curve instead of naming it, as `openssl req -newkey ec` on macOS
  writes them. OTP 28 cannot parse either. The parameters start with the
  kind of their field, an OID below 1.2.840.10045.1 that appears nowhere
  else.
  """
  @spec explicit_curve?(binary()) :: boolean()
  def explicit_curve?(der) when is_binary(der), do: :binary.match(der, @field_type) != :nomatch

  @doc "Whether `now` is within the certificate's validity period."
  @spec valid_at?(binary(), DateTime.t()) :: boolean()
  def valid_at?(der, now) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
    {:Validity, not_before, not_after} = elem(tbs, 5)
    seconds = DateTime.to_unix(now) + 62_167_219_200

    :pubkey_cert.time_str_2_gregorian_sec(not_before) <= seconds and
      seconds <= :pubkey_cert.time_str_2_gregorian_sec(not_after)
  rescue
    _ -> false
  end

  @doc "The certificate's common name, or `nil`."
  def common_name(der) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)

    {:rdnSequence, rdns} = elem(tbs, 6)

    Enum.find_value(List.flatten(rdns), fn
      {:AttributeTypeAndValue, {2, 5, 4, 3}, {_, value}} -> to_string(value)
      {:AttributeTypeAndValue, {2, 5, 4, 3}, value} when is_binary(value) -> value
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp entry?(
         %{
           "fingerprint" => fingerprint,
           "name" => name,
           "type" => "client",
           "certificate" => certificate,
           "description" => description,
           "created_at" => created_at
         } = entry
       ) do
    is_binary(fingerprint) and Regex.match?(@fingerprint, fingerprint) and is_binary(name) and
      byte_size(name) <= 255 and is_binary(certificate) and byte_size(certificate) <= 65_536 and
      is_binary(description) and byte_size(description) <= 4_096 and is_binary(created_at) and
      match?({:ok, _, 0}, DateTime.from_iso8601(created_at)) and
      Map.get(entry, "restricted", false) == false and Map.get(entry, "projects", []) == []
  end

  defp entry?(_entry), do: false
end
