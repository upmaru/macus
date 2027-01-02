defmodule Macus.Docker.GatewayDockerTest do
  # Global gateway, Docker supervisor and listener names.
  use ExUnit.Case, async: false

  alias Macus.{Build, Configuration, Gateway}
  alias Macus.Docker.{Readiness, State}
  alias Macus.Proxy.Trust

  alias Macus.TestSupport.{
    AuthFixtures,
    ComposeGuest,
    FakeEngine,
    IncusBackend,
    NativeGuest,
    TLSIdentity
  }

  alias Opsmaru.Containers.Context, as: DockerContext
  alias Opsmaru.Containers.Docker.Admission
  alias Opsmaru.Containers.Native.Incus, as: NativeBackend
  alias Opsmaru.Containers.Native.{Target, Translate}
  alias Opsmaru.Incus

  @revision String.duplicate("ab12", 10)
  @fingerprint String.duplicate("a1", 32)
  @compose_label "com.docker.compose.project"
  @native_key "user.opsmaru.containers."

  setup test do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "macus-gwdocker-#{n}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    state_dir = Path.join(root, "state")
    File.mkdir!(state_dir)
    File.chmod!(state_dir, 0o700)
    {:ok, state} = Configuration.new(state_dir)
    %File.Stat{uid: uid} = File.lstat!(state_dir)
    server = Path.join(state_dir, "server")
    File.mkdir!(server)
    File.chmod!(server, 0o700)
    Macus.TestSupport.StoreFixtures.start!(state, uid)

    share = Path.join(root, "code")
    File.mkdir_p!(Path.join(share, "app"))
    File.mkdir_p!(Path.join(root, "secret"))
    File.ln_s!(Path.join(root, "secret"), Path.join(share, "escape"))

    socket = Path.join(System.tmp_dir!(), "gd-#{n}.sock")
    # ExUnit stops supervised children before on_exit callbacks. Register the
    # state cleanup first so the backend listener shuts down before its state.
    guest = guest_state(fn -> "Running" end)
    handoff_delay = test[:cold_handoff_delay]

    compose =
      if test[:compose] do
        %{
          guest: guest_state(fn -> ComposeGuest.state(is_integer(handoff_delay)) end),
          shim: ComposeGuest.shim!(root)
        }
      end

    native = if test[:native], do: guest_state(&NativeGuest.state/0)

    IncusBackend.start!(socket, self(),
      sftp: native && {NativeGuest, native},
      exec_output_delay: test[:exec_output_delay] || 0,
      exec_outputs:
        if(handoff_delay, do: ComposeGuest.handoff_exec_outputs(handoff_delay), else: %{}),
      extensions:
        if(compose,
          do: ComposeGuest.extensions(),
          else: ~w(certificate_update instances projects)
        ),
      script: fn request ->
        (compose && ComposeGuest.request(compose.guest, request)) ||
          (native && NativeGuest.request(native, request)) ||
          forwarding_guest(test[:forwarding_owner], request) ||
          guest(guest, test[:native_project], request)
      end
    )

    engine =
      FakeEngine.start!(self(), if(compose, do: ComposeGuest.docker_responses(), else: %{}))

    build = Application.get_env(:macus, Build)
    docker = Application.get_env(:macus, Macus.Docker)
    Application.put_env(:macus, Build, revision: @revision)

    Application.put_env(:macus, Macus.Docker,
      incus_socket: socket,
      dialer: FakeEngine.dialer(engine),
      shares: fn ->
        {:ok,
         if(compose || test[:forwarding_owner],
           do: [],
           else: [%{name: "code", path: share, read_only: false}]
         )}
      end
    )

    :ok =
      State.write(state, uid, %{
        enabled: true,
        project: "macus-docker",
        instance: "engine",
        catalog_id: "docker-engine-29.10.0-1",
        fingerprint: @fingerprint
      })

    on_exit(fn ->
      restore(Build, build)
      restore(Macus.Docker, docker)
      Gateway.clear_current()
      File.rm_rf!(root)
    end)

    %{
      root: root,
      state: state,
      uid: uid,
      server: server,
      share: share,
      guest: guest,
      compose: compose,
      native: native
    }
  end

  defp guest_state(initial) do
    {:ok, pid} = Agent.start(initial)
    on_exit(fn -> Agent.stop(pid) end)
    pid
  end

  defp restore(key, nil), do: Application.delete_env(:macus, key)
  defp restore(key, value), do: Application.put_env(:macus, key, value)

  defp forwarding_guest(true, %{method: "GET", path: "/1.0/projects/macus-docker"}),
    do: {:sync, %{"name" => "macus-docker"}}

  defp forwarding_guest(_, _), do: nil

  # The guest: the engine instance in macus-docker, in the Agent's status.
  defp guest(status, _native_project, %{method: "GET", path: "/1.0/instances/engine" <> rest}) do
    current = Agent.get(status, & &1)

    case rest do
      "" -> {:sync, instance(current)}
      "/state" -> {:sync, %{"status" => current}}
      _ -> nil
    end
  end

  defp guest(_status, _native_project, %{method: "GET", path: "/1.0/instances", qs: qs}) do
    if URI.decode_query(qs)["project"] == "macus-containers", do: {:sync, []}
  end

  defp guest(_status, :owned, %{method: "GET", path: "/1.0/projects/macus-containers"}) do
    {:sync,
     %{
       "name" => "macus-containers",
       "config" => %{
         "features.images" => "true",
         "features.profiles" => "true",
         "features.storage.volumes" => "true",
         "features.networks" => "false",
         "user.macus.docker.native" => "true"
       }
     }}
  end

  # The bridge helper's exec, whose channels the test drives. Each exec is an
  # operation of its own, so one exec's channels are never taken for another's.
  defp guest(_status, _native_project, %{method: "POST", path: "/1.0/instances/engine/exec"}) do
    fds = %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}
    id = "bridge-#{System.unique_integer([:positive])}"
    {:async, bridge_operation(id, %{"fds" => fds})}
  end

  defp guest(
         _status,
         _native_project,
         %{method: "GET", path: "/1.0/operations/bridge-" <> rest} = request
       ) do
    [number | _] = String.split(rest, "/")
    id = "bridge-" <> number
    operation = bridge_operation(id, %{})

    # The helper exits on the SIGTERM that ends its stream.
    if request.signalled?.(id),
      do:
        {:sync,
         %{
           operation
           | "status" => "Success",
             "status_code" => 200,
             "metadata" => %{"return" => 143}
         }},
      else: {:sync, operation}
  end

  defp guest(_status, _native_project, _request), do: nil

  defp bridge_operation(id, metadata) do
    %{
      "id" => id,
      "class" => "websocket",
      "status" => "Running",
      "status_code" => 103,
      "resources" => %{},
      "metadata" => metadata,
      "err" => ""
    }
  end

  defp instance(status) do
    %{
      "name" => "engine",
      "type" => "container",
      "status" => status,
      "config" => %{
        "user.opsmaru.containers.role" => "engine",
        "security.nesting" => "true",
        "volatile.base_image" => @fingerprint
      },
      "devices" => %{},
      "profiles" => ["default"]
    }
  end

  defp serve!(context) do
    path = Path.join(context.server, "gateway.json")

    File.write!(
      path,
      Jason.encode!(%{"schema_version" => 1, "port" => free_port(), "transport" => "teals"})
    )

    File.chmod!(path, 0o600)

    {:ok, gateway} =
      Gateway.prepare(
        state: context.state,
        uid: context.uid,
        expected_revision: @revision,
        now: DateTime.utc_now()
      )

    start_supervised!(Gateway.listener(gateway))
    start_supervised!({Gateway.Publisher, gateway})
    Gateway.put_current(gateway)
    docker = TLSIdentity.self_signed(context.root, "docker")
    incus = TLSIdentity.self_signed(context.root, "incus")
    trust!(context.state, "docker", [docker])
    trust!(context.state, "incus", [incus])

    child =
      if context.compose,
        do: {ComposeGuest, {gateway, context.compose.shim}},
        else: {Macus.Docker.Supervisor, gateway}

    supervisor =
      start_supervised!(Supervisor.child_spec(child, restart: :temporary))

    %{gateway: gateway, docker: docker, incus: incus, supervisor: supervisor}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp trust!(state, scope, identities) do
    now = DateTime.utc_now()
    entries = for %{der: der} <- identities, do: Trust.entry(der, "fixture", "", now, scope)
    path = Trust.path(state, scope)
    tmp = path <> ".tmp"
    File.write!(tmp, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
    File.chmod!(tmp, 0o600)
    File.rename!(tmp, path)
  end

  defp connect(%{gateway: gateway}, identity) do
    pin = gateway.certificate.der

    {:ok, socket} =
      :ssl.connect(
        ~c"127.0.0.1",
        gateway.config.port,
        [
          versions: [:"tlsv1.3"],
          verify: :verify_peer,
          cacerts: [pin],
          verify_fun: {&pinned/3, pin},
          active: false,
          mode: :binary,
          certfile: identity.certfile,
          keyfile: identity.keyfile
        ],
        5_000
      )

    socket
  end

  defp pinned(certificate, {:bad_cert, :selfsigned_peer}, pin) do
    if :public_key.pkix_encode(:OTPCertificate, certificate, :otp) == pin,
      do: {:valid, pin},
      else: {:fail, :not_pinned}
  end

  defp pinned(_certificate, {:bad_cert, reason}, _pin), do: {:fail, reason}
  defp pinned(_certificate, {:extension, _}, pin), do: {:unknown, pin}
  defp pinned(_certificate, _event, pin), do: {:valid, pin}

  # Only the idle limit differs from the gateway's own listener; it applies
  # to connections accepted afterwards.
  defp listener_idle!(ms) do
    options = :ranch.get_protocol_options(Macus.Gateway.Listener)

    :ok =
      :ranch.set_protocol_options(Macus.Gateway.Listener, Map.put(options, :idle_timeout, ms))
  end

  # One request on its own connection: `{status, body}`.
  defp request(served, method, path, opts \\ []) do
    [head, rest] = String.split(raw_request(served, method, path, opts), "\r\n\r\n", parts: 2)
    [_, status] = Regex.run(~r/\AHTTP\/1.1 (\d+)/, head)
    {String.to_integer(status), decode(head, rest)}
  end

  # The same request's whole response as received.
  defp raw_request(served, method, path, opts) do
    socket = connect(served, Keyword.get(opts, :as, served.docker))
    body = Keyword.get(opts, :body, "")
    body = if is_binary(body), do: body, else: Jason.encode!(body)

    headers =
      Enum.map_join(Keyword.get(opts, :headers, []), fn {k, v} -> "#{k}: #{v}\r\n" end)

    :ok =
      :ssl.send(
        socket,
        "#{method} #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n#{headers}" <>
          "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <> body
      )

    read_all(socket, "")
  end

  defp decode(head, rest) do
    rest = if head =~ ~r/transfer-encoding: chunked/i, do: dechunk(rest, ""), else: rest

    case Jason.decode(rest) do
      {:ok, value} -> value
      _ -> rest
    end
  end

  defp dechunk(data, acc) do
    [size, rest] = String.split(data, "\r\n", parts: 2)

    case String.to_integer(size, 16) do
      0 ->
        acc

      n ->
        <<chunk::binary-size(n), "\r\n", rest::binary>> = rest
        dechunk(rest, acc <> chunk)
    end
  end

  defp read_all(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, _} -> acc
    end
  end

  # A raw stream: returns the socket after the engine's 101.
  defp upgrade(served, path, protocol, extra \\ [], body \\ "{}") do
    socket = connect(served, served.docker)
    headers = Enum.map_join(extra, fn {k, v} -> "#{k}: #{v}\r\n" end)

    framing =
      if body == "",
        do: "",
        else: "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n"

    :ok =
      :ssl.send(
        socket,
        "POST #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: Upgrade\r\n" <>
          "upgrade: #{protocol}\r\n#{headers}#{framing}\r\n" <> body
      )

    {head, rest} = read_head(socket, "")
    {socket, head, rest}
  end

  defp flush_incus do
    receive do
      {:incus, _, _, _, _} -> flush_incus()
    after
      0 -> :ok
    end
  end

  defp read_head(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        {head, rest}

      [_] ->
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_head(socket, acc <> data)
    end
  end

  defp recv_exact(socket, expected, acc) do
    if byte_size(acc) >= byte_size(expected) do
      acc
    else
      {:ok, data} = :ssl.recv(socket, 0, 5_000)
      recv_exact(socket, expected, acc <> data)
    end
  end

  # The half_close option of the gateway's connection to `client`. It is found
  # by the client's own address among the listener's connections: a connection
  # of an earlier test can still be closing, for up to the gateway's close
  # timeout. Fails if the gateway has ended the connection.
  defp half_close(client) do
    with {:ok, address} <- :ssl.sockname(client),
         %Teals.Socket{pid: pid} <- gateway_socket(address) do
      :sys.get_state(pid).half_close
    else
      _ -> flunk("the gateway has ended the connection")
    end
  end

  defp gateway_socket(client_address) do
    Enum.find_value(:ranch.procs(Macus.Gateway.Listener, :connections), fn pid ->
      with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
           {%Teals.Socket{} = socket, _certificate} <- dictionary[Teals.Ranch],
           {:ok, ^client_address} <- :inet.peername(socket.tcp) do
        socket
      else
        _ -> nil
      end
    end)
  end

  # Serves the engine through the packaged exec bridge instead of a direct
  # socket, on an Incus connection whose streams live for `lifetime` ms.
  defp bridge!(dialer, lifetime) do
    {:ok, %{target: target} = snapshot} = Readiness.check()
    connection = %{target.client.connection | stream_timeout: lifetime}
    target = %{target | client: %{target.client | connection: connection}}
    expires_at = System.monotonic_time(:millisecond) + 60_000
    capabilities = %{snapshot.capabilities | target: target, expires_at: expires_at}

    :ok =
      Readiness.put(Readiness, %{
        snapshot
        | target: target,
          dialer: dialer,
          capabilities: capabilities
      })
  end

  # Lowers the limits of ordinary Docker responses, by the names
  # `Docker.Plug.init/1` gives them: `:stream`, `:follow` and `:transfer`.
  defp limits!(limits) do
    key = {MacusWeb.Docker, :options}
    # The first request stores the options.
    options = :persistent_term.get(key)
    :persistent_term.put(key, Map.merge(options, Map.new(limits)))
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  # Sends an ordinary request over the bridge whose engine answers with its
  # head and then, with `flow?`, a line every 100 ms, but never ends. Returns
  # how long the client's response lasted, in ms, the response, and with
  # `flow?` how long the engine could send and how many lines it sent.
  defp endless(served, method, path, flow?) do
    started = System.monotonic_time(:millisecond)
    {socket, %{"s1" => output}} = open_bridged(served, {method, path})
    flow = if flow?, do: Task.async(fn -> flow(output, started, 1) end)
    response = until_last_chunk(socket, "")
    lasted = System.monotonic_time(:millisecond) - started
    refute_received {:incus_channel_pid, "bridge-" <> _, "s1", _}
    {lasted, response, flow && Task.await(flow)}
  end

  defp until_last_chunk(socket, acc) do
    if String.ends_with?(acc, "\r\n0\r\n\r\n") do
      acc
    else
      case :ssl.recv(socket, 0, 5_000) do
        {:ok, data} -> until_last_chunk(socket, acc <> data)
        {:error, reason} -> flunk("ended (#{inspect(reason)}) after: #{inspect(acc)}")
      end
    end
  end

  # Ends when the gateway closes the engine's stream, so a client that reads
  # late does not add to the lines sent.
  defp flow(output, started, n) do
    lines(output, :ordinary, [n])

    if Process.alive?(output),
      do: flow(output, started, n + 1),
      else: {System.monotonic_time(:millisecond) - started, n}
  end

  # Starts a followed log (`:ordinary`), an attached exec (`:raw`) or an
  # ordinary request without a body over the bridge. Returns the client's
  # socket and the exec's four channels by secret: s0 (input), s1 (output),
  # s2 (error) and sc (control).
  defp open_bridged(served, :ordinary),
    do: open_bridged(served, {"GET", "/v1.57/containers/c1/logs?follow=1&stdout=1"})

  defp open_bridged(served, :raw) do
    open_bridged(
      served,
      "POST /v1.57/exec/e1/start HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: Upgrade\r\n" <>
        "upgrade: tcp\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}",
      "HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n"
    )
  end

  defp open_bridged(served, {method, path}) do
    open_bridged(
      served,
      "#{method} #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n" <>
        "content-length: 0\r\n\r\n",
      "HTTP/1.1 200 OK\r\nApi-Version: 1.57\r\nTransfer-Encoding: chunked\r\n\r\n"
    )
  end

  defp open_bridged(served, request, answer) do
    socket = connect(served, served.docker)
    :ok = :ssl.send(socket, request)
    assert_receive {:incus_channel_pid, "bridge-" <> _ = operation, "s1", output}, 5_000

    channels =
      for secret <- ~w(s0 s2 sc), into: %{"s1" => output} do
        assert_receive {:incus_channel_pid, ^operation, ^secret, pid}, 5_000
        {secret, pid}
      end

    send(output, {:frame, {:binary, "OCB1"}})
    helper_output(output, answer)
    {socket, channels}
  end

  # Serves native containers on an Incus connection whose streams live for
  # 500 ms, and lets the open phase of a raw stream take two seconds at most.
  defp native!(context) do
    {:ok, %{target: target} = snapshot} = Readiness.check()
    client = Incus.project(target.client, NativeGuest.project())
    client = %{client | connection: %{client.connection | stream_timeout: 500}}
    {:ok, native} = Target.new(client, %{"aarch64" => ComposeGuest.shim!(context.root)})
    target = %{target | native: native}
    expires_at = System.monotonic_time(:millisecond) + 60_000
    capabilities = %{snapshot.capabilities | target: target, expires_at: expires_at}

    :ok = Readiness.put(Readiness, %{snapshot | target: target, capabilities: capabilities})

    handler = Gateway.handler(:teals)
    {module, options} = handler.fallback
    handler = %{handler | fallback: {module, %{options | docker: __MODULE__.ShortOpen}}}
    dispatch = :cowboy_router.compile([{:_, [{:_, Incus.Gateway.CowboyHandler, handler}]}])
    options = :ranch.get_protocol_options(Macus.Gateway.Listener)

    :ok =
      :ranch.set_protocol_options(
        Macus.Gateway.Listener,
        put_in(options, [:env, :dispatch], dispatch)
      )
  end

  # Creates an exec in the native container and attaches to it. Returns the
  # client's socket, the exec's ID and its channels by secret.
  defp attach_native!(served) do
    assert {201, %{"Id" => exec}} =
             request(served, "POST", "/v1.57/containers/#{NativeGuest.id()}/exec",
               body: %{"Cmd" => ["cat"], "AttachStdout" => true, "AttachStderr" => true}
             )

    {socket, head, ""} = upgrade(served, "/v1.57/exec/#{exec}/start", "tcp")
    assert head =~ ~r/\AHTTP\/1.1 101/
    operation = NativeGuest.operation()

    channels =
      for secret <- ~w(s0 s1 s2 sc), into: %{} do
        assert_receive {:incus_channel_pid, ^operation, ^secret, pid}, 5_000
        {secret, pid}
      end

    {socket, exec, channels}
  end

  # The secrets of the monitored channels that have not closed by `deadline`,
  # one deadline for all of them.
  defp left_open(monitors, _deadline) when monitors == %{}, do: []

  defp left_open(monitors, deadline) do
    receive do
      {:DOWN, ref, :process, _, _} when is_map_key(monitors, ref) ->
        left_open(Map.delete(monitors, ref), deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        monitors |> Map.values() |> Enum.sort()
    end
  end

  defp helper_output(output, data),
    do: send(output, {:frame, {:binary, <<0, byte_size(data)::32, data::binary>>}})

  # One line of the engine's response every 100 ms, `count` times.
  defp lines(output, kind, range) do
    for n <- range do
      Process.sleep(100)
      line = "line #{n}\n"
      size = Integer.to_string(byte_size(line), 16)
      helper_output(output, if(kind == :raw, do: line, else: "#{size}\r\n#{line}\r\n"))
    end
  end

  defp docker_lines(context) do
    :ok = :logger_std_h.filesync(Macus.Proxy.AccessLog.handler_id())

    Path.join(
      Macus.Proxy.AccessLog.logs_dir(context.state.state_dir),
      Macus.Proxy.AccessLog.file_name()
    )
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  defp await_docker_records(context, count, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000
    :ok = :logger_std_h.filesync(Macus.Proxy.AccessLog.handler_id())

    file =
      Path.join(
        Macus.Proxy.AccessLog.logs_dir(context.state.state_dir),
        Macus.Proxy.AccessLog.file_name()
      )

    records =
      case File.read(file) do
        {:ok, text} ->
          for line <- String.split(text, "\n", trim: true),
              record = Jason.decode!(line),
              record["protocol"] == "docker",
              do: record

        {:error, :enoent} ->
          []
      end

    cond do
      length(records) >= count ->
        records

      System.monotonic_time(:millisecond) > deadline ->
        flunk("expected #{count} Docker records, got #{inspect(records)}")

      true ->
        Process.sleep(50)
        await_docker_records(context, count, deadline)
    end
  end

  # Reads a flowing response until `last` arrives or the stream ends.
  defp followed(socket, acc, last) do
    if String.contains?(acc, last) do
      acc
    else
      case :ssl.recv(socket, 0, 3_000) do
        {:ok, data} -> followed(socket, acc <> data, last)
        {:error, reason} -> flunk("ended (#{inspect(reason)}) after: #{inspect(acc)}")
      end
    end
  end

  defmodule ShortOpen do
    @moduledoc false
    # The library's raw handler with two seconds, not 31, to open a stream.
    alias Opsmaru.Containers.Docker.CowboyHandler

    def init(req, opts),
      do:
        CowboyHandler.init(req, Map.merge(opts, %{admission_timeout: 1_000, dial_timeout: 1_000}))

    defdelegate upgrade(req, env, handler, state), to: CowboyHandler
    defdelegate upgrade(req, env, handler, state, opts), to: CowboyHandler
    defdelegate terminate(reason, req, state), to: CowboyHandler
  end

  @doc false
  def forward(_event, measurements, metadata, pid), do: send(pid, {:stop, measurements, metadata})

  describe "dispatch on teals" do
    test "the locked library's Docker stop event carries every key the record reads",
         context do
      served = serve!(context)
      id = "docker-access-keys"

      :ok =
        :telemetry.attach(id, Macus.Proxy.AccessLog.docker_event(), &__MODULE__.forward/4, self())

      on_exit(fn -> :telemetry.detach(id) end)

      assert {200, _} = request(served, "GET", "/v1.57/containers/json")
      assert_receive {:stop, measurements, metadata}, 2_000

      reads = Macus.Proxy.AccessLog.docker_reads()
      assert reads.metadata -- Map.keys(metadata) == []
      assert reads.measurements -- Map.keys(measurements) == []
    end

    test "a stream that stays silent past the listener's idle limit is still answered",
         context do
      served = serve!(context)
      listener_idle!(1_000)
      archive = [body: :binary.copy(<<0, 1, 2, 255>>, 50_000)]

      cut =
        for {method, path, opts, last} <- [
              {"POST", "/containers/quiet/wait", [], ~s("StatusCode":0)},
              {"GET", "/containers/quiet/logs?follow=1&stdout=1", [], "last"},
              {"GET", "/events", [], ~s("Type":"container")},
              {"POST", "/images/create?fromImage=alpine&tag=3", [], ~s("status":"2")},
              {"POST", "/images/load", archive, ~s("stream":"2")}
            ],
            path = "/v1.57" <> path,
            plain = path |> String.split("?") |> hd(),
            response = raw_request(served, method, path, opts) do
          assert response =~ ~r/\AHTTP\/1.1 200/, "#{method} #{path}: #{response}"
          assert_received {:engine, ^method, ^plain, _}
          refute_received {:engine, ^method, ^plain, _}
          if not (response =~ last and response =~ ~r/\r\n0\r\n\r\n\z/), do: path
        end

      assert Enum.reject(cut, &is_nil/1) == []
    end

    test "an engine silent before its first byte past the idle limit is still answered",
         context do
      served = serve!(context)
      listener_idle!(1_000)

      response = raw_request(served, "POST", "/v1.57/images/prune", [])

      assert response =~ ~r/\AHTTP\/1.1 200/, "cut before the answer: #{inspect(response)}"
      [head, rest] = String.split(response, "\r\n\r\n", parts: 2)
      assert decode(head, rest) == %{"SpaceReclaimed" => 42}
      assert_received {:engine, "POST", "/v1.57/images/prune", _}
      refute_received {:engine, "POST", "/v1.57/images/prune", _}
    end

    for kind <- [:ordinary, :raw] do
      @tag :capture_log
      test "a flowing #{kind} stream outlives the Incus connection's stream lifetime", context do
        served = serve!(context)
        bridge!(Macus.Docker.Dialer.dialer("/usr/libexec/bridge"), 500)
        {socket, %{"s1" => output}} = open_bridged(served, unquote(kind))
        lines(output, unquote(kind), 1..15)
        if unquote(kind) == :ordinary, do: helper_output(output, "0\r\n\r\n")
        # The helper's end of output.
        send(output, {:frame, {:binary, <<1, 0::32>>}})

        response = read_all(socket, "")
        assert Regex.scan(~r/line \d+/, response) == for(n <- 1..15, do: ["line #{n}"])
        if unquote(kind) == :ordinary, do: assert(response =~ ~r/\r\n0\r\n\r\n\z/)
        refute_received {:incus_channel_pid, "bridge-" <> _, "s1", _}
      end

      @tag :capture_log
      test "a #{kind} stream's channels close when its client leaves or is revoked", context do
        served = serve!(context)
        bridge!(Macus.Docker.Dialer.dialer("/usr/libexec/bridge"), 60_000)

        for leave <- [:disconnect, :revoke] do
          {socket, %{"s1" => output} = channels} = open_bridged(served, unquote(kind))
          lines(output, unquote(kind), 1..2)
          {:ok, _} = :ssl.recv(socket, 0, 5_000)
          monitors = Map.new(channels, fn {secret, pid} -> {Process.monitor(pid), secret} end)
          assert Enum.all?(Map.values(channels), &Process.alive?/1)

          case leave do
            :disconnect ->
              :ssl.close(socket)
              # A raw client's close reads as the end of its input only, so
              # the engine's next output finds it gone.
              if unquote(kind) == :raw, do: lines(output, :raw, 3..6)

            :revoke ->
              trust!(context.state, "docker", [])
          end

          open = left_open(monitors, System.monotonic_time(:millisecond) + 9_000)
          assert open == [], "#{leave}: channels left open: #{Enum.join(open, ", ")}"
        end
      end
    end

    @tag :capture_log
    test "each ordinary response ends at the limit for its purpose, not before", context do
      served = serve!(context)
      assert {200, _} = request(served, "GET", "/v1.57/containers/json")
      listener_idle!(1_000)
      limits!(stream: 1_500, transfer: 3_000, follow: 4_500)
      # Shorter than every limit, so only the dialer's own lifetime lets a
      # stream reach one.
      bridge!(Macus.Docker.Dialer.dialer("/usr/libexec/bridge"), 300)

      for {method, path, flow?, from, to} <- [
            {"GET", "/containers/c1/logs?stdout=1", true, 1_500, 3_000},
            {"POST", "/images/create?fromImage=alpine&tag=3", true, 3_000, 4_500},
            {"GET", "/containers/c1/logs?follow=1&stdout=1", true, 4_500, 6_500},
            {"POST", "/containers/c1/wait", false, 4_500, 6_500}
          ] do
        {lasted, response, engine} = endless(served, method, "/v1.57" <> path, flow?)
        assert response =~ ~r/\AHTTP\/1.1 200/, "#{method} #{path}: #{response}"
        assert lasted in from..to, "#{method} #{path} ended after #{lasted} ms"

        # It was still sending when it ended: the engine could send until the
        # limit, and all but its last few lines arrived. How many it sent
        # depends on the machine.
        if flow? do
          {sending, sent} = engine
          assert sending >= from, "#{path}: the engine was closed after #{sending} ms"
          received = length(Regex.scan(~r/line \d+\n/, response))
          assert received >= 1 and sent - received <= 3, "#{path}: #{received} of #{sent} lines"
        end
      end
    end

    test "the gateway allows each request the silence its limit needs", context do
      served = serve!(context)
      :erlang.trace(:new_processes, true, [:call])
      :erlang.trace_pattern({Macus.Gateway.DockerIdle, :cover, 2}, true, [])
      on_exit(fn -> :erlang.trace_pattern({Macus.Gateway.DockerIdle, :cover, 2}, false, []) end)

      for {method, path, limit} <- [
            {"GET", "/containers/c1/logs?follow=1&stdout=1", 86_400_000},
            {"GET", "/containers/c1/logs?stdout=1", 300_000},
            {"GET", "/containers/c1/stats", 86_400_000},
            {"GET", "/containers/c1/stats?stream=0", 300_000},
            {"GET", "/events", 86_400_000},
            {"POST", "/containers/c1/wait", 86_400_000},
            {"POST", "/images/create?fromImage=alpine", 3_600_000},
            {"POST", "/images/app/push", 3_600_000},
            {"GET", "/containers/c1/archive?path=/", 3_600_000},
            {"POST", "/containers/create", 300_000},
            {"GET", "/containers/json", 300_000}
          ] do
        request(served, method, "/v1.57" <> path)
        assert_receive {:trace, _, :call, {_, :cover, [_, allowed]}}
        assert {path, allowed} == {path, limit}
      end
    end

    test "a create the engine never answers ends at the ordinary limit and frees the lock",
         context do
      served = serve!(context)
      assert {200, _} = request(served, "GET", "/v1.57/containers/json")
      limits!(stream: 1_500, transfer: 5_000, follow: 5_000)
      started = System.monotonic_time(:millisecond)

      assert {status, %{"message" => _}} =
               request(served, "POST", "/v1.57/containers/create", body: %{"Image" => "never"})

      assert status >= 500
      assert (System.monotonic_time(:millisecond) - started) in 1_500..4_500
      assert_received {:engine, "POST", "/v1.57/containers/create", _}
      refute_received {:engine, "POST", "/v1.57/containers/create", _}

      assert {201, _} =
               request(served, "POST", "/v1.57/containers/create", body: %{"Image" => "busybox"})

      assert_received {:engine, "POST", "/v1.57/containers/create", _}
      refute_received {:engine, "POST", "/v1.57/containers/create", _}
    end

    @tag :capture_log
    test "revoking the certificate ends a followed log within 5 s, past the ordinary limit",
         context do
      served = serve!(context)
      assert {200, _} = request(served, "GET", "/v1.57/containers/json")
      limits!(stream: 700)
      bridge!(Macus.Docker.Dialer.dialer("/usr/libexec/bridge"), 300)
      {socket, %{"s1" => output} = channels} = open_bridged(served, :ordinary)
      lines(output, :ordinary, 1..15)
      assert followed(socket, "", "line 15") =~ "line 15"
      monitors = Map.new(channels, fn {secret, pid} -> {Process.monitor(pid), secret} end)
      deadline = System.monotonic_time(:millisecond) + 5_000
      trust!(context.state, "docker", [])
      assert {:error, :closed} = :ssl.recv(socket, 0, 5_000)
      assert left_open(monitors, deadline) == []
    end

    # The library ended both of these early up to 0.5.3: an attached command
    # with the open phase, and every native stream with the Incus connection.
    @tag :capture_log
    @tag native: true
    test "a native container's attached command outlives the open limit and the Incus connection's",
         context do
      served = serve!(context)
      native!(context)
      {socket, exec, channels} = attach_native!(served)
      %{"s1" => output, "s2" => errors} = channels
      monitors = Map.new(channels, fn {secret, pid} -> {Process.monitor(pid), secret} end)

      for n <- 1..30 do
        Process.sleep(100)
        send(output, {:frame, {:binary, "line #{n}\n"}})
      end

      received = followed(socket, "", "line 30")
      assert Regex.scan(~r/line \d+/, received) == for(n <- 1..30, do: ["line #{n}"])

      # The stream ends with the command, not before, and leaves nothing open.
      assert {:error, :timeout} = :ssl.recv(socket, 0, 200)
      NativeGuest.exit(context.native, 3)
      send(output, :eof)
      send(errors, :eof)
      assert {:error, :closed} = :ssl.recv(socket, 0, 2_000)
      assert left_open(monitors, System.monotonic_time(:millisecond) + 2_000) == []

      assert {200, %{"Running" => false, "ExitCode" => 3}} =
               request(served, "GET", "/v1.57/exec/#{exec}/json")
    end

    @tag :capture_log
    @tag native: true
    test "revoking the certificate ends a native container's attached command within 5 s",
         context do
      served = serve!(context)
      native!(context)
      {_socket, _exec, channels} = attach_native!(served)
      # Past every limit that used to end it.
      Process.sleep(2_500)
      assert Enum.all?(Map.values(channels), &Process.alive?/1)
      monitors = Map.new(channels, fn {secret, pid} -> {Process.monitor(pid), secret} end)
      trust!(context.state, "docker", [])
      assert left_open(monitors, System.monotonic_time(:millisecond) + 5_000) == []
    end

    @tag :capture_log
    @tag native: true
    test "a native container's followed log outlives the ordinary limit and the Incus connection's",
         context do
      served = serve!(context)
      assert {200, _} = request(served, "GET", "/v1.57/version")
      limits!(stream: 700)
      native!(context)
      socket = connect(served, served.docker)

      :ok =
        :ssl.send(
          socket,
          "GET /v1.57/containers/#{NativeGuest.id()}/logs?follow=1&stdout=1 HTTP/1.1\r\n" <>
            "host: 127.0.0.1\r\n\r\n"
        )

      {head, received} = read_head(socket, "")
      assert head =~ ~r/\AHTTP\/1.1 200/

      for n <- 1..15 do
        Process.sleep(100)
        NativeGuest.log(context.native, "line #{n}")
      end

      assert followed(socket, received, "line 15") =~ "line 15"
      refute_received {:engine, _, "/v1.57/containers/" <> _, _}
      :ssl.close(socket)
    end

    @tag :capture_log
    test "a readiness probe's stream keeps the Incus connection's lifetime", context do
      served = serve!(context)
      dialer = Macus.Docker.Dialer.dialer("/usr/libexec/bridge")
      bridge!(Macus.Docker.Dialer.probe(dialer), 1_500)
      {socket, %{"s1" => output}} = open_bridged(served, :ordinary)
      channel = Process.monitor(output)
      lines(output, :ordinary, 1..30)

      assert_receive {:DOWN, ^channel, :process, _, _}, 5_000
      refute read_all(socket, "") =~ "line 30"
    end

    @tag :capture_log
    test "a Docker caller that stalls its request body is closed at the idle limit", context do
      served = serve!(context)
      listener_idle!(1_000)
      socket = connect(served, served.docker)

      :ok =
        :ssl.send(
          socket,
          "POST /v1.57/images/load HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: 64\r\n\r\npart"
        )

      started = System.monotonic_time(:millisecond)
      assert {:error, reason} = :ssl.recv(socket, 0, 4_000)
      assert reason != :timeout
      assert System.monotonic_time(:millisecond) - started < 3_500
    end

    test "ordinary Docker routes reach the engine through the Plug path", context do
      served = serve!(context)

      assert {200, "OK"} = request(served, "GET", "/_ping")
      assert {200, [%{"Id" => "abc"}]} = request(served, "GET", "/v1.57/containers/json")
      assert {200, %{"ApiVersion" => "1.57"}} = request(served, "GET", "/v1.57/version")
      assert_received {:engine, "GET", "/v1.57/containers/json", _}
    end

    test "binds inside a share map to its guest path; others never reach the engine",
         context do
      served = serve!(context)
      inside = Path.join(context.share, "app")

      assert {201, %{"Echo" => echo}} =
               request(served, "POST", "/v1.57/containers/create",
                 body: %{"Image" => "busybox", "HostConfig" => %{"Binds" => ["#{inside}:/app"]}}
               )

      assert echo["HostConfig"]["Binds"] == ["/mnt/tama-shares/code/app:/app"]

      for source <- [
            Path.join(context.root, "secret"),
            Path.join(context.share, "escape"),
            context.share <> "/../secret"
          ] do
        assert {status, %{"message" => message}} =
                 request(served, "POST", "/v1.57/containers/create",
                   body: %{"Image" => "busybox", "HostConfig" => %{"Binds" => ["#{source}:/x"]}}
                 )

        assert status == 400
        assert message =~ "denied bind mount source"
      end

      creates =
        for {:engine, "POST", "/v1.57/containers/create", _} <-
              Process.info(self(), :messages) |> elem(1),
            do: :create

      assert length(creates) == 1
    end

    @tag native_project: :owned
    test "a missing native shim blocks nested create and rename when Macus owns the project",
         context do
      served = serve!(context)
      message = "native Docker init shim unavailable: repair or reinstall the Macus package"

      assert {503, %{"message" => ^message}} =
               request(served, "POST", "/v1.57/containers/create?name=web",
                 body: %{"Image" => "busybox"}
               )

      assert {503, %{"message" => ^message}} =
               request(served, "POST", "/v1.57/containers/other/rename?name=web")

      refute_received {:engine, "POST", "/v1.57/containers/create", _}
      refute_received {:engine, "POST", "/v1.57/containers/other/rename", _}
    end

    test "native shares work and saved Compose placement leaves routing nested",
         context do
      assert {:ok, record} = State.load(context.state, context.uid)
      record = Map.put(record, :compose_placements, %{"demo" => :nested})
      assert :ok = State.write(context.state, context.uid, record)

      served = serve!(context)
      assert {:ok, snapshot} = Readiness.check()

      native = %Target{
        client: Incus.project(snapshot.target.client, "macus-containers"),
        init: %{
          "aarch64" => %{
            path: "/private/tmp/macus-gateway-fixture-shim",
            sha256: Target.digests()["aarch64"]
          }
        }
      }

      target = %{snapshot.target | native: native}

      :ok =
        Readiness.put(Readiness, %{
          snapshot
          | target: target,
            capabilities: %{snapshot.capabilities | target: target}
        })

      assert {:ok, peer} = Macus.Docker.admit(served.docker.der)
      assert {:ok, docker_context} = Macus.Docker.context(%{host_peer: peer})

      inside = Path.join(context.share, "app")
      body = %{"Image" => "busybox", "HostConfig" => %{"Binds" => ["#{inside}:/app:ro"]}}

      assert {:ok,
              %{
                binds: %{
                  "bind0" => %{
                    "source" => "/mnt/tama-shares/code/app",
                    "path" => "/app",
                    "readonly" => "true"
                  }
                }
              }} =
               Translate.prepare(body, &Macus.Docker.map_bind_source(docker_context, &1))

      assert {404, %{"message" => "page not found"}} =
               request(served, "POST", "/v1.57/containers/create", body: body)

      # The selected native adapter takes the image from dockerd. This
      # fixture intentionally has no image, so it stops before handoff.
      assert_received {:engine, "GET", "/v1.57/images/busybox/json", _}
      refute_received {:engine, "POST", "/v1.57/containers/create", _}

      forbidden = Path.join(context.root, "secret")
      body = %{"Image" => "busybox", "HostConfig" => %{"Binds" => ["#{forbidden}:/app"]}}

      assert {400, %{"message" => message}} =
               request(served, "POST", "/v1.57/containers/create", body: body)

      assert message =~ "bind source path"
      refute_received {:engine, "GET", "/v1.57/images/busybox/json", _}

      assert {201, %{"Id" => "def"}} =
               request(served, "POST", "/v1.57/containers/create",
                 body: %{
                   "Image" => "busybox",
                   "Labels" => %{"com.docker.compose.project" => "demo"}
                 }
               )

      assert {201, %{"Id" => "def"}} =
               request(served, "POST", "/v1.57/containers/create?platform=linux%2Famd64",
                 body: %{"Image" => "busybox"}
               )
    end

    @tag compose: true, exec_output_delay: 6_100
    test "only a qualified container create gets a request-local timeout for quiet engine exec",
         context do
      served = serve!(context)
      assert {:ok, snapshot} = Readiness.check()
      assert {:ok, peer} = Macus.Docker.admit(served.docker.der)
      original = snapshot.target.client.connection
      assert original.timeout == 5_000
      assert original.stream_timeout == 60_000

      create = %{host_peer: peer, method: "POST", route: %{"path" => "/containers/create"}}

      for unchanged <- [
            %{host_peer: peer, method: "POST", path: "/v1.57/containers/create"},
            %{create | method: "GET"},
            %{create | route: %{"path" => "/volumes/create"}}
          ] do
        assert {:ok, context} = Macus.Docker.context(unchanged)
        assert context.target == snapshot.target
        assert context.capabilities == snapshot.capabilities
      end

      assert {:ok, create_context} = Macus.Docker.context(create)

      assert create_context.target.client.connection == %{
               original
               | timeout: original.stream_timeout
             }

      assert create_context.capabilities == %{
               snapshot.capabilities
               | target: create_context.target
             }

      assert {:ok, _range} = DockerContext.range(create_context)
      assert {:ok, ^snapshot, true} = Readiness.current()

      deadline = System.monotonic_time(:millisecond) + 12_000

      assert {:ok, %{status: 0, stdout: "hello world\n", stderr: "warn\n"}} =
               NativeBackend.exec(
                 create_context.target.client,
                 create_context.target.instance,
                 ["sh", "-c", "quiet fixture"],
                 deadline
               )

      target = %{snapshot.target | native: nil}
      capabilities = %{snapshot.capabilities | target: target}

      assert :ok =
               Readiness.put(Readiness, %{snapshot | target: target, capabilities: capabilities})

      assert {:ok, %{target: ^target, capabilities: ^capabilities}} = Macus.Docker.context(create)
    end

    @tag compose: true, cold_handoff_delay: 1_600
    test "a fresh native create keeps event admission through a cold image handoff", context do
      AuthFixtures.configure!(context.state.state_dir, context.uid)
      {token, credential} = AuthFixtures.token!(["runtime.write"])
      AuthFixtures.store!(context.state.state_dir, [credential])
      served = serve!(context)

      assert {200, %{"project" => project}} =
               request(served, "POST", "/runtime/docker/compose/enroll",
                 headers: [{"authorization", "Bearer " <> token}],
                 body: %{}
               )

      assert {:ok, peer} = Macus.Docker.admit(served.docker.der)
      assert {:ok, snapshot} = Readiness.check()
      assert snapshot.target.native.events?
      expires_at = System.monotonic_time(:millisecond) + 1_000
      short = put_in(snapshot.capabilities.expires_at, expires_at)
      assert :ok = Readiness.put(Readiness, short)

      labels = %{@compose_label => project}

      assert {201, %{"Id" => id}} =
               request(served, "POST", "/v1.57/containers/create",
                 body: %{
                   "Image" => "busybox",
                   "Labels" => labels,
                   "HostConfig" => %{"NetworkMode" => "none"}
                 }
               )

      assert_received {:incus, "POST", "/1.0/images", _, _}
      assert_received {:incus, "GET", "/1.0/events", _, _}
      world = Agent.get(context.compose.guest, & &1)
      assert world.image_available?
      assert [container] = Map.values(world.containers)
      assert container["config"][@native_key <> "id"] == id
      assert Jason.decode!(container["config"][@native_key <> "labels"]) == labels
      refute_received {:engine, "POST", "/v1.57/containers/create", _}

      assert {:ok, ^short, false} = Readiness.current()

      assert {:error, 503, "Docker engine is not ready"} =
               Admission.admit(
                 Macus.Docker,
                 %{host_peer: peer, method: "POST", path: "/v1.57/containers/create", query: ""},
                 System.monotonic_time(:millisecond) + 1_000
               )
    end

    @tag compose: true
    test "owner enrollment persists a fresh project and routes all three creates to native",
         context do
      AuthFixtures.configure!(context.state.state_dir, context.uid)
      {token, credential} = AuthFixtures.token!(["runtime.write"])
      AuthFixtures.store!(context.state.state_dir, [credential])
      served = serve!(context)

      assert {:ok, %{compose_placements: %{}}} = Readiness.check()
      assert {:ok, record} = State.load(context.state, context.uid)
      refute Map.has_key?(record, :compose_placements)

      assert {200, %{"project" => project}} =
               request(served, "POST", "/runtime/docker/compose/enroll",
                 headers: [{"authorization", "Bearer " <> token}],
                 body: %{"prefix" => "review"}
               )

      assert project =~ ~r/\Areview-[0-9a-f]{24}\z/
      placements = %{project => :native}
      assert {:ok, %{compose_placements: ^placements}} = State.load(context.state, context.uid)
      assert {:ok, %{compose_placements: ^placements}} = Readiness.check()

      # Force subsequent requests to observe the persisted placement again.
      assert :ok = Readiness.clear()
      labels = %{@compose_label => project}
      volume_name = project <> "_data"
      network_name = project <> "_net"

      container = %{
        "Image" => "busybox",
        "Labels" => labels,
        "HostConfig" => %{"NetworkMode" => "none"}
      }

      assert {201, %{"Id" => container_id}} =
               request(served, "POST", "/v1.57/containers/create", body: container)

      assert {201, %{"Id" => network_id}} =
               request(served, "POST", "/v1.57/networks/create",
                 body: %{
                   "Name" => network_name,
                   "Driver" => "bridge",
                   "Internal" => true,
                   "Labels" => labels,
                   "IPAM" => %{
                     "Config" => [%{"Subnet" => "10.81.0.0/24", "Gateway" => "10.81.0.1"}]
                   }
                 }
               )

      assert {201, %{"Name" => ^volume_name, "Labels" => ^labels}} =
               request(served, "POST", "/v1.57/volumes/create",
                 body: %{"Name" => volume_name, "Labels" => labels}
               )

      assert container_id =~ ~r/\A[0-9a-f]{64}\z/
      assert network_id =~ ~r/\A[0-9a-f]{64}\z/
      world = Agent.get(context.compose.guest, & &1)
      assert world.project["config"]["restricted.containers.privilege"] == "isolated"
      assert [container_row] = Map.values(world.containers)
      assert [network_row] = Map.values(world.networks)
      assert [volume_row] = Map.values(world.volumes)
      assert [acl] = Map.values(world.acls)
      assert container_row["config"][@native_key <> "id"] == container_id
      assert network_row["config"][@native_key <> "id"] == network_id
      assert volume_row["config"][@native_key <> "name"] == volume_name
      assert network_row["config"][@native_key <> "phase"] == "ready"
      assert network_row["config"]["security.acls"] == acl["name"]

      assert world.project["config"]["restricted.networks.access"] ==
               "incusbr0," <> network_row["name"]

      assert volume_row["config"]["security.shifted"] == "true"

      for row <- [container_row, network_row, volume_row] do
        assert Jason.decode!(row["config"][@native_key <> "labels"]) == labels
      end

      refute_received {:engine, "POST", "/v1.57/containers/create", _}
      refute_received {:engine, "POST", "/v1.57/networks/create", _}
      refute_received {:engine, "POST", "/v1.57/volumes/create", _}

      nested = put_in(container["Labels"][@compose_label], project <> "-other")

      assert {201, %{"Id" => "def"}} =
               request(served, "POST", "/v1.57/containers/create", body: nested)

      assert_received {:engine, "POST", "/v1.57/containers/create", _}
    end

    @tag compose: true
    test "Compose creates persist qualified placement before their first concurrent writes",
         context do
      Agent.update(context.compose.guest, fn world ->
        update_in(world.project["config"], fn config ->
          Map.merge(config, %{
            "user.macus.docker.compose" => "true",
            "restricted" => "true",
            "restricted.containers.privilege" => "isolated",
            "restricted.devices.nic" => "managed",
            "restricted.devices.disk" => "managed",
            "restricted.devices.proxy" => "allow",
            "restricted.networks.access" => "incusbr0"
          })
        end)
      end)

      assert {:ok, record} = State.load(context.state, context.uid)

      assert :ok =
               State.write(
                 context.state,
                 context.uid,
                 Map.put(record, :compose_default_native, true)
               )

      served = serve!(context)
      labels = %{@compose_label => "shop"}

      assert {200, _} = request(served, "GET", "/v1.57/volumes")
      assert {:ok, stored} = State.load(context.state, context.uid)
      refute Map.has_key?(stored, :compose_placements)

      network =
        Task.async(fn ->
          request(served, "POST", "/v1.57/networks/create",
            body: %{"Name" => "shop_default", "Driver" => "bridge", "Labels" => labels}
          )
        end)

      volume =
        Task.async(fn ->
          request(served, "POST", "/v1.57/volumes/create",
            body: %{"Name" => "shop_data", "Labels" => labels}
          )
        end)

      assert {201, %{"Id" => _}} = Task.await(network)
      assert {201, %{"Name" => "shop_data"}} = Task.await(volume)

      assert {:ok, %{compose_placements: %{"shop" => :native}}} =
               State.load(context.state, context.uid)

      assert :ok = Readiness.clear()

      body = %{
        "Image" => "busybox",
        "Labels" => labels,
        "ExposedPorts" => %{"5432/tcp" => %{}},
        "HostConfig" => %{
          "NetworkMode" => "bridge",
          "PortBindings" => %{"5432/tcp" => [%{"HostIp" => "127.0.0.1", "HostPort" => "55433"}]}
        }
      }

      assert {400, %{"message" => message}} =
               request(served, "POST", "/v1.57/containers/create?platform=linux/amd64",
                 body: body
               )

      assert message =~ "platform"
      assert {201, %{"Id" => _}} = request(served, "POST", "/v1.57/containers/create", body: body)

      assert [%{"devices" => %{"port-tcp-5432-0" => proxy}}] =
               Agent.get(context.compose.guest, &Map.values(&1.containers))

      assert %{
               "type" => "proxy",
               "bind" => "host",
               "listen" => "tcp:127.0.0.1:55433",
               "connect" => "tcp:127.0.0.1:5432"
             } = proxy

      refute_received {:engine, "POST", "/v1.57/containers/create", _}
      refute_received {:engine, "POST", "/v1.57/networks/create", _}
      refute_received {:engine, "POST", "/v1.57/volumes/create", _}

      # A prior state replacement can land before the caller sees success.
      # Preserve the on-disk decision while readiness still has the older map.
      assert {:ok, %{compose_placements: %{"shop" => :native}}} = Readiness.check()
      assert {:ok, current} = State.load(context.state, context.uid)
      updated = put_in(current.compose_placements["retained"], :nested)
      assert :ok = State.write(context.state, context.uid, updated)

      retry = %{"Image" => "busybox", "Labels" => %{@compose_label => "retained"}}

      assert {201, %{"Id" => "def"}} =
               request(served, "POST", "/v1.57/containers/create", body: retry)

      assert_received {:engine, "POST", "/v1.57/containers/create", _}

      assert {:ok, %{compose_placements: %{"shop" => :native, "retained" => :nested}}} =
               Readiness.check()
    end

    @tag compose: true
    test "adding a share keeps nested image and build routes ready and refuses native Compose creates",
         context do
      opts = Application.fetch_env!(:macus, Macus.Docker)
      share = %{name: "code", path: context.share, read_only: false}

      Application.put_env(
        :macus,
        Macus.Docker,
        Keyword.put(opts, :shares, fn -> {:ok, [share]} end)
      )

      assert {:ok, record} = State.load(context.state, context.uid)
      placements = %{"shop" => :native, "legacy" => :nested}
      saved = Map.merge(record, %{compose_default_native: true, compose_placements: placements})
      assert :ok = State.write(context.state, context.uid, saved)
      served = serve!(context)

      assert {:ok, snapshot} = Readiness.check()
      assert snapshot.shares == [share]
      assert snapshot.compose_placements == placements
      assert %Target{network_registry: nil} = snapshot.target.native

      assert {200, %{"Architecture" => "arm64"}} =
               request(served, "GET", "/v1.57/images/busybox/json")

      assert_received {:engine, "GET", "/v1.57/images/busybox/json", _}

      assert {404, %{"message" => "page not found"}} =
               request(served, "POST", "/v1.57/build", body: "fixture build context")

      assert_received {:engine, "POST", "/v1.57/build", "fixture build context"}

      for {route, body} <- [
            {"/containers/create", %{"Image" => "busybox"}},
            {"/networks/create", %{"Name" => "shop_default", "Driver" => "bridge"}},
            {"/volumes/create", %{"Name" => "shop_data"}}
          ] do
        path = "/v1.57" <> route
        retained = Map.put(body, "Labels", %{@compose_label => "shop"})
        new = Map.put(body, "Labels", %{@compose_label => "new"})

        assert {status, %{"message" => message}} = request(served, "POST", path, body: retained)
        assert status in [400, 503]
        assert message =~ "native engine"

        assert {503, %{"message" => "Could not confirm placement for Compose project " <> _}} =
                 request(served, "POST", path, body: new)

        refute_received {:engine, "POST", ^path, _}
      end

      world = Agent.get(context.compose.guest, & &1)
      assert world.containers == %{}
      assert world.networks == %{}
      assert world.volumes == %{}
      assert {:ok, ^saved} = State.load(context.state, context.uid)

      legacy = %{"Image" => "busybox", "Labels" => %{@compose_label => "legacy"}}

      assert {201, %{"Id" => "def"}} =
               request(served, "POST", "/v1.57/containers/create", body: legacy)

      assert_received {:engine, "POST", "/v1.57/containers/create", _}
    end

    test "the Docker status API keeps owner-local placement private", context do
      assert {:ok, record} = State.load(context.state, context.uid)
      record = Map.put(record, :compose_placements, %{"demo" => :native})
      assert :ok = State.write(context.state, context.uid, record)

      AuthFixtures.configure!(context.state.state_dir, context.uid)
      {token, credential} = AuthFixtures.token!(["runtime.read"])
      AuthFixtures.store!(context.state.state_dir, [credential])
      served = serve!(context)

      assert {200, %{"docker" => docker}} =
               request(served, "GET", "/docker/engine",
                 headers: [{"authorization", "Bearer " <> token}]
               )

      assert docker == %{
               "enabled" => true,
               "project" => "macus-docker",
               "instance" => "engine",
               "catalog_id" => "docker-engine-29.10.0-1",
               "fingerprint" => @fingerprint
             }
    end

    @tag :forwarding_owner
    test "only the owner-local credential can persist forwarding or disable it when the engine stops",
         context do
      assert {:ok, record} = State.load(context.state, context.uid)
      placements = %{"demo" => :nested}
      before = Map.put(record, :compose_placements, placements)
      assert :ok = State.write(context.state, context.uid, before)

      AuthFixtures.configure!(context.state.state_dir, context.uid)
      scopes = ["runtime.read", "runtime.write"]
      {local_token, local_credential} = AuthFixtures.token!(scopes, principal: "macus-local-cli")
      {remote_token, remote_credential} = AuthFixtures.token!(scopes)
      AuthFixtures.store!(context.state.state_dir, [local_credential, remote_credential])
      local = [{"authorization", "Bearer " <> local_token}]
      remote = [{"authorization", "Bearer " <> remote_token}]

      served = serve!(context)

      assert {403, %{"error" => "forbidden"}} =
               request(served, "POST", "/docker/engine",
                 headers: remote,
                 body: %{"forward_ports" => true}
               )

      for body <- [
            %{"forward_ports" => "true"},
            ~s({"forward_ports":true,"forward_ports":false})
          ] do
        assert {400, %{"error" => "invalid_request"}} =
                 request(served, "POST", "/docker/engine", headers: local, body: body)
      end

      assert {:ok, ^before} = State.load(context.state, context.uid)

      assert {200, %{"minimum" => "1.24", "maximum" => "1.57", "forwarding" => %{}}} =
               request(served, "POST", "/docker/engine",
                 headers: local,
                 body: %{"forward_ports" => true}
               )

      assert {:ok, %{forward_ports: true, compose_placements: ^placements}} =
               State.load(context.state, context.uid)

      assert {200, %{"minimum" => "1.24", "maximum" => "1.57"}} =
               request(served, "POST", "/docker/engine", headers: local, body: %{})

      assert {:ok, %{forward_ports: true}} = State.load(context.state, context.uid)

      Agent.update(context.guest, fn _ -> "Stopped" end)
      Readiness.invalidate()

      assert {200, %{"forwarding" => %{"state" => "disabled", "listeners" => []}}} =
               request(served, "POST", "/docker/engine",
                 headers: local,
                 body: %{"forward_ports" => false}
               )

      assert {:ok, %{forward_ports: false, compose_placements: ^placements}} =
               State.load(context.state, context.uid)

      assert {200,
              %{
                "engine" => %{"state" => "engine_stopped"},
                "forwarding" => %{"state" => "disabled", "nested_publications" => "guest_only"}
              }} = request(served, "GET", "/docker/engine", headers: local)

      assert {200, report} = request(served, "GET", "/docker/engine", headers: remote)
      refute Map.has_key?(report, "forwarding")

      for method <- ["POST", "PUT", "PATCH", "DELETE"] do
        refute_received {:incus, ^method, _, _, _}
      end
    end

    test "a detached exec start stays on the Plug path; a raw route without Upgrade is refused",
         context do
      served = serve!(context)

      assert {200, _} =
               request(served, "POST", "/v1.57/exec/e1/start", body: %{"Detach" => true})

      assert_received {:engine, "POST", "/v1.57/exec/e1/start", _}

      assert {status, %{"message" => message}} =
               request(served, "POST", "/v1.57/containers/c1/attach?stream=1&stdout=1")

      assert status in 400..499
      assert message =~ "Upgrade: tcp"
      refute_received {:engine, "POST", "/v1.57/containers/c1/attach", _}
    end

    test "raw streams relay both ways; only raw tunnels keep TLS half-close", context do
      served = serve!(context)

      # An idle keep-alive HTTP connection.
      http = connect(served, served.docker)
      :ok = :ssl.send(http, "GET /_ping HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n")
      {head, _} = read_head(http, "")
      assert head =~ ~r/\AHTTP\/1.1 200/

      {socket, head, rest} = upgrade(served, "/v1.57/exec/e1/start", "tcp")
      assert head =~ ~r/\AHTTP\/1.1 101/
      :ok = :ssl.send(socket, "hello")
      assert recv_exact(socket, "out:hello", rest) == "out:hello"

      # The client's close_notify ends a raw tunnel's input only (Docker's
      # CloseWrite), so stdin EOF reaches the engine and output still
      # arrives; ordinary HTTP ends on it. OTP's ssl:shutdown(write) sends
      # a TCP FIN without close_notify, so the socket option is checked.
      assert half_close(socket) == true
      assert half_close(http) == false

      :ssl.close(socket)
      :ssl.close(http)
    end

    test "a BuildKit session keeps repeated method headers in order", context do
      served = serve!(context)

      {socket, head, _rest} =
        upgrade(
          served,
          "/session",
          "h2c",
          [
            {"X-Docker-Expose-Session-Uuid", "s1"},
            {"X-Docker-Expose-Session-Grpc-Method", "/moby.filesync.v1.FileSync/DiffCopy"},
            {"X-Docker-Expose-Session-Grpc-Method", "/moby.filesync.v1.Auth/Credentials"}
          ],
          ""
        )

      assert head =~ ~r/\AHTTP\/1.1 101/
      assert_receive {:engine_headers, "/session", headers}, 5_000

      assert for({"x-docker-expose-session-grpc-method", v} <- headers, do: v) == [
               "/moby.filesync.v1.FileSync/DiffCopy",
               "/moby.filesync.v1.Auth/Credentials"
             ]

      :ssl.close(socket)
    end

    test "the access log records Plug, raw and refused requests under one identity",
         context do
      served = serve!(context)
      start_supervised!({Macus.Proxy.AccessLog, served.gateway})
      # An access topic subscriber, as the live channel is.
      collector = Macus.TestSupport.AccessCollector.start!()

      assert {200, _} = request(served, "GET", "/v1.57/containers/json")
      {socket, head, _rest} = upgrade(served, "/v1.57/containers/c1/attach?stream=1", "tcp")
      assert head =~ ~r/\AHTTP\/1.1 101/
      :ssl.close(socket)
      assert {403, _} = request(served, "GET", "/_ping", as: served.incus)

      [raw, plug, refused] =
        await_docker_records(context, 3) |> Enum.sort_by(&{&1["status"], &1["operation"]})

      fingerprint = Base.encode16(:crypto.hash(:sha256, served.docker.der), case: :lower)

      assert %{
               "protocol" => "docker",
               "method" => "GET",
               "operation" => "/containers/json",
               "certificate" => ^fingerprint,
               "admitted_as" => "docker",
               "status" => 200,
               "outcome" => "ok"
             } = plug

      assert %{
               "protocol" => "docker",
               "method" => "POST",
               "operation" => "/containers/{name:.*}/attach",
               "certificate" => ^fingerprint,
               "admitted_as" => "docker",
               "status" => 101
             } = raw

      incus = Base.encode16(:crypto.hash(:sha256, served.incus.der), case: :lower)

      assert %{
               "protocol" => "docker",
               "method" => "GET",
               "path" => nil,
               "certificate" => ^incus,
               "admitted_as" => nil,
               "status" => 403,
               "outcome" => "not_sent",
               "reason" => "denied"
             } = refused

      # The topic was pushed each Docker record exactly as it was written.
      written = docker_lines(context)
      pushed = Macus.TestSupport.AccessCollector.await(collector, &(length(&1) >= 3))
      assert length(written) == 3
      assert Enum.sort(pushed) == Enum.sort(written)
    end

    test "removing the Docker certificate ends its open stream within 5 s", context do
      served = serve!(context)
      {socket, head, _rest} = upgrade(served, "/v1.57/exec/e1/start", "tcp")
      assert head =~ ~r/\AHTTP\/1.1 101/

      trust!(context.state, "docker", [])
      started = System.monotonic_time(:millisecond)
      assert {:error, _} = :ssl.recv(socket, 0, 6_000)
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    test "an engine failure after the dial refreshes readiness at once", context do
      served = serve!(context)
      assert {200, _} = request(served, "GET", "/_ping")
      flush_incus()

      # The snapshot is fresh for 10 s, so only the invalidation re-observes.
      assert {502, _} = request(served, "GET", "/v1.57/containers/boom/json")
      assert_receive {:incus, "GET", "/1.0/instances/engine", _, _}, 2_000
    end

    test "a stopped engine answers 503 by name; Incus keeps serving", context do
      served = serve!(context)
      Agent.update(context.guest, fn _ -> "Stopped" end)
      Macus.Docker.Readiness.invalidate()

      assert {503, %{"message" => message}} = request(served, "GET", "/_ping")
      assert message =~ "engine stopped"
      assert {200, _} = request(served, "GET", "/1.0/certificates", as: served.incus)
    end
  end

  describe "supervision" do
    test "repeated Docker crashes stop Docker alone", context do
      served = serve!(context)
      ref = Process.monitor(served.supervisor)

      for _ <- 1..5 do
        case Process.whereis(Macus.Docker.Readiness) do
          pid when is_pid(pid) -> Process.exit(pid, :kill)
          nil -> :ok
        end

        Process.sleep(20)
      end

      assert_receive {:DOWN, ^ref, :process, _, _}, 2_000

      assert {503, %{"message" => "docker unavailable"}} = request(served, "GET", "/_ping")
      assert {200, _} = request(served, "GET", "/1.0/certificates", as: served.incus)
    end

    test "an unavailable store is a named 503 and leaves Incus serving", context do
      served = serve!(context)
      stop_supervised!({Macus.Repo, Macus.Configuration.gateway_dir(context.state)})

      assert {503, %{"message" => message}} = request(served, "GET", "/_ping")
      assert message =~ "server store"
      assert {200, _} = request(served, "GET", "/1.0/certificates", as: served.incus)
    end
  end
end
