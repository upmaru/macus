import Foundation
import Macus
import MacusAppCore
import Testing

// add-native-app task 4.2: the channel client on `URLSessionWebSocketTask` with the pinning
// delegate, against a local TLS 1.3 server.

// Its standard base64 holds `+` and `/`, which must reach the server unchanged.
private let bearer = "macus.0123456789abcdef.>>>???~~~"
private let encoded = "bWFjdXMuMDEyMzQ1Njc4OWFiY2RlZi4+Pj4/Pz9+fn4"

private func connector(
  _ server: LiveServerFixture, pin: String? = nil, bearer: String? = bearer,
  identity: URLCredential? = nil, timeout: TimeInterval = 5
) -> GatewaySocketConnector {
  GatewaySocketConnector(
    url: server.url, pin: GatewayPin(fingerprint: pin ?? server.identity.fingerprint),
    bearer: bearer, clientIdentity: identity, timeout: timeout)
}

private func failure(_ connector: GatewaySocketConnector) async -> ChannelFailure? {
  do {
    let connection = try await connector.connect()
    connection.close()
    return nil
  } catch {
    return error
  }
}

@Test func theRecordedExchangeReplaysOverThePinnedSocket() async throws {
  let peer = RecordedPeer(try Recording.load())
  let server = try LiveServerFixture(.channels(peer))
  defer { server.stop() }
  let sleeps = Sleeps()
  let client = ChannelClient(connector: connector(server), sleep: sleeps.sleep)
  await replayRecording(client, sleeps, peer)

  // The bearer travelled only as Phoenix's auth_token subprotocol.
  #expect(server.upgrades.count == 1)
  #expect(server.upgrades.first?.subprotocols == ["phoenix", "base64url.bearer.phx.\(encoded)"])
  #expect(server.upgrades.first?.headers["origin"] == nil)
}

@Test func theUpgradeRequestCarriesTheCredentialOnlyInItsSubprotocolHeader() async throws {
  let server = try LiveServerFixture(
    .respond("HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"))
  defer { server.stop() }
  #expect(encoded.contains("+") && encoded.contains("/") && !encoded.contains("="))

  let refused = await failure(connector(server))
  #expect(refused == ChannelFailure(.refused, "The server refused the credentials", status: 403))
  #expect(refused?.retryable == false)

  let request = try #require(server.requests.first)
  let lines = request.components(separatedBy: "\r\n")
  #expect(lines.first == "GET /live/websocket?vsn=2.0.0 HTTP/1.1")
  #expect(!lines[0].contains(bearer) && !lines[0].contains(encoded))
  let fields = lines.dropFirst().compactMap { line -> (String, String)? in
    guard let colon = line.firstIndex(of: ":") else { return nil }
    return (
      line[..<colon].lowercased(),
      line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    )
  }
  #expect(
    fields.filter { $0.0 == "sec-websocket-protocol" }.map(\.1)
      == ["phoenix, base64url.bearer.phx.\(encoded)"])
  #expect(!fields.contains { $0.0 == "authorization" || $0.0 == "origin" || $0.0 == "cookie" })

  // Without a bearer credential, no subprotocol is asked for.
  _ = await failure(connector(server, bearer: nil))
  #expect(server.requests.count == 2)
  #expect(!server.requests[1].lowercased().contains("sec-websocket-protocol"))
}

// The server answers an admitted client that finds every socket slot taken with 503
// (`MacusWeb.LiveSocketTest` "bounds the number of sockets"), keeping 403 for credentials.
@Test func aFullSocketIsRetriedNotTreatedAsRefusedCredentials() async throws {
  let server = try LiveServerFixture(
    .respond("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"))
  defer { server.stop() }
  let busy = await failure(connector(server))
  #expect(busy?.kind == .unavailable)
  #expect(busy?.status == 503)
  #expect(busy?.retryable == true)

  // Through the client: it waits out the backoff and tries again instead of stopping.
  let sleeps = Sleeps()
  let channels = ChannelClient(connector: connector(server), sleep: sleeps.sleep)
  await channels.start()
  await until("retrying") {
    if case .retrying(let after, let failure) = await channels.state {
      return after == .seconds(1) && failure.status == 503
    }
    return false
  }
  await sleeps.release(.seconds(1))
  await until("the second attempt") { server.requests.count == 3 }
  await channels.stop()
}

@Test func aCertificateMismatchSendsNoCredential() async throws {
  let server = try LiveServerFixture(
    .respond("HTTP/1.1 101 Switching Protocols\r\n\r\n"), requestClientCertificate: true)
  defer { server.stop() }
  let client = try TestIdentity.make("macus-app")

  let mismatch = await failure(
    connector(server, pin: String(repeating: "ab", count: 32), identity: client.credential))
  #expect(mismatch?.kind == .certificateMismatch)
  #expect(mismatch?.retryable == false)
  // The handshake reached the server and went no further: no request byte, no bearer and no
  // client certificate.
  #expect(server.connections >= 1)
  #expect(server.received == 0)
  #expect(server.requests.isEmpty)
  #expect(server.clientCertificates.isEmpty)

  // Through the client, a mismatch stops it without another attempt.
  let sleeps = Sleeps()
  let channels = ChannelClient(
    connector: connector(server, pin: String(repeating: "cd", count: 32)), sleep: sleeps.sleep)
  await channels.start()
  await until("stopped") {
    if case .stopped(let failure) = await channels.state {
      return failure?.kind == .certificateMismatch
    }
    return false
  }
  #expect(sleeps.requested.isEmpty)
  #expect(server.received == 0)
}

@Test func theClientCertificateAnswersTheServersRequest() async throws {
  let peer = RecordedPeer(try Recording.load())
  let server = try LiveServerFixture(.channels(peer), requestClientCertificate: true)
  defer { server.stop() }
  let client = try TestIdentity.make("macus-app")

  let connection = try await connector(server, bearer: nil, identity: client.credential).connect()
  defer { connection.close() }
  #expect(server.clientCertificates == [client.fingerprint])
  // Certificate alone: no subprotocol carries a bearer.
  #expect(server.upgrades.first?.subprotocols.isEmpty == true)
  let heartbeat = #"[null,"1","phoenix","heartbeat",{}]"#
  try await connection.send(heartbeat)
  #expect(
    try await connection.receive()
      == #"[null,"1","phoenix","phx_reply",{"status":"ok","response":{}}]"#)
}

@Test func aServerThatIsNotListeningIsUnreachableAndRetried() async throws {
  let server = try LiveServerFixture(.respond(""))
  let url = server.url
  let fingerprint = server.identity.fingerprint
  server.stop()
  try await Task.sleep(for: .milliseconds(50))
  let gone = await failure(
    GatewaySocketConnector(
      url: url, pin: GatewayPin(fingerprint: fingerprint), bearer: bearer, timeout: 5))
  #expect(gone?.kind == .unreachable)
  #expect(gone?.retryable == true)
}

// A stalled upgrade must not outlive whoever was waiting for it. The timeout is far longer than
// the waits below, so only cancellation can close these sockets in time.

@Test func cancellingAConnectDuringAStalledUpgradeClosesTheSocket() async throws {
  let server = try LiveServerFixture(.stall)
  defer { server.stop() }
  let stalled = connector(server, timeout: 60)

  let attempt = Task { await failure(stalled) }
  await until("the upgrade request") { server.requests.count == 1 }
  attempt.cancel()
  let result = await attempt.value
  #expect(result?.kind == .closed)
  await until("the socket closed") { server.closed == 1 }
}

@Test func stoppingTheClientDuringAStalledUpgradeClosesTheSocket() async throws {
  let server = try LiveServerFixture(.stall)
  defer { server.stop() }
  let sleeps = Sleeps()
  let channels = ChannelClient(connector: connector(server, timeout: 60), sleep: sleeps.sleep)

  await channels.start()
  await until("the upgrade request") { server.requests.count == 1 }
  await channels.stop()
  await until("the socket closed") { server.closed == 1 }

  // Starting again opens one new socket, and stopping closes that one too.
  await channels.start()
  await until("the second upgrade request") { server.requests.count == 2 }
  #expect(server.connections == 2)
  await channels.stop()
  await until("both sockets closed") { server.closed == 2 }
  #expect(sleeps.requested.isEmpty)
}
