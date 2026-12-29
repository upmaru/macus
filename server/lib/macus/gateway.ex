defmodule Macus.Gateway do
  @moduledoc """
  The public HTTPS listener and its private state under `<state-dir>/server/`.

  ## Serving

  The listener starts only when the release is told to serve,

      config :macus, Macus.Gateway,
        serve: true,
        expected_revision: "<the Swift component's source revision>",
        owner_uid: 501

  which `config/runtime.exs` sets from `MACUS_SERVE=1` and
  `MACUS_EXPECTED_REVISION` in production. `owner_uid` defaults to the
  user running the server. `PHX_SERVER` and `PORT` enable nothing, and
  without `serve` the application opens no listener and touches no state.

  ## Preflight

  Before anything listens, `prepare/1` checks, in order and without
  contacting either private Swift socket:

  1. the build: its source revision is known and equals the expected one,
     and the loaded `:opsmaru_incus` is the locked version (`Macus.Build`);
  2. the state directory: an existing directory of the owner that nobody
     else can write, below safe ancestors (Swift creates it);
  3. the gateway directory `<state-dir>/server`: owner-private (0700),
     created only when absent;
  4. the listener configuration (`Macus.Gateway.Config`);
  5. the TLS identity (`Macus.Gateway.Certificate`). The default identity
     is generated once, only when neither file exists and no endpoint was
     ever published; an incomplete or vanished identity is an error, never
     silently replaced.

  Any failure stops the application from starting, so there is no
  fallback to cleartext, another address or another identity.

  ## Listener

  One Cowboy TLS listener on the configured address and port, on OTP
  `:ssl` or, with `"transport": "teals"`, on `teals` (`Macus.Gateway.Teals`):
  TLS 1.3 only, HTTP/1.1, and any client certificate collected without being
  trusted (no acceptable-CA names are sent, or Go clients would withhold
  self-signed certificates). Trust is decided per request by
  `Macus.Proxy.Host` and bearer verification, not by the handshake. An
  occupied port fails startup; ranch's `SO_REUSEADDR` does not let it share
  an address another socket is listening on.

  Every request enters `Opsmaru.Incus.Gateway.CowboyHandler`, which
  switches native SFTP/NBD upgrades under `/1.0` to the shared raw tunnel
  after `Macus.Proxy` host policy, and hands all other requests (native
  HTTP and WebSockets, `/runtime`, `/mcp`) to `MacusWeb.Endpoint`. On
  `teals`, `Macus.Gateway.DockerHandler` sits between them and takes the
  Docker Engine API paths (`Macus.Docker`). The libraries open no listener
  of their own.

  Cowboy's idle limit, 60 s without a byte in either direction, closes a
  connection whose response goes quiet or whose request stops arriving. An
  admitted Docker request has its own deadline instead
  (`Macus.Gateway.DockerIdle`).

  ## Endpoint metadata

  Once listening, the gateway atomically replaces the owner-private
  `<state-dir>/server/endpoint.json`:

      {
        "schema_version": 1,
        "url": "https://127.0.0.1:8443",
        "addresses": ["127.0.0.1:8443"],
        "listen": "127.0.0.1:8443",
        "certificate": "-----BEGIN CERTIFICATE-----...",
        "certificate_fingerprint": "<sha256 hex>",
        "pid": "12345",
        "started_at": "2026-11-18T10:00:00Z",
        "build": {
          "version": "0.1.0",
          "revision": "<source revision>",
          "opsmaru_incus": {"version": "0.2.3", "checksum": "<hex>"}
        }
      }

  Clients pin `certificate` and compare `build` with their own identity.
  A stopped server leaves its last metadata in place; liveness is proved by
  connecting. Each state directory has its own metadata, so an isolated
  state never replaces the default one.
  """

  require Logger

  alias Macus.{Build, Configuration, PrivatePath}
  alias Macus.Gateway.{Certificate, Config}
  @listener __MODULE__.Listener
  @current {__MODULE__, :current}
  @metadata "endpoint.json"

  @enforce_keys [:state, :uid, :config, :certificate, :build]
  defstruct @enforce_keys ++ [:teals]

  @type t :: %__MODULE__{
          state: Configuration.t(),
          uid: non_neg_integer(),
          config: Config.t(),
          certificate: Certificate.t(),
          build: Build.identity(),
          teals: Teals.Config.t() | nil
        }

  @doc """
  The gateway children for the application supervisor: none unless serving,
  otherwise the listener and the endpoint publisher, after a successful
  preflight.
  """
  @spec children() :: {:ok, [Supervisor.child_spec() | {module(), term()}]} | {:error, term()}
  def children do
    with {:ok, gateway} <- serving(), do: {:ok, children(gateway)}
  end

  @doc "The listener and endpoint publisher for a prepared gateway; none for `nil`."
  @spec children(t() | nil) :: [Supervisor.child_spec() | {module(), term()}]
  def children(nil), do: []
  def children(%__MODULE__{} = gateway), do: [listener(gateway), {__MODULE__.Publisher, gateway}]

  @doc """
  The prepared gateway when the release is told to serve, after a
  successful preflight; `{:ok, nil}` when not serving.
  """
  @spec serving() :: {:ok, t() | nil} | {:error, term()}
  def serving do
    env = Application.get_env(:macus, __MODULE__, [])

    if Keyword.get(env, :serve, false) == true do
      with {:ok, state} <- Configuration.new(Application.get_env(:macus, :state_dir)),
           {:ok, uid} <- owner_uid(env) do
        with {:ok, gateway} <-
               prepare(
                 state: state,
                 uid: uid,
                 expected_revision: Keyword.get(env, :expected_revision),
                 now: DateTime.utc_now()
               ) do
          __MODULE__.Teals.report_unverifiable(gateway)
          {:ok, gateway}
        end
      end
    else
      {:ok, nil}
    end
  end

  defp owner_uid(env) do
    case Keyword.get(env, :owner_uid) do
      uid when is_integer(uid) and uid >= 0 -> {:ok, uid}
      nil -> process_uid()
      _ -> {:error, :invalid_owner}
    end
  end

  defp process_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output |> String.trim() |> String.to_integer()}
      _ -> {:error, :invalid_owner}
    end
  rescue
    _ -> {:error, :invalid_owner}
  end

  @doc """
  Runs the serving preflight (see the module documentation). Options:
  `:state` (`Macus.Configuration`), `:uid`, `:expected_revision`, `:now`.
  """
  @spec prepare(keyword()) :: {:ok, t()} | {:error, term()}
  def prepare(opts) do
    %Configuration{} = state = Keyword.fetch!(opts, :state)
    uid = Keyword.fetch!(opts, :uid)
    now = Keyword.fetch!(opts, :now)

    with :ok <- Build.check(Keyword.get(opts, :expected_revision)),
         :ok <- state_dir(state.state_dir, uid),
         :ok <- gateway_dir(Configuration.gateway_dir(state), uid),
         {:ok, config} <- Config.load(state, uid),
         :ok <- default_identity(state, config, now),
         {:ok, certificate} <- Certificate.load(config, uid, config.host, now),
         {:ok, teals} <- teals(config) do
      {:ok,
       %__MODULE__{
         state: state,
         uid: uid,
         config: config,
         certificate: certificate,
         build: Build.identity(),
         teals: teals
       }}
    end
  end

  # On `teals` the same files must also be usable by rustls; a key it
  # cannot serve fails the preflight instead of falling back to `ssl`.
  defp teals(%Config{transport: :teals, certfile: certfile, keyfile: keyfile}),
    do: Macus.Gateway.Teals.config(certfile, keyfile)

  defp teals(%Config{}), do: {:ok, nil}

  defp state_dir(path, uid) do
    real = PrivatePath.system_alias(path)

    case File.lstat(real) do
      {:ok, %File.Stat{type: :directory, uid: ^uid, mode: mode}} ->
        if Bitwise.band(mode, 0o022) == 0 and
             PrivatePath.safe_ancestors(Path.dirname(real), uid) == :ok,
           do: :ok,
           else: {:error, :unsafe_state}

      {:error, :enoent} ->
        {:error, :missing_state}

      _ ->
        {:error, :unsafe_state}
    end
  end

  defp gateway_dir(path, uid) do
    case PrivatePath.private_dir(path, uid) do
      :ok ->
        :ok

      {:error, :enoent} ->
        with :ok <- mkdir(path),
             :ok <- PrivatePath.private_dir(path, uid) do
          :ok
        else
          _ -> {:error, :unsafe_state}
        end

      {:error, :unsafe} ->
        {:error, :unsafe_state}
    end
  end

  defp mkdir(path) do
    case :file.make_dir(path) do
      :ok -> File.chmod(path, 0o700)
      {:error, :eexist} -> :ok
      error -> error
    end
  end

  defp default_identity(_state, %Config{default_identity: false}, _now), do: :ok

  defp default_identity(state, %Config{certfile: certfile, keyfile: keyfile}, now) do
    case {exists?(certfile), exists?(keyfile), exists?(metadata_path(state))} do
      {true, true, _} ->
        :ok

      {false, false, false} ->
        case Certificate.generate(certfile, keyfile, now) do
          :ok -> :ok
          {:error, _} -> {:error, :identity_unwritable}
        end

      {false, false, true} ->
        {:error, :identity_missing}

      _ ->
        {:error, :identity_incomplete}
    end
  end

  defp exists?(path), do: match?({:ok, _}, File.lstat(path))

  # TCP keepalive ends the connection of a client that vanished without
  # closing it. A quiet Docker stream needs that: it may stay silent for 24
  # hours and nothing is sent to the client. The shared gateway finds a
  # vanished WebSocket client sooner, with its own pings (`Macus.Proxy`).
  # Accepted sockets take over these options:
  # a probe every 30 s, and the end after 6 without an answer. They don't
  # take over an idle time (`TCP_KEEPALIVE`), so the first probe follows
  # after the system's default of 2 hours. The raw options are macOS's
  # `TCP_KEEPINTVL` and `TCP_KEEPCNT`, which OTP names only since 28.
  @keepalive [
    {:keepalive, true},
    {:raw, 6, 0x101, <<30::native-32>>},
    {:raw, 6, 0x102, <<6::native-32>>}
  ]

  @doc "The Ranch listener child for a prepared gateway."
  @spec listener(t()) :: Supervisor.child_spec()
  def listener(%__MODULE__{config: %Config{transport: :teals} = config, teals: %{} = teals}) do
    transport = %{
      num_acceptors: 8,
      max_connections: 1024,
      connection_type: :supervisor,
      socket_opts: [ip: config.bind_ip, port: config.port, config: teals] ++ @keepalive
    }

    # Cowboy reads the client certificate only from `:ssl` sockets; the
    # teals stream handler gives every request the one the handshake
    # accepted, and turns half-close off for WebSockets.
    # `Macus.Gateway.TealsHttp` keeps half-close for raw tunnels only, so a
    # client's close_notify ends an ordinary HTTP connection at once.
    # `Macus.Gateway.DockerIdle` lets a Docker request be silent for longer
    # than the idle limit.
    protocol =
      Map.put(protocol(:teals), :stream_handlers, [
        Teals.Cowboy.StreamHandler,
        Macus.Gateway.TealsHttp,
        Macus.Gateway.DockerIdle,
        :cowboy_stream_h
      ])

    @listener
    |> :ranch.child_spec(Teals.Ranch, transport, :cowboy_clear, protocol)
    |> Supervisor.child_spec(id: @listener)
  end

  def listener(%__MODULE__{config: config, certificate: certificate}) do
    transport = %{
      num_acceptors: 8,
      max_connections: 1024,
      connection_type: :supervisor,
      socket_opts:
        [
          ip: config.bind_ip,
          port: config.port,
          certfile: String.to_charlist(config.certfile),
          keyfile: String.to_charlist(config.keyfile),
          # OTP needs a CA list to request a client certificate; the
          # verify_fun accepts any certificate and none of these names is
          # advertised, so the list only satisfies that requirement.
          cacerts: [certificate.der],
          certificate_authorities: false,
          verify: :verify_peer,
          fail_if_no_peer_cert: false,
          verify_fun: {&__MODULE__.collect_peer/3, nil},
          versions: [:"tlsv1.3"],
          alpn_preferred_protocols: ["http/1.1"]
        ] ++ @keepalive
    }

    @listener
    |> :ranch.child_spec(:ranch_ssl, transport, :cowboy_tls, protocol(:ssl))
    |> Supervisor.child_spec(id: @listener)
  end

  # Cowboy's idle limit (60 s) counts received bytes only unless told
  # otherwise, which would cut off any response that takes longer to send.
  # With this it counts bytes in either direction.
  defp protocol(transport) do
    %{
      env: %{dispatch: dispatch(transport)},
      connection_type: :supervisor,
      dynamic_buffer: false,
      reset_idle_timeout_on_send: true
    }
  end

  defp dispatch(transport),
    do:
      :cowboy_router.compile([
        {:_, [{:_, Opsmaru.Incus.Gateway.CowboyHandler, handler(transport)}]}
      ])

  @doc false
  # Native raw upgrades through the shared gateway. On `teals`, Docker's
  # paths go through `Macus.Gateway.DockerHandler`; everything else goes
  # through the Phoenix endpoint. Docker routes are absent on `ssl`.
  def handler(transport \\ :ssl)

  def handler(:teals) do
    %{
      gateway: {Macus.Proxy, :gateway, []},
      fallback: {Macus.Gateway.DockerHandler, Macus.Gateway.DockerHandler.options()}
    }
  end

  def handler(_transport) do
    %{
      gateway: {Macus.Proxy, :gateway, []},
      fallback: {Plug.Cowboy.Handler, {MacusWeb.Endpoint, []}}
    }
  end

  @doc "The TLS implementation the running gateway listens with, or nil."
  @spec transport() :: Config.transport() | nil
  def transport do
    case current() do
      %__MODULE__{config: config} -> config.transport
      nil -> nil
    end
  end

  @doc false
  # Collects any client certificate; it is trusted only by later checks.
  def collect_peer(_certificate, {:bad_cert, _reason}, state), do: {:valid, state}
  def collect_peer(_certificate, {:extension, _extension}, state), do: {:unknown, state}
  def collect_peer(_certificate, _event, state), do: {:valid, state}

  @doc "The listening port of the running listener."
  @spec port() :: :inet.port_number()
  def port, do: :ranch.get_port(@listener)

  @spec metadata_path(Configuration.t()) :: String.t()
  def metadata_path(%Configuration{} = state),
    do: Path.join(Configuration.gateway_dir(state), @metadata)

  @doc "Atomically publishes the endpoint metadata of a listening gateway."
  @spec publish(t(), DateTime.t()) :: :ok | {:error, :unwritable}
  def publish(%__MODULE__{} = gateway, now) do
    %{config: config, certificate: certificate, build: build} = gateway

    metadata = %{
      "schema_version" => 1,
      "url" => config.url,
      "addresses" => [config.address],
      "listen" => listen_address(config),
      "certificate" => certificate.pem,
      "certificate_fingerprint" => certificate.fingerprint,
      "pid" => System.pid(),
      "started_at" => now |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "build" => %{
        "version" => build.version,
        "revision" => build.revision,
        "opsmaru_incus" => %{
          "version" => build.opsmaru_incus.version,
          "checksum" => build.opsmaru_incus.checksum
        }
      }
    }

    PrivatePath.replace(metadata_path(gateway.state), Jason.encode_to_iodata!(metadata))
  end

  defp listen_address(%Config{bind_ip: ip, port: port}) do
    host = ip |> :inet.ntoa() |> to_string()
    if tuple_size(ip) == 8, do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  @doc "The running gateway, or nil when not serving."
  @spec current() :: t() | nil
  def current, do: :persistent_term.get(@current, nil)

  @doc """
  Whether a gateway is serving with its published identity. The default
  readiness check for the operations host (`Macus.MCP.IncusHost`).
  """
  @spec serving?() :: boolean()
  def serving?, do: match?(%__MODULE__{}, current())

  @doc false
  def put_current(gateway), do: :persistent_term.put(@current, gateway)

  @doc false
  def clear_current, do: :persistent_term.erase(@current)

  @doc """
  The public native identity of the running gateway for `Macus.Proxy`:
  origin, advertised addresses and the leaf certificate.
  """
  @spec identity() :: keyword() | nil
  def identity do
    case current() do
      %__MODULE__{config: config, certificate: certificate} ->
        [origin: config.url, addresses: [config.address], certificate: certificate.pem]

      nil ->
        nil
    end
  end

  @doc """
  The shared gateway identity scope of the running gateway
  (`Macus.Gateway.Config.identity_scope/1`), or nil when not serving.
  """
  @spec identity_scope() :: :local | :public | nil
  def identity_scope do
    case current() do
      %__MODULE__{config: config} -> Config.identity_scope(config)
      nil -> nil
    end
  end

  @doc "A one-line explanation of a preflight failure for the server log."
  @spec describe(term()) :: String.t()
  def describe(:missing_revision),
    do: "the server build or its launcher does not record a source revision"

  def describe(:revision_mismatch),
    do: "the server and Swift components come from different source revisions; reinstall Macus"

  def describe(:dependency_mismatch),
    do: "the bundled opsmaru_incus is not the version this server was built with; reinstall Macus"

  def describe(:missing_state), do: "the state directory does not exist; run macus start"

  def describe(:unsafe_state),
    do:
      "the state or gateway directory is not owned by this user, is writable by others or has unsafe ancestors"

  def describe(:unsafe_configuration),
    do: "server/gateway.json must be a 0600 file owned by this user"

  def describe({:invalid_configuration, field}), do: "server/gateway.json has an invalid #{field}"

  def describe(:wildcard_bind),
    do: "server/gateway.json binds every interface; name one address instead"

  def describe(:advertised_url_required),
    do: "a non-loopback bind_address needs an explicit advertised_url"

  def describe(:identity_missing),
    do: "the gateway certificate or key is missing; it is not regenerated automatically"

  def describe(:identity_incomplete), do: "only one of gateway.crt and gateway.key exists"
  def describe(:identity_unwritable), do: "the gateway identity could not be created"
  def describe(:unsafe_certificate), do: "the gateway certificate file is not safely owned"
  def describe(:invalid_certificate), do: "the gateway certificate file is not a PEM certificate"
  def describe(:unsafe_key), do: "the gateway key must be a 0600 file owned by this user"
  def describe(:invalid_key), do: "the gateway key is not an unencrypted EC or RSA key"
  def describe(:key_mismatch), do: "the gateway key does not belong to the certificate"

  def describe(:unnamed_curve),
    do:
      "the gateway EC key and certificate must name their curve (P-256, P-384 or P-521) for TLS 1.3"

  def describe(:certificate_not_current),
    do: "the gateway certificate is expired or not yet valid"

  def describe(:identity_mismatch),
    do: "the gateway certificate does not name the advertised host"

  def describe({:teals_unsupported_key, name}),
    do:
      "the gateway key (#{name}) cannot serve on the teals transport; use ECDSA P-256 or P-384, Ed25519 or RSA of 2048 to 4096 bits, or run macus server config set --transport ssl"

  def describe(:teals_configuration),
    do: "the gateway certificate and key could not be loaded for the teals transport"

  def describe(:invalid_owner), do: "the server owner could not be determined"
  def describe(:invalid_state_dir), do: "the state directory is not an absolute path"
  def describe(:unwritable), do: "server/endpoint.json could not be written"
  def describe(other), do: "unexpected gateway failure: #{inspect(other)}"
end
