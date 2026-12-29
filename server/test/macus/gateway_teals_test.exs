defmodule Macus.GatewayTealsTest do
  # Global build, gateway and Docker configuration, and one fixed listener name.
  use ExUnit.Case, async: false

  alias Macus.{Build, Configuration, Gateway}
  alias Macus.Gateway.Config
  alias Macus.Proxy.Trust
  alias Macus.TestSupport.TLSIdentity

  @revision String.duplicate("ab12", 10)

  setup do
    root = Path.join(System.tmp_dir!(), "macus-teals-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    state_dir = Path.join(root, "state")
    File.mkdir!(state_dir)
    File.chmod!(state_dir, 0o700)
    {:ok, state} = Configuration.new(state_dir)
    %File.Stat{uid: uid} = File.lstat!(state_dir)

    build = Application.get_env(:macus, Build)
    Application.put_env(:macus, Build, revision: @revision)

    on_exit(fn ->
      if build,
        do: Application.put_env(:macus, Build, build),
        else: Application.delete_env(:macus, Build)

      Gateway.clear_current()
      File.rm_rf!(root)
    end)

    %{root: root, state: state, uid: uid, server: Path.join(state_dir, "server")}
  end

  defp configure!(context, fields) do
    File.mkdir_p!(context.server)
    File.chmod!(context.server, 0o700)
    path = Path.join(context.server, "gateway.json")
    File.write!(path, Jason.encode!(Map.put_new(fields, "schema_version", 1)))
    File.chmod!(path, 0o600)
  end

  defp prepare(context) do
    Gateway.prepare(
      state: context.state,
      uid: context.uid,
      expected_revision: @revision,
      now: DateTime.utc_now()
    )
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp serve!(context, fields) do
    configure!(context, Map.put_new(fields, "port", free_port()))
    {:ok, gateway} = prepare(context)
    start_supervised!(Gateway.listener(gateway))
    start_supervised!({Gateway.Publisher, gateway})
    gateway
  end

  defp tls(port, pin, opts \\ []) do
    :ssl.connect(
      ~c"127.0.0.1",
      port,
      Keyword.merge(
        [
          versions: [:"tlsv1.3"],
          verify: :verify_peer,
          cacerts: [pin],
          verify_fun: {&pinned/3, pin},
          active: false,
          mode: :binary
        ],
        opts
      ),
      5_000
    )
  end

  defp pinned(certificate, {:bad_cert, :selfsigned_peer}, pin) do
    if :public_key.pkix_encode(:OTPCertificate, certificate, :otp) == pin,
      do: {:valid, pin},
      else: {:fail, :not_pinned}
  end

  defp pinned(_certificate, {:bad_cert, reason}, _pin), do: {:fail, reason}
  defp pinned(_certificate, {:extension, _}, pin), do: {:unknown, pin}
  defp pinned(_certificate, _event, pin), do: {:valid, pin}

  defp get(socket, path) do
    :ok =
      :ssl.send(socket, "GET #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n\r\n")

    read(socket, "")
  end

  defp read(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} -> read(socket, acc <> data)
      {:error, _} -> acc
    end
  end

  # One keep-alive response: its head and a Content-Length body.
  defp read_response(socket, acc \\ "") do
    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      head
    else
      _ ->
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_response(socket, acc <> data)
    end
  end

  defp openssl!(args) do
    {_, 0} = System.cmd("openssl", args, stderr_to_stdout: true)
  end

  defp p521(root, name, hostname) do
    certfile = Path.join(root, name <> ".pem")
    keyfile = Path.join(root, name <> ".key")

    openssl!(
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-521 -nodes -days 2) ++
        ["-subj", "/CN=#{hostname}", "-addext", "subjectAltName=DNS:#{hostname}"] ++
        ["-keyout", keyfile, "-out", certfile]
    )

    for path <- [certfile, keyfile], do: File.chmod!(path, 0o600)
    [{:Certificate, der, _}] = :public_key.pem_decode(File.read!(certfile))
    %{certfile: certfile, keyfile: keyfile, der: der}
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

  describe "configuration" do
    test "transport is teals by default, ssl when chosen, and nothing else", context do
      assert {:ok, %Config{transport: :teals}} =
               Config.build(context.state, %{"schema_version" => 1})

      assert {:ok, %Config{transport: :teals}} =
               Config.build(context.state, %{"schema_version" => 1, "transport" => "teals"})

      assert {:ok, %Config{transport: :ssl}} =
               Config.build(context.state, %{"schema_version" => 1, "transport" => "ssl"})

      for bad <- ["tls", "TEALS", 1, nil, true] do
        fields = %{"schema_version" => 1, "transport" => bad}

        if bad == nil do
          assert {:ok, %Config{transport: :teals}} = Config.build(context.state, fields)
        else
          assert Config.build(context.state, fields) ==
                   {:error, {:invalid_configuration, "transport"}}
        end
      end
    end

    test "an operator key teals cannot use fails the preflight instead of falling back",
         context do
      identity = p521(context.root, "p521", "macus.example.net")

      fields = %{
        "bind_address" => "192.168.1.20",
        "advertised_url" => "https://macus.example.net:8443",
        "certificate_file" => identity.certfile,
        "key_file" => identity.keyfile
      }

      configure!(context, Map.put(fields, "transport", "ssl"))
      assert {:ok, %Gateway{teals: nil}} = prepare(context)

      # teals is the default: the same key without a transport fails too.
      for fields <- [fields, Map.put(fields, "transport", "teals")] do
        configure!(context, fields)
        assert {:error, {:teals_unsupported_key, "ECDSA P-521"} = reason} = prepare(context)
        assert Gateway.describe(reason) =~ "cannot serve on the teals transport"
        assert Gateway.describe(reason) =~ "--transport ssl"
      end
    end

    test "enrolled certificates teals cannot verify are named", context do
      fine = TLSIdentity.self_signed(context.root, "fine")
      wide = p521(context.root, "wide", "wide")
      now = DateTime.utc_now()

      entries = [
        Trust.entry(fine.der, "fine", "", now),
        Trust.entry(wide.der, "wide", "", now)
      ]

      assert [{"wide", fingerprint, "ECDSA P-521"}] = Macus.Gateway.Teals.unverifiable(entries)
      assert fingerprint == Trust.fingerprint(wide.der)

      # At start on teals, the server logs them once; on ssl it says nothing.
      configure!(context, %{"transport" => "teals"})
      trust!(context.state, "incus", [fine])
      trust!(context.state, "docker", [wide])
      {:ok, gateway} = prepare(context)

      log =
        ExUnit.CaptureLog.capture_log(fn -> Macus.Gateway.Teals.report_unverifiable(gateway) end)

      assert log =~ "cannot verify these enrolled certificates"
      assert log =~ "fixture (#{String.slice(fingerprint, 0, 12)}, ECDSA P-521)"
      refute log =~ Trust.fingerprint(fine.der) |> String.slice(0, 12)
      assert log =~ "until replaced or until transport is ssl"

      configure!(context, %{"transport" => "ssl"})
      {:ok, gateway} = prepare(context)

      assert ExUnit.CaptureLog.capture_log(fn ->
               Macus.Gateway.Teals.report_unverifiable(gateway)
             end) == ""
    end

    test "an enrolled certificate with a spelled-out curve is named on both transports",
         context do
      explicit = TLSIdentity.explicit_curve(context.root, "explicit", "client")
      configure!(context, %{})
      trust!(context.state, "incus", [explicit])
      short = String.slice(Trust.fingerprint(explicit.der), 0, 12)

      for transport <- ["teals", "ssl"] do
        configure!(context, %{"transport" => transport})
        {:ok, gateway} = prepare(context)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            Macus.Gateway.Teals.report_unverifiable(gateway)
          end)

        assert log =~ "The gateway runs on #{transport}, which cannot verify"
        # Neither transport accepts it, so the other one is not offered.
        assert log =~
                 "cannot connect until replaced: fixture (#{short}, ECDSA on a spelled-out curve)"

        refute log =~ "until transport is ssl"
      end

      # Next to one that ssl does accept, each gets its own remedy.
      wide = p521(context.root, "wide", "wide")
      trust!(context.state, "docker", [wide])
      configure!(context, %{"transport" => "teals"})
      {:ok, gateway} = prepare(context)

      log =
        ExUnit.CaptureLog.capture_log(fn -> Macus.Gateway.Teals.report_unverifiable(gateway) end)

      assert log =~
               "cannot connect until replaced: fixture (#{short}, ECDSA on a spelled-out curve)"

      assert log =~
               "until transport is ssl: fixture (#{String.slice(Trust.fingerprint(wide.der), 0, 12)}, ECDSA P-521)"
    end
  end

  describe "TCP keepalive" do
    for transport <- ["ssl", "teals"] do
      test "an accepted connection takes over the listener's (#{transport})", context do
        gateway = serve!(context, %{"transport" => unquote(transport)})
        {:ok, client} = tls(gateway.config.port, gateway.certificate.der)
        {:ok, address} = :ssl.sockname(client)

        # The gateway's end of the connection, among this VM's sockets.
        [accepted] = Enum.filter(Port.list(), &(:inet.peername(&1) == {:ok, address}))
        assert :inet.sockname(accepted) == {:ok, {{127, 0, 0, 1}, gateway.config.port}}

        assert :inet.getopts(accepted, [:keepalive]) == {:ok, [keepalive: true]}
        # TCP_KEEPINTVL and TCP_KEEPCNT.
        assert tcp_option(accepted, 0x101) == 30
        assert tcp_option(accepted, 0x102) == 6
        :ssl.close(client)
      end
    end
  end

  defp tcp_option(socket, option) do
    {:ok, [{:raw, 6, ^option, <<value::native-32>>}]} =
      :inet.getopts(socket, [{:raw, 6, option, 4}])

    value
  end

  describe "serving on teals" do
    test "serves TLS 1.3 with the same identity and gateway trust", context do
      gateway = serve!(context, %{"transport" => "teals"})
      port = gateway.config.port
      laptop = TLSIdentity.self_signed(context.root, "laptop")
      trust!(context.state, "incus", [laptop])

      assert {:ok, socket} = tls(port, gateway.certificate.der)
      assert {:ok, served} = :ssl.peercert(socket)
      assert served == gateway.certificate.der
      assert get(socket, "/no-such-route") =~ ~r/\AHTTP\/1.1 404/

      {:ok, socket} =
        tls(port, gateway.certificate.der, certfile: laptop.certfile, keyfile: laptop.keyfile)

      response = get(socket, "/1.0/certificates")
      assert response =~ ~r/\AHTTP\/1.1 200/
      assert response =~ Trust.fingerprint(laptop.der)

      {:ok, socket} = tls(port, gateway.certificate.der)
      assert get(socket, "/1.0/certificates") =~ ~r/\AHTTP\/1.1 403/
    end

    test "a client's close_notify on an idle keep-alive connection closes it at once",
         context do
      gateway = serve!(context, %{"transport" => "teals"})

      for _ <- 1..3 do
        {:ok, socket} = tls(gateway.config.port, gateway.certificate.der)

        :ok =
          :ssl.send(socket, "GET /no-such-route HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n")

        assert read_response(socket) =~ ~r/\AHTTP\/1.1 404/

        # OTP's client sends close_notify and waits for the server's; a
        # gateway that leaves the connection open makes this take 5 s.
        {elapsed, :ok} = :timer.tc(fn -> :ssl.close(socket) end, :millisecond)
        assert elapsed < 1_000
      end
    end

    test "Docker paths are refused before the library without a Docker certificate",
         context do
      gateway = serve!(context, %{"transport" => "teals"})
      Gateway.put_current(gateway)
      port = gateway.config.port
      incus = TLSIdentity.self_signed(context.root, "incus")
      docker = TLSIdentity.self_signed(context.root, "docker")
      trust!(context.state, "incus", [incus])
      trust!(context.state, "docker", [docker])

      previous = Application.get_env(:macus, Macus.Docker)

      Application.put_env(:macus, Macus.Docker,
        incus_socket: Path.join(context.root, "missing.sock")
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:macus, Macus.Docker, previous),
          else: Application.delete_env(:macus, Macus.Docker)
      end)

      start_supervised!(Supervisor.child_spec({Macus.Docker.Supervisor, gateway}, []))
      # The Docker engine record lives in the server store, as when served.
      Macus.TestSupport.StoreFixtures.start!(context.state, context.uid)

      request = fn path, opts ->
        {:ok, socket} = tls(port, gateway.certificate.der, opts)
        get(socket, path)
      end

      anonymous = request.("/_ping", [])
      assert anonymous =~ ~r/\AHTTP\/1.1 403/
      assert anonymous =~ "docker scope"

      as_incus =
        request.("/v1.57/containers/json", certfile: incus.certfile, keyfile: incus.keyfile)

      assert as_incus =~ ~r/\AHTTP\/1.1 403/
      assert as_incus =~ "not enrolled for Docker"

      # Enrolled, but Docker was never set up on this state.
      as_docker = request.("/_ping", certfile: docker.certfile, keyfile: docker.keyfile)
      assert as_docker =~ ~r/\AHTTP\/1.1 503/
      assert as_docker =~ "docker not set up"

      # A Docker certificate gains nothing on native routes.
      assert request.("/1.0/certificates", certfile: docker.certfile, keyfile: docker.keyfile) =~
               ~r/\AHTTP\/1.1 403/

      # Incus keeps answering.
      assert request.("/1.0/certificates", certfile: incus.certfile, keyfile: incus.keyfile) =~
               ~r/\AHTTP\/1.1 200/
    end
  end

  describe "serving on ssl" do
    test "Docker paths are unknown paths", context do
      gateway = serve!(context, %{"transport" => "ssl"})
      Gateway.put_current(gateway)
      docker = TLSIdentity.self_signed(context.root, "docker")
      trust!(context.state, "docker", [docker])

      {:ok, socket} =
        tls(gateway.config.port, gateway.certificate.der,
          certfile: docker.certfile,
          keyfile: docker.keyfile
        )

      assert get(socket, "/_ping") =~ ~r/\AHTTP\/1.1 404/
      assert Macus.Docker.child_specs(gateway) == []
    end
  end
end
