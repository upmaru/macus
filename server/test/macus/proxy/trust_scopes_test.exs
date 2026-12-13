defmodule Macus.Proxy.TrustScopesTest do
  # Gateway configuration and the trust and enrollment processes are global.
  use ExUnit.Case, async: false

  alias Macus.Docker.Peer
  alias Macus.Proxy.{Enrollment, Trust}

  alias Macus.TestSupport.{
    AuthFixtures,
    DexFixtures,
    EnrollmentFixtures,
    HTTPFixture,
    TLSIdentity
  }

  @origin "https://macus.example.net:8443"
  @addresses ["macus.example.net:8443"]

  setup do
    root = DexFixtures.private_root!()
    on_exit(fn -> File.rm_rf!(root) end)
    {state, uid} = AuthFixtures.state!(root)
    AuthFixtures.configure!(state, uid)
    certs = Path.join(root, "certs")
    File.mkdir!(certs)
    File.chmod!(certs, 0o700)

    gateway = TLSIdentity.self_signed(certs, "gateway", "macus.example.net")
    admin = TLSIdentity.self_signed(certs, "admin")
    docker = TLSIdentity.self_signed(certs, "docker")
    other = TLSIdentity.self_signed(certs, "other")
    gateway_file = Path.join([state, "server", "gateway.crt"])
    File.write!(gateway_file, gateway.pem)
    File.chmod!(gateway_file, 0o644)
    test = self()

    start_supervised!(
      {HTTPFixture,
       transport: :gen_tcp,
       path: Path.join(state, "incus.sock"),
       handler: fn request ->
         send(test, {:backend, request.method, request.target})
         %{status: 200, body: %{"type" => "sync", "metadata" => []}}
       end}
    )

    previous = Application.fetch_env(:macus, Macus.Proxy)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:macus, Macus.Proxy, value)
        :error -> Application.delete_env(:macus, Macus.Proxy)
      end
    end)

    Application.put_env(:macus, Macus.Proxy,
      owner_uid: uid,
      owner_key: Macus.Auth.owner_key(uid),
      identity: [
        origin: @origin,
        addresses: @addresses,
        certificate_file: gateway_file,
        api_extensions: ["certificate_update"]
      ]
    )

    store = %{state: %Macus.Configuration{state_dir: state}, uid: uid}

    # A record as every Macus before scopes wrote it: no scope field at all.
    legacy =
      admin.der
      |> Trust.entry("admin", "", DateTime.utc_now())
      |> Map.delete("scopes")

    write_store!(Trust.path(store.state), [legacy])

    %{store: store, gateway: gateway, admin: admin, docker: docker, other: other}
  end

  defp write_store!(path, entries) do
    File.write!(path, Jason.encode!(%{"schema_version" => 1, "certificates" => entries}))
    File.chmod!(path, 0o600)
  end

  defp issue!(context, name, fields),
    do:
      EnrollmentFixtures.issue!(context.store, name, context.gateway.der, @addresses,
        fields: fields
      )

  defp docker_token!(context, identity, name \\ "macus-docker"),
    do:
      issue!(context, name, %{
        "scopes" => ["docker"],
        "client_fingerprint" => Trust.fingerprint(identity.der)
      })

  defp request(method, path, identity, body \\ nil) do
    encoded = if body, do: Jason.encode!(body), else: ""

    conn =
      Plug.Test.conn(method, path, encoded)
      |> Plug.Test.put_peer_data(%{
        address: {198, 51, 100, 9},
        port: 50_000,
        ssl_cert: identity && identity.der
      })

    conn =
      if body,
        do:
          conn
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("content-length", Integer.to_string(byte_size(encoded))),
        else: conn

    conn = MacusWeb.Endpoint.call(conn, MacusWeb.Endpoint.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp enroll(identity, token),
    do: request(:post, "/1.0/certificates", identity, %{"trust_token" => token})

  defp scoped(store) do
    {:ok, entries} = Trust.entries(store)
    Enum.map(entries, &{&1["name"], &1["scopes"]})
  end

  defp stored(path), do: Jason.decode!(File.read!(path))["certificates"]

  test "a record without a scope keeps the incus scope and nothing else", context do
    assert scoped(context.store) == [{"admin", ["incus"]}]
    now = DateTime.utc_now()

    assert {:ok, %{"name" => "admin"}} =
             Trust.lookup(context.store, context.admin.der, now, "incus")

    assert {:error, :forbidden} = Trust.lookup(context.store, context.admin.der, now, "docker")
    assert {:error, :forbidden} = Peer.resolve(context.store, context.admin.der, now)
    assert {200, %{"metadata" => [_]}} = request(:get, "/1.0/certificates", context.admin)
  end

  test "a Docker token enrolls a Docker-only certificate in its own file", context do
    incus_file = Trust.path(context.store.state)
    before = File.read!(incus_file)
    issued = docker_token!(context, context.docker)

    assert {200, _} = enroll(context.docker, issued.token)

    # The Incus file is untouched, so a Macus that predates scopes still
    # reads exactly the clients it had and never sees the Docker one.
    assert File.read!(incus_file) == before
    docker_file = Trust.path(context.store.state, "docker")
    assert [%{"name" => "macus-docker"} = entry] = stored(docker_file)
    refute Map.has_key?(entry, "scopes")
    assert File.stat!(docker_file).mode |> Bitwise.band(0o777) == 0o600
    assert scoped(context.store) == [{"admin", ["incus"]}, {"macus-docker", ["docker"]}]

    now = DateTime.utc_now()
    fingerprint = Trust.fingerprint(context.docker.der)

    assert {:ok, %Peer{fingerprint: ^fingerprint}} =
             Peer.resolve(context.store, context.docker.der, now)

    assert {:error, :forbidden} = Trust.lookup(context.store, context.docker.der, now, "incus")
  end

  test "a Docker certificate reaches nothing native", context do
    issued = docker_token!(context, context.docker)
    assert {200, _} = enroll(context.docker, issued.token)

    assert {403, _} = request(:get, "/1.0/instances", context.docker)
    assert {403, _} = request(:get, "/1.0/certificates", context.docker)

    assert {403, _} =
             request(:post, "/1.0/certificates", context.docker, %{
               "certificate" => Trust.pem(context.other.der)
             })

    # Discovery stays the anonymous synthetic response.
    assert {200, %{"metadata" => %{"auth" => "untrusted"}}} =
             request(:get, "/1.0", context.docker)

    refute_received {:backend, _, _}

    # An Incus client still reaches the guest.
    assert {200, _} = request(:get, "/1.0/instances", context.admin)
    assert_received {:backend, "GET", "/1.0/instances"}
  end

  test "Incus lists Docker certificates, described as Docker-only, and removes them",
       context do
    issued = docker_token!(context, context.docker)
    assert {200, _} = enroll(context.docker, issued.token)
    fingerprint = Trust.fingerprint(context.docker.der)

    assert {200, %{"metadata" => [admin, docker]}} =
             request(:get, "/1.0/certificates?recursion=1", context.admin)

    assert %{"description" => ""} = admin

    assert %{"fingerprint" => ^fingerprint, "name" => "macus-docker"} = docker
    assert docker["description"] == Enrollment.description("docker")

    # Renaming through Incus keeps the scope.
    assert {200, _} =
             request(:put, "/1.0/certificates/#{fingerprint}", context.admin, %{
               "name" => "renamed",
               "type" => "client",
               "description" => "mine"
             })

    assert scoped(context.store) == [{"admin", ["incus"]}, {"renamed", ["docker"]}]

    incus_file = Trust.path(context.store.state)
    before = File.read!(incus_file)
    assert {200, _} = request(:delete, "/1.0/certificates/#{fingerprint}", context.admin)
    assert File.read!(incus_file) == before
    assert stored(Trust.path(context.store.state, "docker")) == []

    assert {:error, :unauthenticated} =
             Peer.resolve(context.store, context.docker.der, DateTime.utc_now())
  end

  test "an Incus create keeps the Incus file free of scope fields", context do
    assert {200, _} =
             request(:post, "/1.0/certificates", context.admin, %{
               "certificate" => Trust.pem(context.other.der)
             })

    entries = stored(Trust.path(context.store.state))
    assert length(entries) == 2
    refute Enum.any?(entries, &Map.has_key?(&1, "scopes"))
    refute File.exists?(Trust.path(context.store.state, "docker"))
  end

  test "a certificate holds one scope", context do
    # Docker token for a certificate already trusted for Incus: consumed, 409.
    issued = docker_token!(context, context.admin)
    admin = Trust.fingerprint(context.admin.der)

    assert {:error, 409} =
             Enrollment.redeem(
               context.store,
               issued.secret,
               context.admin.der,
               DateTime.utc_now()
             )

    assert [{_, ^admin}] = redeemed(context)
    assert scoped(context.store) == [{"admin", ["incus"]}]

    # And an Incus create of a Docker certificate is a conflict.
    docker = docker_token!(context, context.docker, "docker-two")
    assert {200, _} = enroll(context.docker, docker.token)

    assert {409, _} =
             request(:post, "/1.0/certificates", context.admin, %{
               "certificate" => Trust.pem(context.docker.der)
             })

    assert scoped(context.store) == [{"admin", ["incus"]}, {"docker-two", ["docker"]}]
  end

  test "a second bound Docker token for a Docker certificate adds no duplicate", context do
    first = docker_token!(context, context.docker)
    assert {200, _} = enroll(context.docker, first.token)
    second = docker_token!(context, context.docker, "again")
    fingerprint = Trust.fingerprint(context.docker.der)

    assert {:ok, ^fingerprint} =
             Enrollment.redeem(
               context.store,
               second.secret,
               context.docker.der,
               DateTime.utc_now()
             )

    assert scoped(context.store) == [{"admin", ["incus"]}, {"macus-docker", ["docker"]}]
  end

  test "a Docker token is single-use and bound to its certificate", context do
    issued = docker_token!(context, context.docker)

    # Anyone else is refused before the token is consumed.
    assert {403, _} = enroll(context.other, issued.token)
    assert redeemed(context) == []

    assert {200, _} = enroll(context.docker, issued.token)

    # Replay by the same certificate (now trusted only for Docker, so
    # unauthenticated natively) or anyone else is refused.
    assert {403, _} = enroll(context.docker, issued.token)
    assert {403, _} = enroll(context.other, issued.token)
    assert length(redeemed(context)) == 1
    assert scoped(context.store) == [{"admin", ["incus"]}, {"macus-docker", ["docker"]}]
    refute_received {:backend, _, _}
  end

  test "the store refuses unbound or unknown token scopes", context do
    docker = Trust.fingerprint(context.docker.der)

    base = %{
      token_id: "0123456789abcdef",
      verifier: String.duplicate("a", 64),
      name: "bad",
      created_at: DateTime.utc_now(),
      expires_at: DateTime.add(DateTime.utc_now(), 600)
    }

    refute Macus.Store.TrustToken.changeset(Map.put(base, :scope, "docker")).valid?

    for scope <- ["admin", "Docker", "docker,incus"] do
      refute Macus.Store.TrustToken.changeset(
               Map.merge(base, %{scope: scope, client_fingerprint: docker})
             ).valid?
    end

    assert Macus.Store.TrustToken.changeset(
             Map.merge(base, %{scope: "docker", client_fingerprint: docker})
           ).valid?

    assert scoped(context.store) == [{"admin", ["incus"]}]
  end

  test "a fingerprint in both files trusts nothing and is never rewritten", context do
    docker_file = Trust.path(context.store.state, "docker")

    entry =
      context.admin.der |> Trust.entry("admin", "", DateTime.utc_now()) |> Map.delete("scopes")

    write_store!(docker_file, [entry])
    before = File.read!(docker_file)

    assert {:error, :invalid_store} = Trust.entries(context.store)
    assert {403, _} = request(:get, "/1.0/instances", context.admin)

    assert {:error, :unauthenticated} =
             Peer.resolve(context.store, context.admin.der, DateTime.utc_now())

    assert {:error, :invalid_store} = Trust.update(context.store, &{:ok, &1, :ok})
    assert File.read!(docker_file) == before
    refute_received {:backend, _, _}
  end

  test "an unsafe Docker file trusts nothing", context do
    issued = docker_token!(context, context.docker)
    assert {200, _} = enroll(context.docker, issued.token)
    File.chmod!(Trust.path(context.store.state, "docker"), 0o644)

    assert {:error, _} = Trust.entries(context.store)
    assert {403, _} = request(:get, "/1.0/instances", context.admin)

    assert {:error, :unauthenticated} =
             Peer.resolve(context.store, context.docker.der, DateTime.utc_now())
  end

  test "an expired Docker certificate does not resolve", context do
    issued = docker_token!(context, context.docker)
    assert {200, _} = enroll(context.docker, issued.token)
    later = DateTime.add(DateTime.utc_now(), 3 * 365 * 86_400)

    assert {:error, :unauthenticated} = Peer.resolve(context.store, context.docker.der, later)
    assert {:error, :unauthenticated} = Peer.resolve(context.store, nil, DateTime.utc_now())
  end

  defp redeemed(context) do
    {:ok, redemptions} = Enrollment.redemptions(context.store)
    Enum.map(redemptions, &{&1["id"], &1["fingerprint"]})
  end
end
