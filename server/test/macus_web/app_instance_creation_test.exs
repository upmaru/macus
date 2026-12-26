defmodule MacusWeb.AppInstanceCreationTest do
  # What Macus.app relies on to create an instance
  # (allow-app-instance-creation), through the gateway's own TLS listener to
  # an Incus fixture: its certificate may name an image server, and an agent
  # still may not. The image remotes and the extensions are the shipped
  # defaults, so nothing here sets them. The listener, trust, bearer
  # configuration and index are global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Macus.Proxy.Trust
  alias Macus.Store.AgentClients
  alias Macus.TestSupport.{AuthFixtures, DexFixtures, IncusBackend, TLSIdentity}
  alias Opsmaru.Incus.Operations.Composite

  @revision String.duplicate("ab12", 10)
  @instances "/1.0/instances"
  @operation "00000000-0000-4000-8000-000000000001"
  @server "https://images.linuxcontainers.org"

  # The request of the desktop plan. The spacing and the key order are its
  # own, so a gateway that decodes and encodes it again is noticed.
  @body """
  {"name": "debian", "type": "container", "start": true, "profiles": ["default"],
   "source": {"type": "image", "mode": "pull", "protocol": "simplestreams",
              "server": "#{@server}", "alias": "debian/trixie"},
   "config": {"user.macus.request": "7f0c2f0e-6a3b-4a58-9c0e-2b8f8f4c1d11"},
   "devices": {"root": {"type": "disk", "path": "/", "pool": "default", "size": "5GiB"}}}
  """

  setup_all do
    dir = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(dir) end)
    cassette = DexFixtures.cassette!(dir, "opsmaru_incus", "0.2.0", [Composite.openapi()])
    start_supervised!({TamaDEX.Index, path: :memory, name: Macus.Dex.Index})
    {:ok, _} = TamaDEX.import(Macus.Dex.Index, cassette.path, sha256: cassette.sha256)
    :ok
  end

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state_dir, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state_dir, uid)
    {:ok, state} = Macus.Configuration.new(state_dir)

    # An agent whose owner allowed changes.
    {token, record} =
      AuthFixtures.token!(AgentClients.scopes(true), principal: "agent:claude", agent: true)

    AuthFixtures.store!(state_dir, [record])

    build = Application.fetch_env(:macus, Macus.Build)
    Application.put_env(:macus, Macus.Build, revision: @revision)

    on_exit(fn ->
      Macus.Gateway.clear_current()

      case build do
        {:ok, value} -> Application.put_env(:macus, Macus.Build, value)
        :error -> Application.delete_env(:macus, Macus.Build)
      end
    end)

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    path = Path.join(Macus.Configuration.gateway_dir(state), "gateway.json")
    File.write!(path, Jason.encode!(%{"schema_version" => 1, "port" => port}))
    File.chmod!(path, 0o600)

    {:ok, gateway} =
      Macus.Gateway.prepare(
        state: state,
        uid: uid,
        expected_revision: @revision,
        now: DateTime.utc_now()
      )

    start_supervised!(Macus.Gateway.listener(gateway))
    start_supervised!({Macus.Gateway.Publisher, gateway})

    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)
    app = TLSIdentity.self_signed(certs, "app")
    docker = TLSIdentity.self_signed(certs, "docker")
    trust!(state, app, "incus")
    trust!(state, docker, "docker")

    IncusBackend.start!(Macus.Configuration.incus_socket(state), self(),
      extensions: ["instances", "instance_create_start"],
      script: fn
        %{method: "POST", path: @instances} -> {:async, operation("Running", 103)}
        %{method: "GET", path: "/1.0/operations/" <> _} -> {:sync, operation("Success", 200)}
        _request -> nil
      end
    )

    %{
      port: port,
      token: token,
      app: app,
      docker: docker,
      state: state,
      uid: uid
    }
  end

  test "the app's certificate creates from an image server it names, once and unchanged",
       context do
    assert {202, answer} = create(context, context.app)
    assert Jason.decode!(answer)["operation"] == "/1.0/operations/" <> @operation

    assert_receive {:incus, "POST", @instances, "project=default", _}
    assert_receive {:incus_request_body, "POST", @instances, body}
    assert body == @body
    refute_received {:incus, "POST", _, _, _}
  end

  test "a docker certificate, an agent's token and a stranger create nothing there", context do
    # Trusted, but for Docker alone.
    store = %{state: context.state, uid: context.uid}
    assert {:ok, _} = Trust.lookup(store, context.docker.der, DateTime.utc_now(), "docker")

    assert {403, _} = create(context, context.docker)
    assert {403, _} = create(context, nil, [{"authorization", "Bearer " <> context.token}])
    assert {403, _} = create(context, nil)
    refute_received {:incus, _, _, _, _}
  end

  test "the app is offered the start within the creation", context do
    assert {200, answer} = http(context, context.app, "GET", "/1.0")
    assert "instance_create_start" in Jason.decode!(answer)["metadata"]["api_extensions"]
  end

  test "an agent with changes allowed names no image server, also after the app did", context do
    assert_refused(context)

    assert {202, _} = create(context, context.app)
    assert_receive {:incus_request_body, "POST", @instances, _}
    flush()

    assert_refused(context)

    # The same agent may create from an image that Macus holds.
    answer = agent_create(context, %{"alias" => "debian/trixie"})
    refute Map.has_key?(answer, "error"), inspect(answer)
    refute Map.has_key?(answer, "operation_error"), inspect(answer)

    assert_receive {:incus_request_body, "POST", @instances, body}
    assert Jason.decode!(body)["source"] == %{"type" => "image", "alias" => "debian/trixie"}
  end

  # By a remote's name, and by every field that a native request uses.
  # Incus is asked nothing.
  defp assert_refused(context) do
    assert %{"operation_error" => %{"error" => %{"kind" => "image_remote_unavailable"}}} =
             agent_create(context, %{"alias" => "debian/trixie", "remote" => "images"})

    for fields <- [
          %{"server" => @server},
          %{"server" => @server, "protocol" => "simplestreams"},
          %{"server" => @server, "protocol" => "simplestreams", "mode" => "pull"}
        ] do
      answer = agent_create(context, Map.put(fields, "alias", "debian/trixie"))
      assert %{"error" => %{"kind" => "invalid_input", "dispatched" => false}} = answer
    end

    refute_received {:incus, _, _, _, _}
  end

  defp flush do
    receive do
      message when elem(message, 0) in [:incus, :incus_request_body] -> flush()
    after
      0 -> :ok
    end
  end

  defp create(context, identity, headers \\ []) do
    headers = [{"content-type", "application/json"} | headers]
    http(context, identity, "POST", @instances <> "?project=default", headers, @body)
  end

  defp agent_create(context, image) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "call-1",
        "method" => "tools/call",
        "params" => %{
          "name" => "execute",
          "arguments" => %{
            "cassette" => "opsmaru_incus",
            "operation_id" => "incus_instance_create",
            "input" => %{"name" => "debian-2", "image" => image}
          },
          "_meta" => %{
            "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities" => %{},
            "io.modelcontextprotocol/clientInfo" => %{
              "name" => "macus-test",
              "version" => "1.0.0"
            }
          }
        }
      })

    headers = [
      {"authorization", "Bearer " <> context.token},
      {"mcp-protocol-version", "2026-07-28"},
      {"mcp-method", "tools/call"},
      {"mcp-name", "execute"},
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"}
    ]

    assert {200, answer} = http(context, nil, "POST", "/mcp", headers, body)
    Jason.decode!(answer)["result"]["structuredContent"]
  end

  # One HTTP/1.1 exchange over TLS as `identity`, nil for no certificate.
  defp http(context, identity, method, path, headers \\ [], body \\ nil) do
    certificate =
      if identity, do: [certfile: identity.certfile, keyfile: identity.keyfile], else: []

    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", context.port,
        protocols: [:http1],
        mode: :passive,
        transport_opts: [versions: [:"tlsv1.3"], verify: :verify_none] ++ certificate
      )

    {:ok, conn, ref} = Mint.HTTP.request(conn, method, path, headers, body)
    collect(conn, ref, [])
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)
    acc = acc ++ responses

    if {:done, ref} in acc do
      Mint.HTTP.close(conn)
      [status] = for {:status, ^ref, status} <- acc, do: status
      {status, for({:data, ^ref, data} <- acc, into: "", do: data)}
    else
      collect(conn, ref, acc)
    end
  end

  defp trust!(state, %{der: der}, scope) do
    entry = Trust.entry(der, "fixture", "", DateTime.utc_now(), scope)
    path = Trust.path(state, scope)
    File.write!(path, Jason.encode!(%{"schema_version" => 1, "certificates" => [entry]}))
    File.chmod!(path, 0o600)
  end

  defp operation(status, code) do
    %{
      "id" => @operation,
      "class" => "task",
      "description" => "Creating instance",
      "created_at" => "2026-12-26T00:00:00Z",
      "updated_at" => "2026-12-26T00:00:00Z",
      "status" => status,
      "status_code" => code,
      "resources" => %{"instances" => [@instances <> "/debian"]},
      "metadata" => %{},
      "may_cancel" => false,
      "err" => "",
      "location" => "none"
    }
  end
end
