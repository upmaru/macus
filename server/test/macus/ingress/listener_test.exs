defmodule Macus.Ingress.ListenerTest do
  use ExUnit.Case, async: true

  alias Macus.{Configuration, GuestLoopback}
  alias Macus.Docker.Forwarding
  alias Macus.Docker.Forwarding.Relay
  alias Macus.Ingress.Listener
  alias Macus.TestSupport.TLSIdentity
  alias Opsmaru.Containers.{Docker.RawTunnel, Transport.Stream}

  @loopback {127, 0, 0, 1}
  @timeout 3_000

  defmodule NativeFixture do
    def policy(_), do: :enabled
    def context(_), do: {:error, :engine_unsupported}

    def snapshot(%{port: port} = config) do
      claim = %{port: port, source: :native}
      {:ok, config, %{ports: %{port => [claim]}, unsupported: []}}
    end

    def dial(config, _, deadline) do
      with {:ok, socket} <- GuestLoopback.connect(config.path, 5432, deadline) do
        {:ok, %Stream{adapter: Relay, handle: socket}}
      end
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "mi-" <> Base.encode16(:crypto.strong_rand_bytes(5)))
    :ok = File.mkdir(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, config} = Configuration.new(dir)
    path = Configuration.ports_socket(config)
    unix = listen({:local, String.to_charlist(path)})
    File.chmod!(path, 0o600)

    %{config: config, dir: dir, path: path, unix: unix, uid: File.stat!(dir).uid}
  end

  test "the private numeric relay preserves TLS certificates and SNI", ctx do
    ingress = start_ingress(ctx)
    assert %{state: :closed, reason: nil} = Listener.status(ingress)
    assert :ok = Listener.publish(ingress, :verified_caddy)
    assert %{state: :listening, port: port} = Listener.status(ingress)

    hostname = "app.macus.internal"
    identity = TLSIdentity.self_signed(ctx.dir, "ingress", hostname)
    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ok, tls} =
      :ssl.listen(0, [
        :binary,
        active: false,
        ip: @loopback,
        certfile: to_charlist(identity.certfile),
        keyfile: to_charlist(identity.keyfile),
        versions: [:"tlsv1.3"]
      ])

    {:ok, {@loopback, tls_port}} = :ssl.sockname(tls)
    relay = bridge_tls(ctx.unix, tls_port)

    backend =
      Task.async(fn ->
        {:ok, connection} = :ssl.transport_accept(tls, @timeout)
        {:ok, connection} = :ssl.handshake(connection, @timeout)

        assert {:ok, [sni_hostname: ~c"app.macus.internal"]} =
                 :ssl.connection_information(connection, [:sni_hostname])

        assert {:ok, "request"} = :ssl.recv(connection, 7, @timeout)
        assert :ok = :ssl.send(connection, "response")
        :ssl.close(connection)
      end)

    {:ok, client} =
      :ssl.connect(
        @loopback,
        port,
        [
          :binary,
          active: false,
          verify: :verify_none,
          server_name_indication: to_charlist(hostname),
          versions: [:"tlsv1.3"]
        ],
        @timeout
      )

    assert :ssl.peercert(client) == {:ok, identity.der}
    assert :ok = :ssl.send(client, "request")
    assert {:ok, "response"} = :ssl.recv(client, 8, @timeout)
    :ssl.close(client)
    Task.await(backend, @timeout)
    Task.await(relay, @timeout)
    :ssl.close(tls)
  end

  test "a generation replacement aborts old sessions and withdrawal closes the port", ctx do
    port = unused_port()
    ingress = start_ingress(ctx, port)
    assert :ok = Listener.publish(ingress, :first)
    assert %{port: ^port} = Listener.status(ingress)

    {:ok, client} = connect(port)
    guest = accept_guest(ctx.unix, 8444)
    assert :ok = Listener.publish(ingress, :first)
    transfer(client, guest, "same generation")

    assert :ok = Listener.publish(ingress, :second)
    assert_closed(client)
    assert_closed(guest)
    assert %{state: :listening, port: ^port} = Listener.status(ingress)

    {:ok, replacement} = connect(port)
    new_guest = accept_guest(ctx.unix, 8444)
    transfer(replacement, new_guest, "new generation")

    assert :ok = Listener.withdraw(ingress)
    assert :ok = Listener.withdraw(ingress)
    assert %{state: :closed, reason: nil} = Listener.status(ingress)
    assert_closed(replacement)
    assert_closed(new_guest)
    assert {:error, :econnrefused} = connect(port)
  end

  test "an existing wildcard listener retains its socket", ctx do
    {:ok, incumbent} =
      :gen_tcp.listen(0, [:binary, ip: {0, 0, 0, 0}, active: false, reuseaddr: true])

    port = port(incumbent)
    ingress = start_ingress(ctx, port)

    assert {:error, :port_in_use} = Listener.publish(ingress, :verified_caddy)
    assert %{state: :conflict, port: ^port, reason: :port_in_use} = Listener.status(ingress)

    assert :ok = Listener.withdraw(ingress)
    {:ok, client} = connect(port)
    assert {:ok, socket} = :gen_tcp.accept(incumbent, @timeout)
    transfer(client, socket, "incumbent")

    :ok = :inet.setopts(socket, linger: {true, 0})
    :gen_tcp.close(socket)
    :gen_tcp.close(client)
    :gen_tcp.close(incumbent)
    assert :ok = Listener.publish(ingress, :verified_caddy)
  end

  test "a raw Docker listener keeps its port and session while ingress changes", ctx do
    raw_port = unused_port()

    raw =
      start_supervised!(
        {Forwarding,
         name: nil,
         source: NativeFixture,
         native_source: NativeFixture,
         config: %{path: ctx.path, port: raw_port}}
      )

    await(fn ->
      match?(
        %{listeners: [%{port: ^raw_port, status: "listening"}]},
        Forwarding.status(raw)
      )
    end)

    {:ok, raw_client} = connect(raw_port)
    raw_guest = accept_guest(ctx.unix, 5432)
    transfer(raw_client, raw_guest, "raw before")

    conflict = start_ingress(ctx, raw_port)
    assert {:error, :port_in_use} = Listener.publish(conflict, :verified_caddy)
    assert :ok = Listener.withdraw(conflict)

    ingress = start_ingress(ctx)
    assert :ok = Listener.publish(ingress, :verified_caddy)
    assert %{state: :listening, port: ingress_port} = Listener.status(ingress)
    {:ok, https_client} = connect(ingress_port)
    https_guest = accept_guest(ctx.unix, 8444)
    transfer(https_client, https_guest, "ingress")
    assert :ok = Listener.withdraw(ingress)
    assert_closed(https_client)
    assert_closed(https_guest)

    transfer(raw_client, raw_guest, "raw after")
  end

  test "unsafe guest socket and a lost relay withdraw ingress", ctx do
    ingress = start_ingress(ctx)
    File.chmod!(ctx.path, 0o666)
    assert {:error, :guest_transport_unavailable} = Listener.publish(ingress, :verified_caddy)

    File.chmod!(ctx.path, 0o600)
    assert :ok = Listener.publish(ingress, :verified_caddy)
    assert %{state: :listening, port: port} = Listener.status(ingress)

    {:ok, client} = connect(port)
    guest = accept_guest(ctx.unix, 8444)
    transfer(client, guest, "verified guest")

    File.chmod!(ctx.path, 0o666)
    {:ok, refused} = connect(port)
    assert_closed(refused)
    assert_closed(client)

    assert %{state: :unavailable, reason: :guest_transport_unavailable} =
             Listener.status(ingress)
  end

  defp start_ingress(ctx, listen_port \\ 0) do
    start_supervised!(
      Supervisor.child_spec(
        {Listener, state: ctx.config, uid: ctx.uid, name: nil, listen_port: listen_port},
        id: make_ref()
      )
    )
  end

  defp bridge_tls(unix, tls_port) do
    Task.async(fn ->
      guest = accept_guest(unix, 8444)
      {:ok, upstream} = connect(tls_port)

      RawTunnel.run(
        %Stream{adapter: Relay, handle: guest},
        %Stream{adapter: Relay, handle: upstream},
        deadline: System.monotonic_time(:millisecond) + @timeout * 2,
        request_tail: "",
        response_tail: ""
      )
    end)
  end

  defp connect(port),
    do:
      :gen_tcp.connect(@loopback, port, [:binary, active: false, exit_on_close: false], @timeout)

  defp listen(ip) do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: ip, active: false, reuseaddr: false])
    socket
  end

  defp unused_port do
    socket = listen(@loopback)
    port = port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp port(socket) do
    {:ok, port} = :inet.port(socket)
    port
  end

  defp accept_guest(listener, port) do
    {:ok, socket} = :gen_tcp.accept(listener, @timeout)
    assert {:ok, <<^port::16>>} = :gen_tcp.recv(socket, 2, @timeout)
    assert :ok = :gen_tcp.send(socket, <<0>>)
    socket
  end

  defp transfer(client, backend, data) do
    assert :ok = :gen_tcp.send(client, data)
    assert :gen_tcp.recv(backend, byte_size(data), @timeout) == {:ok, data}
  end

  defp assert_closed(socket),
    do:
      assert(
        :gen_tcp.recv(socket, 0, @timeout) in [
          {:error, :closed},
          {:error, :econnreset}
        ]
      )

  defp await(fun, remaining \\ 150) do
    unless fun.() do
      assert remaining > 0, "raw Docker listener did not become ready"
      Process.sleep(20)
      await(fun, remaining - 1)
    end
  end
end
