defmodule Macus.Docker.Engine do
  @moduledoc """
  The nested engine's lifecycle (design decision 3 of `add-docker-engine`):
  one engine per state, instance `engine` in the Incus project
  `macus-docker`, created from the pinned catalog image through
  `Opsmaru.Containers.Nested.ensure/3`.

  Setup, explicit enrollment and Docker create requests share a mutation
  lock. `ensure/2` runs only from the owner route
  `POST /docker/engine`:

  1. load the pinned catalog entry (`Macus.Docker.EngineCatalog`); without a
     measured one Docker is `:unavailable` and no other image is used;
  2. connect to the guest's Incus (`:runtime_not_ready` when it cannot);
  3. create the project when it is missing, with
     `features.images=false`, `features.profiles=false`,
     `features.storage.volumes=true` and `features.networks=false`;
  4. read the shares from the runtime configuration and ensure the engine
     with `boot.autostart=true` and one disk device per share at its guest
     mount (`Macus.Docker.Shares.devices/1`), then bring the devices of an
     existing engine in line;
  5. record `docker.json` and publish the observed API range to the
     readiness cache.

  An uncertain create or start is reconciled by reading the instance, never
  replayed. An engine created from another fingerprint than the catalog's
  is reported as `outdated` and left unchanged. Macus never deletes the
  engine or its project and never installs anything inside it.

  `observe/1` is the read-only probe the readiness cache runs.
  """

  use GenServer

  alias Macus.Auth.Streams
  alias Macus.Configuration

  alias Macus.Docker.{
    Compose,
    EngineCatalog,
    Forwarding,
    Mutations,
    Native,
    Readiness,
    Shares,
    State
  }

  alias Opsmaru.Containers.Docker.Capabilities
  alias Opsmaru.Containers.Nested
  alias Opsmaru.Containers.Nested.{Spec, Target}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context, Error, Model, Operation, RequestContext, Response}

  @project "macus-docker"
  @instance "engine"
  @project_config %{
    "features.images" => "false",
    "features.profiles" => "false",
    "features.storage.volumes" => "true",
    "features.networks" => "false"
  }
  @ensure_timeout 300_000
  @observe_timeout 5_000
  @enroll_timeout 30_000
  # The snapshot's monotonic lifetime (design decision 7).
  @ttl 10_000

  @type config :: %{
          required(:state) => Configuration.t(),
          required(:uid) => non_neg_integer(),
          required(:owner_key) => String.t(),
          optional(:incus_socket) => String.t(),
          optional(:catalog) => (-> EngineCatalog.result()),
          optional(:shares) => (-> {:ok, [Shares.share()]} | {:error, term()}),
          optional(:dialer) => {module(), term()},
          optional(:readiness) => GenServer.server() | nil,
          optional(:native_template) => Opsmaru.Containers.Native.Target.t() | nil,
          optional(:ensure_timeout) => pos_integer(),
          optional(:observe_timeout) => pos_integer(),
          optional(:ttl) => pos_integer()
        }

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :config), name: name)
  end

  @doc """
  Ensures the engine (see the module documentation), serialized with every
  other lifecycle call. Returns `{:ok, status}` with `project`, `instance`,
  `minimum`, `maximum` and `outdated`, or `{:error, reason}`.
  """
  @spec ensure(GenServer.server(), timeout()) :: {:ok, map()} | {:error, term()}
  def ensure(server \\ __MODULE__, timeout \\ @ensure_timeout + 5_000),
    do: GenServer.call(server, :ensure, timeout)

  @doc false
  def ensure_forwarding(enabled, authorization, server \\ __MODULE__) when is_boolean(enabled) do
    timeout = if enabled, do: @ensure_timeout, else: @observe_timeout
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(server, {:forward_ports, enabled, authorization, deadline}, timeout + 5_000)
  end

  @doc "Reserves a fresh project on a qualified native Compose target."
  def enroll_compose(prefix, authorization, server \\ __MODULE__) do
    deadline = System.monotonic_time(:millisecond) + @enroll_timeout

    GenServer.call(
      server,
      {:enroll_compose, prefix, authorization, deadline},
      @enroll_timeout + 5_000
    )
  end

  @doc false
  # Runs in the Docker request that already owns the create mutation lock.
  def place_compose(%{compose_placement_store: {state, uid}} = snapshot, project, deadline) do
    with {:ok, %{enabled: true, compose_default_native: true} = record} <- State.load(state, uid),
         placements = Map.get(record, :compose_placements, %{}),
         {:ok, engine} <- choose_project(placements, snapshot, project, deadline),
         updated = Map.put(record, :compose_placements, Map.put(placements, project, engine)),
         {:ok, ^snapshot, true} <- Readiness.current(),
         true <- System.monotonic_time(:millisecond) < deadline,
         :ok <- commit_placement(%{state: state, uid: uid}, Readiness, updated, snapshot) do
      {:ok, engine}
    else
      {:error, :mixed_project} ->
        {:error, 409, "Compose project #{inspect(project)} has resources in both Docker engines"}

      _ ->
        {:error, 503, "Could not confirm placement for Compose project #{inspect(project)}"}
    end
  end

  def place_compose(_snapshot, _project, _deadline), do: {:ok, :nested}

  defp choose_project(placements, snapshot, project, deadline) do
    case Map.fetch(placements, project) do
      {:ok, engine} ->
        {:ok, engine}

      :error ->
        case Compose.classify(snapshot, project, deadline) do
          kind when kind in [:unused, :native] -> {:ok, :native}
          :nested -> {:ok, :nested}
          :mixed -> {:error, :mixed_project}
          :unconfirmed -> {:error, :inventory_unconfirmed}
        end
    end
  end

  @doc "The project and instance names."
  def project, do: @project
  def instance, do: @instance

  @impl true
  def init(config), do: {:ok, config}

  @impl true
  def handle_call(:ensure, _from, config) do
    timeout = Map.get(config, :ensure_timeout, @ensure_timeout)
    result = run_mutation(timeout, &ensure_locked(config, &1, nil))
    {:reply, strip(result), config}
  end

  def handle_call({:forward_ports, enabled, authorization, deadline}, {caller, _}, config) do
    request = {{caller, authorization}, deadline}
    remaining = deadline - System.monotonic_time(:millisecond)

    result =
      run_mutation(remaining, fn timeout ->
        with :ok <- authorize_forwarding(request) do
          if enabled, do: ensure_locked(config, timeout, request), else: disable_forwarding(config)
        end
      end)

    {:reply, strip(result), config}
  end

  def handle_call({:enroll_compose, prefix, authorization, deadline}, {caller, _}, config) do
    request = {caller, authorization}
    remaining = deadline - System.monotonic_time(:millisecond)

    result =
      run_mutation(remaining, fn _ -> enroll(config, prefix, request, deadline) end)

    {:reply, result, config}
  end

  defp run_mutation(timeout, fun) do
    case Mutations.run(timeout, fun) do
      {:ok, outcome} -> outcome
      :busy -> {:error, :busy}
    end
  end

  defp ensure_locked(config, timeout, forwarding) do
    if readiness = Map.get(config, :readiness), do: Readiness.clear(readiness)
    result = run_ensure(config, timeout, forwarding)

    with {:ok, %{snapshot: snapshot}} <- result,
         readiness when not is_nil(readiness) <- Map.get(config, :readiness) do
      Readiness.put(readiness, snapshot)
    end

    result
  end

  defp disable_forwarding(config) do
    case State.load(config.state, config.uid) |> state_error() do
      {:ok, %{forward_ports: true} = record} ->
        with :ok <- write_record(config, record, %{record | forward_ports: false}), do: {:ok, %{}}

      {:ok, _} ->
        {:ok, %{}}

      error ->
        error
    end
  end

  defp enroll(config, prefix, request, deadline) do
    with :ok <- authorize_enrollment(request, deadline),
         %{readiness: readiness} when not is_nil(readiness) <- config,
         {:ok, record} <- State.load(config.state, config.uid) |> enabled(),
         {:ok, snapshot} <- observe(config),
         :ok <- authorize_enrollment(request, deadline) do
      finish_enrollment(config, readiness, record, snapshot, prefix, request, deadline)
    else
      {:error, _} = error -> error
      _ -> {:error, :compose_unavailable}
    end
  end

  defp finish_enrollment(config, readiness, record, snapshot, prefix, request, deadline) do
    with {:ok, native} <- enable_compose(snapshot, deadline),
         snapshot = with_native(snapshot, native),
         {:ok, project, updated} <- Compose.reserve(record, snapshot, prefix, deadline),
         :ok <- authorize_enrollment(request, deadline),
         :ok <- commit_placement(config, readiness, updated, snapshot),
         :ok <- confirm_enrollment(readiness, project, deadline) do
      {:ok, %{"project" => project}}
    else
      {:error, reason} -> {:error, {:enrollment_started, reason}}
    end
  end

  defp commit_placement(config, readiness, record, snapshot) do
    # Clear the previous generation before the write. An ambiguous rename
    # can have landed, so no older snapshot may authorize subsequent creates.
    with :ok <- Readiness.clear(readiness),
         :ok <- State.write(config.state, config.uid, record) |> write_error() do
      Readiness.put(readiness, Map.put(snapshot, :compose_placements, record.compose_placements))
    else
      {:error, _} = error ->
        Readiness.invalidate(readiness)
        error
    end
  catch
    :exit, _ ->
      Readiness.invalidate(readiness)
      {:error, :state_unwritable}
  end

  defp confirm_enrollment(readiness, project, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, %{compose_placements: %{^project => :native}}} <-
           Readiness.check(readiness, remaining) do
      :ok
    else
      _ -> {:error, :compose_unavailable}
    end
  end

  defp authorize_enrollment({caller, %{scopes: scopes}} = entry, deadline)
       when is_pid(caller) and is_list(scopes) do
    cond do
      System.monotonic_time(:millisecond) >= deadline -> {:error, :busy}
      not Process.alive?(caller) -> {:error, :unauthorized}
      "runtime.write" not in scopes -> {:error, :unauthorized}
      Streams.invalid([entry], DateTime.utc_now()) != [] -> {:error, :unauthorized}
      true -> :ok
    end
  end

  defp authorize_enrollment(_, _), do: {:error, :unauthorized}

  defp authorize_forwarding(nil), do: :ok

  defp authorize_forwarding({entry, deadline}), do: authorize_enrollment(entry, deadline)

  defp enable_compose(snapshot, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      client = Incus.with_context(snapshot.target.client, RequestContext.new!(timeout: remaining))
      configure_compose(%{snapshot.target | client: client}, snapshot.shares, :enable)
    else
      {:error, :busy}
    end
  end

  defp strip({:ok, status}), do: {:ok, Map.delete(status, :snapshot)}
  defp strip(error), do: error

  defp run_ensure(config, timeout, forwarding) do
    lifetime = RequestContext.new!(timeout: timeout)
    Process.put({__MODULE__, :lifetime}, lifetime)

    try do
      ensure_with(config, lifetime, forwarding)
    after
      Process.delete({__MODULE__, :lifetime})
    end
  end

  defp ensure_with(config, lifetime, forwarding) do
    with {:ok, catalog} <- catalog(config),
         {:ok, record} <- State.load(config.state, config.uid) |> state_error(),
         {:ok, base} <- connect(config),
         base = Incus.with_context(base, lifetime),
         :ok <- ensure_project(base),
         {:ok, shares} <- shares(config),
         target = target(base),
         {:ok, existing} <- existing(target),
         spec = spec(catalog, shares),
         {:ok, range} <-
           Nested.ensure(target, spec, request_context: lifetime, dialer: probe_dialer(config))
           |> nested_error(),
         :ok <- align_devices(target, spec.devices),
         {:ok, native} <- Native.ensure(base, config[:native_template]),
         native <- Native.qualify_ports(base, native, shares, :enable),
         fingerprint = fingerprint(existing, record, catalog),
         ensured = %{
           enabled: true,
           project: @project,
           instance: @instance,
           catalog_id: catalog.id,
           fingerprint: fingerprint
         },
         scoped = %{target | native: native, client: Incus.with_context(target.client, lifetime)},
         {:ok, native, attrs} <- setup_compose(scoped, shares, record, existing),
         updated = Map.merge(attrs, ensured),
         updated = if(forwarding, do: Map.put(updated, :forward_ports, true), else: updated),
         :ok <- authorize_forwarding(forwarding),
         :ok <- write_record(config, record, updated) do
      {:ok,
       %{
         project: @project,
         instance: @instance,
         minimum: range.minimum,
         maximum: range.maximum,
         outdated: fingerprint != catalog.fingerprint,
         snapshot: snapshot(config, %{target | native: native}, range, shares, updated)
       }}
    end
  end

  defp setup_compose(target, shares, nil, nil) do
    case configure_compose(target, shares, :enable) do
      {:ok, qualified} -> {:ok, qualified, %{compose_default_native: true}}
      {:error, _} -> {:ok, target.native, %{}}
    end
  end

  defp setup_compose(target, shares, record, _existing) do
    attrs = record || %{}

    with {:ok, native} <- observe_compose(target, shares, attrs),
         do: {:ok, native, attrs}
  end

  # The engine image an existing engine came from: its recorded base image,
  # else docker.json's record. A new engine comes from the catalog's.
  defp fingerprint(nil, _record, catalog), do: catalog.fingerprint

  defp fingerprint(%{"config" => %{"volatile.base_image" => base}}, _record, _catalog)
       when is_binary(base),
       do: base

  defp fingerprint(_existing, %{fingerprint: recorded}, _catalog) when is_binary(recorded),
    do: recorded

  defp fingerprint(_existing, _record, catalog), do: catalog.fingerprint

  @doc """
  Observes the engine without changing anything: `{:ok, snapshot}` for a
  running, responding engine, else `{:error, state}` with `state` one of
  `:not_set_up`, `:invalid_state`, `:runtime_not_ready`, `:engine_missing`,
  `:engine_stopped`, `:engine_not_ready`, `:native_engine_not_ready` and
  `:native_shim_unavailable`.
  """
  @spec observe(config()) :: {:ok, map()} | {:error, atom()}
  def observe(config) do
    lifetime = RequestContext.new!(timeout: Map.get(config, :observe_timeout, @observe_timeout))

    with {:ok, %{enabled: true} = record} <- State.load(config.state, config.uid) |> enabled(),
         {:ok, base} <- connect(config),
         target = target(base),
         scoped = %{
           target
           | client: Incus.with_context(base, lifetime) |> Incus.project(@project)
         },
         :ok <- running(scoped),
         {:ok, range} <- readiness(target, lifetime, config),
         {:ok, shares} <- shares(config),
         {:ok, native} <-
           Native.observe(Incus.with_context(base, lifetime), config[:native_template]),
         native <-
           Native.qualify_ports(Incus.with_context(base, lifetime), native, shares, :observe),
         {:ok, native} <- observe_compose(%{scoped | native: native}, shares, record) do
      {:ok, snapshot(config, %{target | native: native}, range, shares, record)}
    end
  end

  defp observe_compose(target, shares, record) do
    if record[:compose_default_native] == true or Compose.enrolled?(record),
      do: configure_compose(target, shares, :observe),
      else: {:ok, target.native}
  end

  defp configure_compose(target, shares, operation) do
    base = Incus.project(target.client, "default")
    Native.compose(base, target.native, shares, operation)
  end

  defp with_native(snapshot, native) do
    target = %{snapshot.target | native: native}
    %{snapshot | target: target, capabilities: %{snapshot.capabilities | target: target}}
  end

  defp enabled({:ok, %{enabled: true} = record}), do: {:ok, record}
  defp enabled({:ok, _}), do: {:error, :not_set_up}
  defp enabled({:error, _}), do: {:error, :invalid_state}

  defp running(target) do
    case Incus.call(target.client, "GetInstance", %{"name" => target.instance}) do
      {:ok, %Response{metadata: %Model{data: %{"status" => "Running"}}}} -> :ok
      {:ok, %Response{metadata: %Model{data: %{"status" => _}}}} -> {:error, :engine_stopped}
      {:error, %Error{http_status: 404}} -> {:error, :engine_missing}
      _ -> {:error, :runtime_not_ready}
    end
  end

  defp readiness(target, lifetime, config) do
    case Nested.readiness(target, request_context: lifetime, dialer: probe_dialer(config)) do
      {:ok, range} -> {:ok, range}
      {:error, %Error{http_status: 404}} -> {:error, :engine_missing}
      _ -> {:error, :engine_not_ready}
    end
  end

  defp snapshot(config, target, range, shares, record) do
    expires_at = System.monotonic_time(:millisecond) + Map.get(config, :ttl, @ttl)

    %{
      target: target,
      dialer: dialer(config),
      shares: shares,
      compose_placements: Map.get(record, :compose_placements, %{}),
      compose_placement_store:
        if(record[:compose_default_native], do: {config.state, config.uid}),
      capabilities: %Capabilities{
        target: target,
        minimum: range.minimum,
        maximum: range.maximum,
        expires_at: expires_at
      }
    }
  end

  # --- Backend --------------------------------------------------------------

  @doc false
  def native_forwarding_context(config, deadline) do
    path = Configuration.ports_socket(config.state)
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         :ok <- Macus.PrivatePath.private_entry(path, config.uid, :socket),
         {:ok, base} <- connect(config),
         scoped = Incus.with_context(base, RequestContext.new!(timeout: remaining)),
         {:ok, shares} <- shares(config),
         {:ok, %Opsmaru.Containers.Native.Target{} = native} <-
           Native.observe(scoped, config[:native_template]),
         native <- Native.qualify_ports(scoped, native, shares, :observe),
         true <- Opsmaru.Containers.Native.Target.published_ports?(native) do
      {:ok, %{target: %{target(base) | native: native}, socket: path}}
    else
      _ -> {:error, :native_forwarding_unavailable}
    end
  end

  @doc false
  def forwarding_context(config, stream_timeout) do
    with {:ok, %EngineCatalog{loopback_tcp: true} = catalog} <- catalog(config),
         {:ok, base} <- connect(config),
         target = target(base),
         {:ok, instance} <- existing(target),
         {:ok, identity} <- forwarding_identity(instance, catalog.fingerprint) do
      connection =
        %{target.client.connection | stream_timeout: stream_timeout}
        |> Map.put(:websocket_backpressure, true)

      target = %{target | client: %{target.client | connection: connection}}

      {:ok,
       %{
         identity: identity,
         target: target,
         dialer: probe_dialer(config),
         helper: catalog.helper_path
       }}
    else
      {:ok, %EngineCatalog{}} -> {:error, :engine_unsupported}
      {:ok, _} -> {:error, :engine_not_ready}
      {:error, _} = error -> error
    end
  end

  @doc false
  def confirm_forwarding_context(%{target: target, identity: {base, _, _} = identity}, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         request <- RequestContext.new!(timeout: remaining),
         scoped <- %{target | client: Incus.with_context(target.client, request)},
         {:ok, instance} <- existing(scoped),
         {:ok, ^identity} <- forwarding_identity(instance, base) do
      :ok
    else
      _ -> {:error, :engine_changed}
    end
  end

  defp forwarding_identity(
         %{
           "status" => "Running",
           "config" => %{
             "volatile.base_image" => base,
             "volatile.uuid" => uuid,
             "volatile.uuid.generation" => generation
           }
         },
         base
       )
       when is_binary(uuid) and byte_size(uuid) > 0 and is_binary(generation) and
              byte_size(generation) > 0,
       do: {:ok, {base, uuid, generation}}

  defp forwarding_identity(%{"status" => "Running"}, _), do: {:error, :engine_unsupported}
  defp forwarding_identity(_, _), do: {:error, :engine_not_ready}

  @doc false
  def connection(config) do
    socket =
      Map.get_lazy(config, :incus_socket, fn -> Configuration.incus_socket(config.state) end)

    owner = {:macus, config.owner_key}
    connection = Connection.unix!(socket, owner: owner)

    context =
      Context.new!(
        owner: owner,
        identity: {:macus, :docker},
        ready?: fn -> match?({:ok, _}, File.lstat(socket)) end
      )

    {connection, context}
  end

  defp connect(config) do
    {connection, context} = connection(config)

    case Incus.connect(connection, context) do
      {:ok, client} -> {:ok, client}
      {:error, _} -> {:error, :runtime_not_ready}
    end
  rescue
    _ -> {:error, :runtime_not_ready}
  end

  # The base client without the request context, as targets keep it.
  defp connected(client),
    do: %{client | connection: %{client.connection | request_context: nil}}

  defp target(base),
    do: %Target{client: base |> connected() |> Incus.project(@project), instance: @instance}

  # The exec bridge dialer for the helper the pinned engine image installs.
  defp dialer(config) do
    Map.get_lazy(config, :dialer, fn ->
      case catalog(config) do
        {:ok, catalog} -> Macus.Docker.Dialer.dialer(catalog.helper_path, config[:readiness])
        {:error, _} -> Macus.Docker.Dialer.dialer(nil, config[:readiness])
      end
    end)
  end

  # Lifecycle and readiness probes report their own dial failures; only
  # client requests (the snapshot's dialer) invalidate readiness.
  defp probe_dialer(config), do: Macus.Docker.Dialer.probe(dialer(config))

  defp catalog(config) do
    loader = Map.get(config, :catalog, &EngineCatalog.current/0)

    case loader.() do
      {:ok, %EngineCatalog{} = catalog} -> {:ok, catalog}
      _ -> {:error, :unavailable}
    end
  end

  defp shares(config) do
    loader = Map.get(config, :shares, fn -> runtime_shares(config) end)

    case loader.() do
      {:ok, shares} when is_list(shares) -> {:ok, shares}
      _ -> {:error, :runtime_not_ready}
    end
  end

  @doc false
  # The shares of the runtime configuration, read from the private Swift
  # socket.
  def runtime_shares(config) do
    with {:ok, client} <- Macus.Runtime.Client.new(config.state, config.uid),
         {:ok, %{status: 200, body: body}} <-
           Macus.Runtime.Client.request(client, "GET", "/v1/runtime/config", "",
             timeout_ms: 5_000
           ),
         {:ok, %{"shares" => shares}} <- Jason.decode(body) do
      {:ok, Shares.parse(shares)}
    else
      _ -> {:error, :runtime_not_ready}
    end
  end

  # Library errors as the owner route reports them: an outcome Incus did
  # not confirm is `:uncertain` (the next ensure reads the instance), a
  # failed operation `:operation_failed`, an instance another feature owns
  # `:foreign_instance`; the engine's own answers pass through.
  defp nested_error({:ok, range}), do: {:ok, range}
  defp nested_error({:error, %Error{kind: :uncertain}}), do: {:error, :uncertain}
  defp nested_error({:error, %Error{kind: :operation_failed}}), do: {:error, :operation_failed}

  defp nested_error({:error, %Error{http_status: status}}) when status in 500..599,
    do: {:error, :uncertain}

  defp nested_error({:error, %Error{}}), do: {:error, :runtime_not_ready}
  defp nested_error({:error, reason}), do: {:error, reason}

  defp state_error({:ok, record}), do: {:ok, record}
  defp state_error({:error, _}), do: {:error, :invalid_state}

  defp write_error(:ok), do: :ok
  defp write_error(_), do: {:error, :state_unwritable}

  defp write_record(config, previous, record) do
    result = State.write(config.state, config.uid, record) |> write_error()

    if Map.get(previous || %{}, :forward_ports, false) != Map.get(record, :forward_ports, false) do
      Forwarding.invalidate()
    end

    result
  end

  defp spec(catalog, shares) do
    %Spec{
      source: EngineCatalog.spec_source(catalog),
      profiles: ["default"],
      config: %{"boot.autostart" => "true"},
      devices: Shares.devices(shares)
    }
  end

  # --- Project --------------------------------------------------------------

  defp ensure_project(base) do
    case Incus.call(base, "GetProject", %{"name" => @project}) do
      {:ok, %Response{}} ->
        :ok

      {:error, %Error{http_status: 404}} ->
        create_project(base)

      _ ->
        {:error, :runtime_not_ready}
    end
  end

  defp create_project(base) do
    body = %{
      "name" => @project,
      "description" => "Macus Docker engine",
      "config" => @project_config
    }

    case Incus.call(base, "CreateProject", %{}, body: body) do
      {:ok, %Response{} = response} ->
        settle(base, response, fn -> project_exists(base) end)

      {:error, %Error{http_status: 409}} ->
        :ok

      # The create may have been applied: observe instead of replaying.
      {:error, _} ->
        project_exists(base)
    end
  end

  defp project_exists(base) do
    case Incus.call(base, "GetProject", %{"name" => @project}) do
      {:ok, %Response{}} -> :ok
      _ -> {:error, :uncertain}
    end
  end

  # --- Engine ---------------------------------------------------------------

  defp existing(%Target{} = target) do
    case Incus.call(scoped(target), "GetInstance", %{"name" => target.instance}) do
      {:ok, %Response{metadata: %Model{data: instance}}} -> {:ok, instance}
      {:error, %Error{http_status: 404}} -> {:ok, nil}
      _ -> {:error, :runtime_not_ready}
    end
  end

  # The engine's share devices follow the configured shares: missing ones
  # are added, changed ones replaced and removed shares' devices dropped.
  # Other devices are left as they are.
  defp align_devices(%Target{} = target, wanted) do
    client = scoped(target)

    with {:ok, %Response{metadata: %Model{data: instance}}} <-
           Incus.call(client, "GetInstance", %{"name" => target.instance}) do
      current = Map.get(instance, "devices", %{})

      ours =
        for {name, device} <- current,
            share_device?(name),
            into: %{},
            do: {name, device}

      if ours == wanted do
        :ok
      else
        devices = current |> Map.drop(Map.keys(ours)) |> Map.merge(wanted)

        case Incus.call(client, "UpdateInstance", %{"name" => target.instance},
               body: Map.put(instance, "devices", devices)
             ) do
          {:ok, %Response{} = response} ->
            settle(client, response, fn -> devices_confirmed(client, target, wanted) end)

          _ ->
            {:error, :devices_not_updated}
        end
      end
    else
      _ -> {:error, :runtime_not_ready}
    end
  end

  # After an unconfirmed update: done only if the engine now carries
  # exactly the wanted share devices.
  defp devices_confirmed(client, target, wanted) do
    case Incus.call(client, "GetInstance", %{"name" => target.instance}) do
      {:ok, %Response{metadata: %Model{data: %{"devices" => devices}}}} when is_map(devices) ->
        ours = for {name, device} <- devices, share_device?(name), into: %{}, do: {name, device}
        if ours == wanted, do: :ok, else: {:error, :uncertain}

      _ ->
        {:error, :uncertain}
    end
  end

  defp share_device?(name), do: String.starts_with?(name, "macus-share-")

  # The engine client with this call's request context (the target keeps
  # none, so the relay's stream deadline bounds streams instead).
  defp scoped(%Target{client: client}) do
    case Process.get({__MODULE__, :lifetime}) do
      nil -> client
      lifetime -> Incus.with_context(client, lifetime)
    end
  end

  defp settle(client, %Response{type: "async"} = response, observe) do
    with {:ok, operation} <- Operation.from_response(client, response),
         {:ok, _} <- Operation.wait(operation, timeout: 60_000) do
      :ok
    else
      {:error, %Error{kind: :operation_failed}} -> {:error, :operation_failed}
      _ -> observe.()
    end
  end

  defp settle(_client, %Response{}, _observe), do: :ok
end
