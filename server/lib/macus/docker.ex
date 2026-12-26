defmodule Macus.Docker do
  @moduledoc """
  The Docker Engine API on the gateway (`add-docker-engine`), and the host
  policy `opsmaru_containers` calls for every Docker request
  (`Opsmaru.Containers.Host`).

  Docker is served only while the gateway runs on `teals`
  (`Macus.Gateway.Config`), at Docker's own paths: `/_ping`, versioned
  `/vX.Y/...`, and BuildKit's `/grpc` and `/session`
  (`docker_path?/1`). Every request comes from an enrolled client
  certificate with the `docker` scope (`Macus.Docker.Peer`), resolved by
  the gateway before the library sees it, and only once the readiness
  cache (`Macus.Docker.Readiness`) holds a fresh snapshot of a running
  engine.

  ## Host callbacks

    * `context/1` builds the request's context from the readiness
      snapshot: the peer as identity, the engine target, the exec bridge
      dialer and the capabilities. A request without a resolved peer is
      refused.
    * `authorize/2` allows any route for a resolved Docker peer: the scope
      grants the whole Docker Engine API on this one engine.
    * `map_bind_source/2` maps a bind source through the configured shares
      to its guest path (`Macus.Docker.Shares`).

  ## Processes

  `child_specs/1` returns one supervisor (`Macus.Docker.Supervisor`) when
  the gateway serves on `teals`, and nothing otherwise. A Docker failure
  never stops the server.
  """

  @behaviour Opsmaru.Containers.Host

  alias Macus.Docker.{Peer, Readiness, Shares}
  alias Opsmaru.Containers.{Context, Native}
  alias Opsmaru.Containers.Docker.Capabilities
  alias Opsmaru.Containers.Native.NetworkRegistry
  alias Opsmaru.Containers.Nested.Target
  alias Opsmaru.Incus

  @registry Macus.Docker.Relays
  @http_stream_timeout 300_000
  @follow_timeout 86_400_000
  @transfer_timeout 3_600_000
  @versioned ~r/\A\/v[0-9]+\.[0-9]+(\/|\z)/

  @doc "The Docker relay registry the gateway cancels revoked peers through."
  @spec registry() :: atom()
  def registry, do: @registry

  @doc """
  How long an ordinary Docker response may last, in ms, as options of
  `Opsmaru.Containers.Docker.Plug`. The library picks the one that applies:

    * `:follow_timeout`, 24 hours: followed logs, events, streaming stats and
      container wait, which have no end of their own;
    * `:transfer_timeout`, 1 hour: image pull, push, load and save, a classic
      build, and container export and archive;
    * `:stream_timeout`, 5 minutes: everything else. It includes every create,
      so it also bounds how long one holds the lock of
      `Macus.Docker.Mutations`.
  """
  @spec response_limits() :: keyword(pos_integer())
  def response_limits do
    [
      stream_timeout: @http_stream_timeout,
      follow_timeout: @follow_timeout,
      transfer_timeout: @transfer_timeout
    ]
  end

  @doc "Whether a request path is one of Docker's (design decision 1)."
  @spec docker_path?(String.t()) :: boolean()
  def docker_path?(path) when is_binary(path) do
    path in ["/_ping", "/grpc", "/session"] or Regex.match?(@versioned, path)
  end

  def docker_path?(_path), do: false

  @doc "The Docker processes for a serving gateway: none unless it runs on `teals`."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(%Macus.Gateway{config: %{transport: :teals}} = gateway),
    do: [Supervisor.child_spec({Macus.Docker.Supervisor, gateway}, restart: :temporary)]

  def child_specs(_gateway), do: []

  @doc "Whether Docker is served now: a gateway on `teals` with its supervisor running."
  @spec serving?() :: boolean()
  def serving?, do: Macus.Gateway.transport() == :teals and running?()

  defp running?, do: is_pid(Process.whereis(Macus.Docker.Supervisor))

  @doc """
  Admits a Docker request from the certificate its TLS handshake proved:
  `{:ok, peer}` for an enrolled certificate with the `docker` scope and a
  fresh engine snapshot, else `{:error, status, message}` for a
  Docker-shaped refusal before the library (403 for a missing or
  wrongly-scoped certificate, 503 naming the engine's state, or
  "docker unavailable" once the Docker supervisor has stopped), or
  `:not_served` when the gateway is not on `teals` and the request should
  get the gateway's unknown-path answer.
  """
  @spec admit(binary() | nil, keyword()) ::
          {:ok, Peer.t()} | {:error, pos_integer(), String.t()} | :not_served
  def admit(der, opts \\ []) do
    dispatched? = Keyword.get_lazy(opts, :serving?, fn -> Macus.Gateway.transport() == :teals end)

    with {:serving, true} <- {:serving, dispatched?},
         {:ok, store} <- Macus.Proxy.store(),
         {:ok, peer} <- Peer.resolve(store, der, DateTime.utc_now()),
         {:running, true} <- {:running, Keyword.get_lazy(opts, :running?, &running?/0)},
         {:ok, _snapshot} <- Readiness.check(Readiness, Keyword.get(opts, :timeout, 5_000)) do
      {:ok, peer}
    else
      {:serving, false} ->
        :not_served

      # The Docker supervisor gave up (design decision 10): Docker alone is
      # down, and says so.
      {:running, false} ->
        {:error, 503, describe(:unavailable)}

      :error ->
        {:error, 503, describe(:unavailable)}

      {:error, :forbidden} ->
        {:error, 403, "client certificate is not enrolled for Docker (docker scope required)"}

      {:error, :unauthenticated} ->
        {:error, 403, "Docker requires an enrolled client certificate with the docker scope"}

      {:error, state} ->
        {:error, 503, describe(state)}
    end
  end

  # --- Host -----------------------------------------------------------------

  @impl true
  def context(%{host_peer: %Peer{} = peer} = request) do
    case Readiness.current() do
      {:ok, snapshot, fresh?} ->
        placements = Map.get(snapshot, :compose_placements, %{})
        {target, capabilities} = request_target(request, snapshot, fresh?)

        {:ok,
         %Context{
           identity: peer,
           target: target,
           dialer: snapshot.dialer,
           compose_placements:
             if(Map.get(snapshot, :compose_placement_store) != nil or map_size(placements) > 0,
               do: placements
             ),
           capabilities: capabilities,
           ready?: fresh?
         }}

      :none ->
        {:error, :engine_not_ready}
    end
  end

  def context(_request), do: {:error, :unauthenticated}

  # A cold image handoff can be quiet until conversion exits. The pinned
  # Incus client also bounds each exec channel read by its connection timeout.
  # Let the finite exec lifetime govern those reads. A fresh Compose create
  # also keeps its observed API range available for event admission after the
  # handoff. The HTTP adapter still bounds or cancels the actual operation.
  defp request_target(
         %{method: "POST", route: %{"path" => "/containers/create"}},
         %{
           target: %Target{client: %Incus{} = client, native: %Native.Target{} = native} = target,
           capabilities: %Capabilities{target: target} = capabilities
         },
         true
       ) do
    case Capabilities.range(capabilities, target) do
      {:ok, _range} ->
        connection = %{client.connection | timeout: client.connection.stream_timeout}
        target = %{target | client: %{client | connection: connection}}
        capabilities = %{capabilities | target: target}

        if native.events? do
          {target,
           %{
             capabilities
             | expires_at: System.monotonic_time(:millisecond) + @http_stream_timeout
           }}
        else
          {target, capabilities}
        end

      {:error, _} ->
        {target, capabilities}
    end
  end

  defp request_target(_, %{target: target, capabilities: capabilities}, _fresh?),
    do: {target, capabilities}

  @impl true
  def authorize(%Context{identity: %Peer{}}, _request), do: :allow
  def authorize(_context, _request), do: :deny

  @impl true
  def place_compose(%Context{identity: %Peer{}}, project, deadline) do
    case Readiness.current() do
      {:ok, snapshot, true} -> Macus.Docker.Engine.place_compose(snapshot, project, deadline)
      _ -> {:error, 503, "Could not confirm Compose placement while Docker is unavailable"}
    end
  end

  @impl true
  def select_engine(
        %Context{compose_placements: placements, target: %Target{native: native}},
        %{compose_project: project}
      )
      when is_map(placements) do
    with :native <- Map.get(placements, project),
         %Native.Target{
           network_registry: %NetworkRegistry{},
           storage_pool: pool,
           host_gateway: gateway,
           events?: true
         }
         when is_binary(pool) and is_binary(gateway) <- native do
      :native
    else
      _ -> :nested
    end
  end

  def select_engine(
        %Context{target: %Target{native: %Native.Target{} = target}},
        %{route: %{"path" => "/containers/create"}, body: body} = request
      )
      when is_map(body) do
    with false <- compose?(body),
         false <- Map.has_key?(URI.decode_query(Map.get(request, :query, "")), "platform"),
         :ok <- Native.eligibility(body, target) do
      :native
    else
      _ -> :nested
    end
  end

  def select_engine(_context, _request), do: :nested

  @impl true
  def ports_changed(_context, _id, _ports), do: Macus.Docker.Forwarding.native_changed()

  # The library and dockerd match body field names case-insensitively.
  defp compose?(body) do
    Enum.any?(body, fn {field, value} ->
      is_binary(field) and String.downcase(field) == "labels" and is_map(value) and
        Map.has_key?(value, "com.docker.compose.project")
    end)
  end

  @impl true
  def map_bind_source(%Context{identity: %Peer{}}, source) do
    case Readiness.current() do
      {:ok, %{shares: shares}, _fresh?} -> Shares.map_source(shares, source)
      _ -> :deny
    end
  end

  def map_bind_source(_context, _source), do: :deny

  @doc """
  A Docker-shaped message for a readiness state, for the 503 the gateway
  answers before the library when the engine is not ready.
  """
  @spec describe(atom()) :: String.t()
  def describe(:not_set_up), do: "docker not set up: run macus docker setup"
  def describe(:runtime_not_ready), do: "runtime not ready: run macus start"
  def describe(:engine_missing), do: "engine missing: run macus docker setup"
  def describe(:engine_stopped), do: "engine stopped: run macus docker setup to start it"
  def describe(:engine_not_ready), do: "engine not ready"

  def describe(:native_engine_not_ready),
    do: "native Docker project not ready: run macus docker setup"

  def describe(:native_shim_unavailable),
    do: "native Docker init shim unavailable: repair or reinstall the Macus package"

  def describe(:compose_unavailable),
    do: "native Compose target unavailable: check the exOS workload project and shim"

  def describe(:invalid_state),
    do: "docker state is unreadable: the server store (server/macus.db) is unavailable"

  def describe(:unavailable), do: "docker unavailable"
  def describe(_state), do: "docker unavailable"
end
