defmodule Macus.TestSupport.ExOSCore do
  @moduledoc """
  A real exOS core, run from a source checkout, for tests that ask for one.

  `EXOS_SOURCE` names the checkout. Core and `providers/exos-incus` have to be
  compiled there with `MIX_ENV=test`, as `Integration/scripts/check-real-exos.sh`
  does. Nothing is downloaded, and nothing outside `root` is written.

  Three BEAMs run, each controlled over its standard input:

    * core, with exOS's own production configuration, a database on disk and its
      Unix socket;
    * the packaged Incus provider;
    * exOS's scripted Incus, which counts the creates that arrive. **No real
      Incus is involved, and nothing is created.**

  What differs from a packaged exOS is in `settings/1`. The journal limits and
  the clock skew are shorter, so that a cut does not take a year. The policy mode
  and the host's entry for creates have no place in the packaged configuration
  yet, so they are set in the application environment.

  A cut is made as exOS's own code does it: `ExOS.Journal.Retention.sweep/0`,
  `propose_cut/1`, the acknowledgement signed with the gateway's key, and
  `prune_entries/3`. In exOS nothing calls the last two yet, so this module does.
  """

  alias Macus.ExOS.{Key, Seed}
  alias Teals.MLDSA65

  @host "vz"
  @target "vz-1"
  @owner "macus:owner"
  @create "incus_instance_create"
  @image String.duplicate("a", 63) <> "1"
  @skew_ms 500

  @enforce_keys [:source, :root, :key, :core, :provider, :incus, :script]
  defstruct @enforce_keys

  def source, do: System.get_env("EXOS_SOURCE")
  def host, do: @host
  def target, do: @target

  @doc "Starts all three for the gateway `macus` with `key`, in the private directory `root`."
  def start(root, %Key{} = key) do
    exos = %__MODULE__{
      source: Path.expand(source()),
      root: root,
      key: key,
      core: nil,
      provider: nil,
      incus: nil,
      script: nil
    }

    for name <- ~w(core run providers.d credentials bundle provider),
        do: private!(exos, name)

    {:ok, reader} = reader()

    {:ok, seed} =
      Seed.build(%{
        host_id: @host,
        domain: "macus.internal",
        target: @target,
        gateway: "macus",
        keys: [key],
        reader: reader
      })

    {:ok, _, der} = MLDSA65.generate_key()

    for {name, bytes} <- [{"seed.json", seed.bytes}, {"checkpoint.der", der}],
        do: write!(exos, name, bytes)

    exos = exos |> start_provider() |> start_core()
    baseline = JSON.encode!(baseline())
    {:ok, :activated} = call(exos, ExOS.Policy.Store, :activate, [baseline])
    owner = JSON.encode!(owner_grants())

    {:ok, :activated} =
      call(exos, ExOS.Policy.Store, :activate_owner_grants, [owner, @owner])

    until(fn -> call(exos, ExOS.Providers, :status, []) == %{"exos-incus" => :active} end)
    exos
  end

  @doc "The Unix socket of core, which only a router may use."
  def socket(exos), do: Path.join(exos.root, "run/http.sock")

  # An X-Wing public key. Its private half is forgotten, so nobody opens the content.
  defp reader do
    {mlkem, _} = :crypto.generate_key(:mlkem768, [])
    {x25519, _} = :crypto.generate_key(:ecdh, :x25519)
    {:ok, mlkem <> x25519}
  end

  @doc "Halts core at once, as a crash does, and starts it again with what is on its disk."
  def restart(exos), do: exos |> stop_core() |> start_core()

  def stop_core(exos) do
    :ok = :peer.stop(exos.core)
    %{exos | core: nil}
  end

  def start_core(exos) do
    environment = %{
      "EXOS_STATE_DIRECTORY" => Path.join(exos.root, "core"),
      "EXOS_HTTP_SOCKET" => socket(exos),
      "EXOS_SEED_FILE" => Path.join(exos.root, "seed.json"),
      "EXOS_CHECKPOINT_KEY_FILE" => Path.join(exos.root, "checkpoint.der"),
      "EXOS_PROVIDERS_DIRECTORY" => Path.join(exos.root, "providers.d")
    }

    core = beam(exos, Path.join(exos.source, "_build/test/lib"))
    :ok = remote(core, System, :put_env, [environment])
    config = Path.join(exos.source, "config")

    settings =
      for file <- ["config.exs", "runtime.exs"], reduce: [] do
        settings ->
          read = remote(core, Config.Reader, :read!, [Path.join(config, file), [env: :prod]])
          Config.Reader.merge(settings, read)
      end

    settings = Config.Reader.merge(settings, exos: settings(exos), logger: [level: :none])
    :ok = remote(core, Application, :put_all_env, [settings, [persistent: true]])
    {:ok, _} = remote(core, Application, :ensure_all_started, [:exos])
    %{exos | core: core}
  end

  defp settings(_exos) do
    [
      {ExOS.Policy.Store, [mode: :baseline, issuer: "macus", target: @host]},
      {ExOS.Capability.Governance, %{{"macus", @target, @create, "1"} => ["agents"]}},
      {ExOS.Admission, [skew_ms: @skew_ms]},
      # The free space of this machine is not the subject.
      {ExOS.Journal.Retention, [free_bytes: 0]}
    ]
  end

  @doc "The baseline of the recovery tests. The owner may name agents within it."
  def baseline do
    grant = %{
      "principals" => [],
      "new_principals" => [%{"gateway" => "macus", "prefix" => "agent:"}],
      "targets" => [@target],
      "namespaces" => ["agents"]
    }

    %{
      "format" => "exos-policy/1",
      "kind" => "baseline",
      "issuer" => "macus",
      "target" => @host,
      "revision" => 1,
      "owners" => [@owner],
      "grants" => [
        Map.merge(grant, %{
          "id" => "reads",
          "operations" => ~w(incus_instance_get incus_instance_list incus_instance_state_get),
          "approval" => "restricted"
        }),
        Map.merge(grant, %{
          "id" => "containers",
          "operations" => [@create],
          "images" => [@image],
          "image_remotes" => ["local"],
          "profiles" => ["default"],
          "networks" => ["agents0"],
          "instance_types" => ["container"],
          "config_keys" => ["limits.cpu", "limits.memory"],
          "device_types" => ["disk", "nic"],
          "host_paths" => [],
          "limits" => %{"cpu" => 4, "memory_bytes" => 8_589_934_592},
          "approval" => "always"
        })
      ],
      "approvers" => [approver()],
      "operator_readers" => [%{"principals" => [@owner], "targets" => [@target]}]
    }
  end

  @doc "The initial owner grants of the recovery tests."
  def owner_grants do
    %{
      "format" => "exos-policy/1",
      "kind" => "owner_grants",
      "issuer" => @owner,
      "target" => @host,
      "revision" => 1,
      "grants" => [],
      "approvers" => [approver()],
      "operator_readers" => [%{"principals" => [@owner], "targets" => [@target]}]
    }
  end

  defp approver do
    %{
      "principals" => [@owner],
      "targets" => [@target],
      "operations" => [@create],
      "namespaces" => ["agents"]
    }
  end

  defp start_provider(exos) do
    build = Path.join(exos.source, "providers/exos-incus/_build/test/lib")

    [credentials, bundle, state] =
      for d <- ~w(credentials bundle provider), do: Path.join(exos.root, d)

    incus = beam(exos, build)
    script = remote(incus, ExOS.Incus.Stand, :start, [credentials])
    socket = Path.join(exos.root, "run/incus.sock")

    environment =
      Map.merge(script.env, %{
        "EXOS_PROVIDER_SOCKET" => socket,
        "EXOS_PROVIDER_PEERS" => Integer.to_string(File.stat!(exos.root).uid),
        "EXOS_PROVIDER_TARGET" => @target,
        "EXOS_PROVIDER_GENERATION" => "7",
        "EXOS_PROVIDER_BUNDLE" => bundle,
        "STATE_DIRECTORY" => state
      })

    manifest = remote(incus, ExOS.Incus.Application, :package, [bundle])

    entry = %{
      "provider" => "exos-incus",
      "version" => manifest["version"],
      "target" => @target,
      "generation" => "7",
      "label" => nil,
      "socket" => socket,
      "manifest" => Path.join(bundle, "manifest.json"),
      "cassette" => Path.join(bundle, "cassette.sqlite3")
    }

    write!(exos, "providers.d/exos-incus.json", JSON.encode!(entry))
    provider = beam(exos, build)
    {:ok, _} = remote(provider, Application, :ensure_all_started, [:exos_incus])
    :ok = remote(provider, ExOS.Incus.Stand, :start_provider, [environment])
    %{exos | provider: provider, incus: incus, script: script}
  end

  @doc "How many creates arrived at the scripted Incus."
  def creates(exos), do: remote(exos.incus, ExOS.Incus.Stand, :creates, [exos.script])

  @doc "Lets the create at the scripted Incus succeed."
  def finish(exos), do: remote(exos.incus, ExOS.Incus.Stand, :finish, [exos.script, 200])

  @doc "The retained journal, oldest first."
  def journal(exos) do
    sql =
      "SELECT sequence, kind, principal, recorded_at, metadata FROM journal_entries ORDER BY sequence"

    for [sequence, kind, principal, at, metadata] <- rows(exos, sql) do
      metadata = JSON.decode!(metadata)
      %{sequence: sequence, kind: kind, principal: principal, at: at, metadata: metadata}
    end
  end

  def rows(exos, sql, parameters \\ []),
    do: call(exos, ExOS.Repo, :query!, [sql, parameters]).rows

  @doc """
  Marks the end of the journal as a place for a cut, and returns its sequence.
  exOS cuts by age, so the next entry has to be younger by a clear margin.
  """
  def boundary(exos) do
    %{sequence: sequence, at: at} = List.last(journal(exos))
    # An assertion that was refused or a renewal can still add an entry meanwhile.
    Process.sleep(max(at + 1_500 - System.os_time(:millisecond), 0))
    if List.last(journal(exos)).sequence == sequence, do: sequence, else: boundary(exos)
  end

  @doc """
  Waits until exOS may remove everything up to `sequence`: no request that was
  admitted there can still be delivered. Raises if that takes longer than `most`.
  """
  def eligible(exos, sequence, most \\ 30_000) do
    sql = """
    SELECT u.expires_at, e.principal, e.metadata FROM assertion_uses AS u
    JOIN journal_entries AS e ON e.sequence = u.journal_sequence
    WHERE u.journal_sequence <= ?1 ORDER BY u.expires_at DESC LIMIT 1
    """

    # exOS forgets the ones that expired.
    for [expires_at | request] <- rows(exos, sql, [sequence]) do
      left = expires_at + @skew_ms + 1 - System.os_time(:millisecond)
      if left > most, do: raise("exOS keeps #{inspect(request)} for #{left} ms")
      Process.sleep(max(left, 0))
    end

    :ok
  end

  @doc "Removes the journal up to `sequence`, a `boundary/1`, and returns the signed manifest."
  def cut(exos, sequence) do
    entries = journal(exos)
    last = Enum.find(entries, &(&1.sequence == sequence))
    # Everything up to it is older than this, and nothing after it.
    age = System.os_time(:millisecond) - last.at - 1
    limits = [free_bytes: 0, metadata_age_ms: age, reconciliation_ms: age, content_age_ms: age]
    :ok = call(exos, Application, :put_env, [:exos, ExOS.Journal.Retention, limits])
    :ok = call(exos, ExOS.Journal.Retention, :sweep, [])
    {:ok, manifest} = call(exos, ExOS.Journal.Retention, :propose_cut, [@host])

    unless manifest["sequence"] == sequence,
      do: raise("exOS proposed a cut at #{manifest["sequence"]}, not at #{sequence}")

    signed = acknowledge(exos, manifest)
    {:ok, _} = call(exos, ExOS.Journal.Retention, :prune_entries, [@host, manifest, signed])
    kept = [free_bytes: 0]
    :ok = call(exos, Application, :put_env, [:exos, ExOS.Journal.Retention, kept])
    ^sequence = hd(journal(exos)).sequence - 1
    manifest
  end

  # Macus has no code for this yet. Its key signs what exOS documents.
  defp acknowledge(exos, manifest) do
    fields =
      manifest
      |> Map.delete("signature")
      |> Map.merge(%{"gateway" => "macus", "key_id" => exos.key.id})

    bytes = call(exos, ExOS.CanonicalJSON, :encode!, [fields])
    {:ok, signature} = MLDSA65.sign(exos.key.signer, "exos-journal-retention-ack/1\0" <> bytes)
    Map.put(fields, "signature", Base.url_encode64(signature, padding: false))
  end

  @doc """
  Suspends the next channel right after its join, as a stalled process would be.
  It has read its first entries by then.
  """
  def pause_next_channel(exos) do
    # Core has no code of this module, so the BEAM gets the function as text.
    code = """
    owner = spawn(fn ->
      receive do
        {:joined, channel} ->
          :sys.suspend(channel)
          receive do: ({:which, from, ref} -> send(from, {ref, channel}))
      end
    end)

    Process.register(owner, :paused_channel)

    :telemetry.attach("pause", [:phoenix, :channel_joined], fn _, _, _, _ ->
      :telemetry.detach("pause")
      send(owner, {:joined, self()})
    end, nil)
    """

    {_, _} = call(exos, Code, :eval_string, [code])
    :ok
  end

  @doc "The suspended channel, once there is one."
  def paused_channel(exos) do
    code = """
    ref = make_ref()
    send(:paused_channel, {:which, self(), ref})
    receive do: ({^ref, channel} -> channel)
    """

    {channel, _} = call(exos, Code, :eval_string, [code])
    channel
  end

  @doc "The sequence up to which a suspended channel has read the journal."
  def position(exos, channel), do: call(exos, :sys, :get_state, [channel]).assigns.position

  def resume(exos, channel), do: call(exos, :sys, :resume, [channel])

  @doc "Calls into core."
  def call(exos, module, function, arguments),
    do: remote(exos.core, module, function, arguments)

  defp remote(peer, module, function, arguments),
    do: :peer.call(peer, module, function, arguments, 30_000)

  @doc "Stops everything that still runs."
  def stop(exos) do
    for peer <- [exos.core, exos.provider, exos.incus],
        peer && Process.alive?(peer),
        do: :peer.stop(peer)

    :ok
  end

  # Needs neither a node name nor a network. It ends with this BEAM.
  defp beam(exos, build) do
    File.dir?(build) || raise "compile #{Path.relative_to(build, exos.source)} first"
    elixir = :elixir |> Application.app_dir() |> Path.dirname()
    paths = Enum.flat_map([build, elixir], &Path.wildcard(Path.join(&1, "*/ebin")))
    arguments = Enum.flat_map(paths, &[~c"-pa", String.to_charlist(&1)])

    {:ok, peer, _} =
      :peer.start(%{connection: :standard_io, args: arguments, wait_boot: 30_000})

    {:ok, _} = remote(peer, Application, :ensure_all_started, [:logger])
    :ok = remote(peer, Logger, :configure, [[level: :none]])
    peer
  end

  defp private!(exos, name) do
    path = Path.join(exos.root, name)
    File.mkdir!(path)
    File.chmod!(path, 0o700)
  end

  defp write!(exos, name, bytes) do
    path = Path.join(exos.root, name)
    File.write!(path, bytes)
    File.chmod!(path, 0o600)
  end

  defp until(check, left \\ 3_000) do
    cond do
      check.() -> :ok
      left == 0 -> raise "exOS did not become ready"
      true -> Process.sleep(10) && until(check, left - 1)
    end
  end
end
