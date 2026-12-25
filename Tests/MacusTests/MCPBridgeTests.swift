import Darwin
import Foundation
import Network
import Testing

@testable import Macus

// Task 3.1 of add-first-run-onboarding: `macus mcp` carries MCP between an agent's stdio and the
// gateway's `/mcp`, unchanged and at most once.

private let agentToken = "macus.fedcba9876543210.\(String(repeating: "B", count: 43))"

/// A bridge in this process, with the agent's ends of its pipes.
private final class Agent: @unchecked Sendable {
  let tokenFile: URL
  private let input = Pipe()
  private let output = Pipe()
  private let lock = NSLock()
  private var buffer = Data()
  private var diagnostics: [String] = []
  private var ended = false
  private var bridge: Task<Void, Never>?

  init(state: URL, token: String = agentToken, tokenFile: URL? = nil) throws {
    self.tokenFile =
      tokenFile ?? URL(fileURLWithPath: "/private/tmp/macust\(UUID().uuidString.prefix(8))")
    let tokenFile = self.tokenFile
    try writePrivate(Data((token + "\n").utf8), to: tokenFile)
    let bridge = try MCPBridge(
      stateDirectory: state, tokenFile: MCPTokenFile(path: tokenFile.path),
      input: input.fileHandleForReading.fileDescriptor,
      output: output.fileHandleForWriting.fileDescriptor,
      diagnose: { [weak self] text in self?.lock.withLock { self?.diagnostics.append(text) } })
    self.bridge = Task { [weak self] in
      await bridge.run()
      self?.lock.withLock { self?.ended = true }
    }
  }

  var stderr: [String] { lock.withLock { diagnostics } }
  var hasEnded: Bool { lock.withLock { ended } }

  func send(_ text: String) throws { try send(Data((text + "\n").utf8)) }
  func send(_ data: Data) throws { try input.fileHandleForWriting.write(contentsOf: data) }
  func closeInput() throws { try input.fileHandleForWriting.close() }

  /// The next line the agent reads, or nil when none comes in time.
  func line(within seconds: Double = 5) async throws -> String? {
    let descriptor = output.fileHandleForReading.fileDescriptor
    return try await SocketIO.run { [self] in
      let deadline = Date(timeIntervalSinceNow: seconds)
      while true {
        if let end = buffer.firstIndex(of: 10) {
          let line = String(decoding: buffer[..<end], as: UTF8.self)
          buffer = Data(buffer[(end + 1)...])
          return line
        }
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let left = deadline.timeIntervalSinceNow
        guard left > 0, poll(&ready, 1, Int32(left * 1_000) + 1) > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let count = read(descriptor, &bytes, bytes.count)
        guard count > 0 else { return nil }
        buffer.append(contentsOf: bytes[..<count])
      }
    }
  }

  func object(within seconds: Double = 5) async throws -> [String: Any] {
    let line = try #require(await line(within: seconds))
    return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
  }

  /// Ends the bridge as an agent does, and removes the token file.
  func close() {
    try? input.fileHandleForWriting.close()
    try? FileManager.default.removeItem(at: tokenFile)
  }
}

private func eventually(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
  let deadline = Date(timeIntervalSinceNow: seconds)
  while Date() < deadline {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return condition()
}

private func call(_ id: String, _ method: String, _ params: String = "") -> String {
  let meta =
    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
  return
    #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{\#(params)\#(params.isEmpty ? "" : ",")\#(meta)}}"#
}

private func http(_ status: String, _ type: String? = nil, _ body: String = "") -> Data {
  httpMessage(
    status: "HTTP/1.1 \(status)",
    headers: (type.map { ["Content-Type: \($0)"] } ?? [])
      + ["Content-Length: \(body.utf8.count)", "Connection: close"], body: Data(body.utf8))
}

private func json(_ body: String) -> Data { http("200 OK", "application/json", body) }

private func result(_ request: Data) -> String {
  let id = MCPRequestID((try? jsonObject(request))?["id"])?.json ?? "null"
  return #"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#
}

/// The `data` of a JSON-RPC error.
private func errorData(_ object: [String: Any]) -> [String: Any]? {
  (object["error"] as? [String: Any])?["data"] as? [String: Any]
}

/// Connections a test holds open.
private final class Held: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [(connection: NWConnection, request: ScriptedGateway.Request)] = []
  private var closed = 0

  var count: Int { lock.withLock { items.count } }
  var closedCount: Int { lock.withLock { closed } }

  func hold(_ connection: NWConnection, _ request: ScriptedGateway.Request) {
    lock.withLock { items.append((connection, request)) }
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [self] _, _, done, error in
      if done || error != nil { lock.withLock { closed += 1 } }
    }
  }

  func send(_ index: Int, _ data: Data, end: Bool = false) {
    let connection = lock.withLock { items[index].connection }
    // Each piece is complete, or the network framework holds the last one back.
    connection.send(
      content: data, contentContext: end ? .finalMessage : .defaultMessage, isComplete: true,
      completion: .contentProcessed { _ in if end { connection.cancel() } })
  }

  func answer(_ index: Int) {
    let request = lock.withLock { items[index].request }
    send(index, json(result(request.body)), end: true)
  }
}

// MARK: Messages

@Test func bridgeSendsEachMessageUnchangedAndReturnsTheReplyUnchanged() async throws {
  // Spacing, key order and escapes that re-encoding would change.
  let reply = #"{ "id" : "s-1", "result":{"z":1.0,"a":"\u00e9\/"},  "jsonrpc":"2.0"}"#
  let gateway = try ScriptedGateway { _, _, _ in json(reply) }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }

  let search = call(
    #""s-1""#, "tools/call", #""name":"search", "arguments":{"query":"inst\u0061nce","n":1.0}"#)
  try agent.send(search)
  #expect(try await agent.line() == reply)

  let request = try #require(gateway.requests().first)
  #expect(request.method == "POST")
  #expect(request.path == "/mcp")
  #expect(request.body == Data(search.utf8))
  #expect(request.headers["authorization"] == "Bearer \(agentToken)")
  #expect(request.headers["mcp-protocol-version"] == "2026-07-28")
  #expect(request.headers["mcp-method"] == "tools/call")
  #expect(request.headers["mcp-name"] == "search")
  #expect(request.headers["content-type"] == "application/json")
  #expect(request.headers["accept"] == "application/json, text/event-stream")
  #expect(request.headers["mcp-session-id"] == nil)
  #expect(gateway.requests().count == 1)
  #expect(agent.stderr.isEmpty)
}

@Test func headersFollowTheMessage() throws {
  func headers(_ text: String) throws -> [String: String] {
    try MCPMessage(line: Data(text.utf8)).headers
  }
  let discover = try headers(call("1", "server/discover"))
  #expect(discover == ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "server/discover"])
  #expect(
    try headers(call("1", "resources/read", #""uri":"file:///x""#))["Mcp-Name"] == "file:///x")
  #expect(
    try headers(call("1", "tools/call", #""name":"Hello, 世界""#))["Mcp-Name"]
      == "=?base64?SGVsbG8sIOS4lueVjA==?=")
  #expect(MCPMessage.headerValue(" a") == "=?base64?IGE=?=")
  #expect(MCPMessage.headerValue("a\r\nX: y") == "=?base64?YQ0KWDogeQ==?=")
  #expect(MCPMessage.headerValue("=?base64?YQ==?=") == "=?base64?PT9iYXNlNjQ/WVE9PT89?=")
  // A value no header can carry is left out, never cut or escaped.
  #expect(try headers(#"{"jsonrpc":"2.0","id":1,"method":"a\r\nX: y"}"#).isEmpty)
  #expect(
    try headers(
      #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
      == ["MCP-Protocol-Version": "2025-06-18", "Mcp-Method": "initialize"])
}

@Test func requestIDsKeepTheirType() {
  #expect(MCPRequestID(1)?.json == "1")
  #expect(MCPRequestID("1")?.json == #""1""#)
  #expect(MCPRequestID(1) != MCPRequestID("1"))
  #expect(MCPRequestID("a/\"b")?.json == #""a/\"b""#)
  #expect(MCPRequestID(NSNumber(value: Int64.max))?.json == "9223372036854775807")
  for value: Any? in [nil, true, NSNull(), [1], ["a": 1]] { #expect(MCPRequestID(value) == nil) }
}

/// The gateway knows only MCP 2026-07-28. A client of an earlier version has to learn that, so
/// its `initialize` arrives as it is and the refusal, which has no ID over HTTP, gets one.
@Test func earlierHandshakeIsRefusedWithTheRequestsID() async throws {
  let gateway = try ScriptedGateway { _, _, _ in
    http(
      "400 Bad Request", "application/json; charset=utf-8",
      #"{"jsonrpc":"2.0","error":{"code":-32022,"message":"Unsupported","data":{"supported":["2026-07-28"]}}}"#
    )
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  let initialize =
    #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
  try agent.send(initialize)
  let answer = try await agent.object()
  #expect(answer["id"] as? Int == 0)
  #expect((answer["error"] as? [String: Any])?["code"] as? Int == -32_022)
  #expect(errorData(answer)?["supported"] as? [String] == ["2026-07-28"])
  #expect(gateway.requests().map(\.body) == [Data(initialize.utf8)])
}

@Test func notificationsWriteNothing() async throws {
  let gateway = try ScriptedGateway { _, _, body in
    String(decoding: body, as: UTF8.self).contains("refused")
      ? http(
        "400 Bad Request", "application/json",
        #"{"jsonrpc":"2.0","error":{"code":-32600,"message":"No"}}"#)
      : body.isEmpty || (try? jsonObject(body))?["id"] != nil
        ? json(result(body)) : http("202 Accepted")
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(#"{"jsonrpc":"2.0","method":"notifications/accepted"}"#)
  #expect(await eventually { gateway.requests().count == 1 })
  try agent.send(#"{"jsonrpc":"2.0","method":"notifications/refused"}"#)
  #expect(await eventually { agent.stderr.count == 1 })
  #expect(agent.stderr.first?.contains("HTTP 400") == true)
  // An answer to the server is not sent, and blank lines are nothing.
  try agent.send(#"{"jsonrpc":"2.0","id":4,"result":{}}"#)
  try agent.send("\r")
  try agent.send(call("5", "tools/list"))
  // The first line the agent sees belongs to the request.
  #expect(try await agent.object()["id"] as? Int == 5)
  #expect(gateway.requests().count == 3)
}

// MARK: Streams

@Test func streamedMessagesArriveOneByOne() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(call("7", "tools/call", #""name":"execute""#))
  #expect(await eventually { held.count == 1 })

  let progress = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#
  held.send(
    0,
    httpMessage(
      headers: ["Content-Type: text/event-stream", "Connection: close"],
      body: Data(": hello\r\n\r\nevent: message\r\ndata: \(progress)\r\n\r\n".utf8)))
  // It comes while the stream is still open.
  #expect(try await agent.line() == progress)
  // One message on two data lines, in pieces: still one line for the agent.
  held.send(0, Data("id: 1\ndata: {\"jsonrpc\":\"2.0\",\"id\":7,\nda".utf8))
  try await Task.sleep(for: .milliseconds(50))
  held.send(0, Data("ta: \"result\":{}}\n\n".utf8), end: true)
  #expect(try await agent.line() == #"{"jsonrpc":"2.0","id":7, "result":{}}"#)
  #expect(try await agent.line(within: 0.2) == nil)
  #expect(gateway.requests().count == 1)
}

@Test func aStreamThatEndsWithoutAnAnswerIsAnError() async throws {
  let gateway = try ScriptedGateway { _, _, _ in
    http("200 OK", "text/event-stream", "data: {\"jsonrpc\":\"2.0\",\"method\":\"n\"}\n\n")
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(call("1", "tools/list"))
  #expect(try await agent.object()["method"] as? String == "n")
  let answer = try await agent.object()
  #expect(answer["id"] as? Int == 1)
  #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
  #expect(errorData(answer)?["dispatched"] as? Bool == true)
}

@Test func eventStreamLineEndings() {
  for ending in ["\n", "\r\n", "\r"] {
    var whole = MCPEventStream()
    var bytewise = MCPEventStream()
    let text = [
      ":c", "data:a", "data: b", "", "data", "", "event: x", "", "data: c", "", "data: d",
    ]
    .joined(separator: ending)
    let expected = [Data("a\nb".utf8), Data("c".utf8)]
    #expect(whole.append(Data(text.utf8)) == expected)
    #expect(Data(text.utf8).flatMap { bytewise.append(Data([$0])) } == expected)
  }
}

// MARK: Limits

@Test func atMostEightRequestsRunAtOnce() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  for id in 1...10 { try agent.send(call("\(id)", "tools/list")) }
  #expect(await eventually { held.count == 8 })
  try await Task.sleep(for: .milliseconds(200))
  #expect(held.count == 8)
  // An answer makes room for one more, and answers may come in any order.
  held.answer(5)
  _ = try await agent.object()
  #expect(await eventually { held.count == 9 })
  var answered = 1
  for index in 0..<9 where index != 5 { held.answer(index) }
  #expect(await eventually { held.count == 10 })
  held.answer(9)
  while answered < 10 {
    #expect(try await agent.object()["result"] != nil)
    answered += 1
  }
  #expect(gateway.requests().count == 10)
}

@Test func largeAndMalformedLinesAreAnsweredHere() async throws {
  let gateway = try ScriptedGateway { _, _, body in json(result(body)) }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  @Sendable func padded(_ id: String, to size: Int) -> Data {
    let empty = call(id, "tools/list", #""x":"""#)
    let text = call(
      id, "tools/list", #""x":"\#(String(repeating: "a", count: size - empty.utf8.count))""#)
    return Data((text + "\n").utf8)
  }
  try await SocketIO.run { try agent.send(padded("1", to: 1_048_577)) }
  let large = try await agent.object()
  #expect(large["id"] as? Int == 1)
  #expect(errorData(large)?["code"] as? String == "message_too_large")
  #expect(gateway.requests().isEmpty)
  // The limit itself is allowed.
  try await SocketIO.run { try agent.send(padded("2", to: 1_048_576)) }
  #expect(try await agent.object()["result"] != nil)
  #expect(gateway.requests().first?.body.count == 1_048_576)

  for (line, code) in [("{\"a\":", -32_700), ("[1]", -32_600), ("7", -32_600)] {
    try agent.send(line)
    let answer = try await agent.object()
    #expect(answer["id"] is NSNull)
    #expect((answer["error"] as? [String: Any])?["code"] as? Int == code)
  }
  try agent.send(Data([0x22, 0xFF, 0x22, 0x0A]))
  #expect((try await agent.object()["error"] as? [String: Any])?["code"] as? Int == -32_700)
  // It still works.
  try agent.send(call("3", "tools/list"))
  #expect(try await agent.object()["id"] as? Int == 3)
  #expect(gateway.requests().count == 2)
}

// MARK: The gateway goes away

@Test func aRestartOnANewPortNeedsNoNewBridge() async throws {
  let first = try ScriptedGateway { _, _, body in json(result(body)) }
  let state = URL(fileURLWithPath: "/private/tmp/macusr\(UUID().uuidString.prefix(8))")
  defer { try? FileManager.default.removeItem(at: state) }
  // The state exists, but nothing is published yet.
  try FileManager.default.createDirectory(
    at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  let agent = try Agent(state: state)
  defer { agent.close() }
  func unavailable(_ id: Int) async throws {
    try agent.send(call("\(id)", "tools/list"))
    let answer = try await agent.object()
    #expect(answer["id"] as? Int == id)
    #expect((answer["error"] as? [String: Any])?["code"] as? Int == -31_000)
    #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
    #expect(errorData(answer)?["dispatched"] as? Bool == false)
  }
  try await unavailable(1)

  // Only the endpoint: the bridge never needs the CLI's own credential.
  try writeEndpointMetadata(
    directory: state, url: first.url, fingerprint: first.identity.fingerprint)
  try agent.send(call("2", "tools/list"))
  #expect(try await agent.object()["result"] != nil)

  first.stop()
  try await unavailable(3)
  try await unavailable(4)
  // Each condition once, not once per message.
  #expect(agent.stderr.count == 2)

  let second = try ScriptedGateway { _, _, body in json(result(body)) }
  defer { second.stop() }
  #expect(second.port != first.port)
  try writeEndpointMetadata(
    directory: state, url: second.url, fingerprint: second.identity.fingerprint)
  try agent.send(call("5", "tools/list"))
  #expect(try await agent.object()["result"] != nil)
  // The refused messages were not kept and sent later.
  #expect(second.requests().count == 1)
}

@Test func aLostRequestIsNeverSentAgain() async throws {
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, _ in
    connection.cancel()
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(call("1", "tools/call", #""name":"execute""#))
  let answer = try await agent.object()
  #expect(answer["id"] as? Int == 1)
  #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
  // It may have run, and the agent is told so.
  #expect(errorData(answer)?["dispatched"] as? Bool == true)
  try await Task.sleep(for: .milliseconds(300))
  #expect(gateway.requests().count == 1)
  #expect(gateway.connectionCount == 1)
}

@Test func anotherCertificateOlderTLSAndRedirectsAreRefused() async throws {
  let gateway = try ScriptedGateway { _, _, body in json(result(body)) }
  defer { gateway.stop() }
  try gateway.publish(fingerprint: String(repeating: "0", count: 64))
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(call("1", "tools/list"))
  let answer = try await agent.object()
  #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
  #expect(errorData(answer)?["dispatched"] as? Bool == false)
  #expect(gateway.requests().isEmpty)

  let old = try ScriptedGateway(tlsVersion: .TLSv12) { _, _, body in json(result(body)) }
  defer { old.stop() }
  let oldAgent = try Agent(state: old.directory)
  defer { oldAgent.close() }
  try oldAgent.send(call("1", "tools/list"))
  #expect(errorData(try await oldAgent.object())?["dispatched"] as? Bool == false)
  #expect(old.requests().isEmpty)

  let target = gateway.url
  let redirecting = try ScriptedGateway { _, _, _ in
    httpMessage(
      status: "HTTP/1.1 307 Temporary Redirect",
      headers: ["Location: \(target)/mcp", "Content-Length: 0"])
  }
  defer { redirecting.stop() }
  let redirected = try Agent(state: redirecting.directory)
  defer { redirected.close() }
  try redirected.send(call("1", "tools/list"))
  #expect(errorData(try await redirected.object())?["code"] as? String == "macus_unavailable")
  #expect(gateway.requests().isEmpty)
}

@Test func anAnswerThatIsNotMCPNeverReachesTheAgent() async throws {
  let bodies = [
    json("<html>"), json("{}"), json(#"{"jsonrpc":"2.0","id":99,"result":{}}"#),
    http("503 Service Unavailable", "application/json", #"{"error":{"code":"unavailable"}}"#),
    http("202 Accepted"),
  ]
  let gateway = try ScriptedGateway { _, _, body in
    let id = ((try? jsonObject(body))?["id"] as? Int) ?? 0
    return bodies[id]
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  for id in bodies.indices {
    try agent.send(call("\(id)", "tools/list"))
    let answer = try await agent.object()
    #expect(answer["id"] as? Int == id)
    #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
  }
}

// MARK: Tokens

@Test func aRefusedTokenIsNamedAndAReplacedOneIsUsed() async throws {
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  let fresh = "macus.0000000000000001.\(String(repeating: "C", count: 43))"
  gateway.takeover = { connection, request in
    let reply =
      request.headers["authorization"] == "Bearer \(fresh)"
      ? json(result(request.body))
      : httpMessage(
        status: "HTTP/1.1 401 Unauthorized",
        headers: [
          #"WWW-Authenticate: Bearer error="invalid_token""#, "Content-Type: application/json",
          "Content-Length: 60",
        ], body: Data(#"{"jsonrpc":"2.0","error":{"code":-32600,"message":"refused"}}"#.utf8))
    connection.send(
      content: reply, contentContext: .finalMessage, isComplete: true,
      completion: .contentProcessed { _ in connection.cancel() })
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  func refused(_ id: Int) async throws -> String {
    try agent.send(call("\(id)", "tools/list"))
    let answer = try await agent.object()
    #expect(answer["id"] as? Int == id)
    #expect((answer["error"] as? [String: Any])?["code"] as? Int == -31_001)
    #expect(errorData(answer)?["code"] as? String == "token_invalid")
    let command = try #require(errorData(answer)?["command"] as? String)
    #expect(command.contains("server token issue"))
    #expect(command.contains(agent.tokenFile.path))
    return (answer["error"] as? [String: Any])?["message"] as? String ?? ""
  }
  _ = try await refused(1)
  #expect(gateway.requests().count == 1)

  // The rules for the file hold for every request, not only at the start.
  #expect(chmod(agent.tokenFile.path, 0o644) == 0)
  #expect(try await refused(2).contains("0644"))
  try FileManager.default.removeItem(at: agent.tokenFile)
  #expect(try await refused(3).contains("does not exist"))
  #expect(gateway.requests().count == 1)

  try writePrivate(Data(fresh.utf8), to: agent.tokenFile)
  try agent.send(call("4", "tools/list"))
  #expect(try await agent.object()["result"] != nil)
  #expect(!agent.stderr.joined().contains(String(repeating: "B", count: 43)))
}

@Test func aSilentGatewayStillGetsTheVersionCheckAnswered() async throws {
  let gateway = try ScriptedGateway { _, _, body in json(result(body)) }
  defer { gateway.stop() }
  // Takes each request and answers only what is no version check.
  gateway.takeover = { _, request in
    String(decoding: request.body, as: UTF8.self).contains("server/discover")
  }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  let start = ContinuousClock.now
  try agent.send(call("1", "server/discover"))
  let answer = try await agent.object()
  #expect(ContinuousClock.now - start < .seconds(8))
  #expect(answer["id"] as? Int == 1)
  #expect(errorData(answer)?["code"] as? String == "macus_unavailable")
  try agent.send(call("2", "tools/list"))
  #expect(try await agent.object()["result"] != nil)
  #expect(gateway.requests().count == 2)
}

@Test func anAgentClientIsToldToAddItselfAgain() async throws {
  let gateway = try ScriptedGateway { _, _, _ in
    httpMessage(status: "HTTP/1.1 401 Unauthorized", headers: ["Content-Length: 0"], body: Data())
  }
  defer { gateway.stop() }
  let clients = gateway.directory.appendingPathComponent("clients")
  try FileManager.default.createDirectory(at: clients, withIntermediateDirectories: false)
  let agent = try Agent(
    state: gateway.directory, tokenFile: clients.appendingPathComponent("claude.token"))
  defer { agent.close() }
  let command = "macus --state-dir \(gateway.directory.path) mcp client add claude"
  func expectRepair(_ id: Int) async throws {
    try agent.send(call("\(id)", "tools/list"))
    let answer = try await agent.object()
    #expect(errorData(answer)?["code"] as? String == "token_invalid")
    #expect(errorData(answer)?["command"] as? String == command)
    let message = (answer["error"] as? [String: Any])?["message"] as? String ?? ""
    #expect(
      message.contains(command) && message.contains("looking only, unless you add --allow-changes"))
    #expect(!message.contains("server token issue"))
  }
  // Refused by the gateway, and after the client was removed with its file.
  try await expectRepair(1)
  try FileManager.default.removeItem(at: agent.tokenFile)
  try await expectRepair(2)
}

@Test func theTokenFileMustBePrivate() throws {
  let directory = URL(fileURLWithPath: "/private/tmp/macusf\(UUID().uuidString.prefix(8))")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: directory) }
  let file = directory.appendingPathComponent("token")
  func problem(_ url: URL) -> String? {
    do {
      _ = try MCPTokenFile(path: url.path).read()
      return nil
    } catch { return error.message }
  }
  #expect(problem(file)?.contains("does not exist") == true)
  try writePrivate(Data("macus.a.b\n".utf8), to: file)
  #expect(try MCPTokenFile(path: file.path).read() == "macus.a.b")
  for mode: mode_t in [0o644, 0o640, 0o700, 0o400] {
    #expect(chmod(file.path, mode) == 0)
    #expect(problem(file)?.contains("0" + String(mode, radix: 8)) == true)
  }
  #expect(chmod(file.path, 0o600) == 0)
  let link = directory.appendingPathComponent("link")
  #expect(symlink(file.path, link.path) == 0)
  #expect(problem(link)?.contains("is a link") == true)
  #expect(problem(directory)?.contains("not a regular file") == true)
  let fifo = directory.appendingPathComponent("fifo")
  #expect(mkfifo(fifo.path, 0o600) == 0)
  #expect(problem(fifo)?.contains("not a regular file") == true)
  for content in ["", "\n", "two words", "a\nb", String(repeating: "a", count: 4_097)] {
    try writePrivate(Data(content.utf8), to: file)
    #expect(problem(file)?.contains("does not hold a token") == true)
  }
}

// MARK: Ending

@Test func cancellingARequestClosesItsConnection() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  for id in 1...9 { try agent.send(call("\(id)", "tools/list")) }
  #expect(await eventually { held.count == 8 })
  // One that waits is never sent, one that runs is closed, and an unknown one is ignored.
  for id in ["9", "1", #""1""#] {
    try agent.send(
      #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#)
  }
  #expect(await eventually { held.closedCount == 1 })
  try agent.send(call("10", "tools/list"))
  #expect(await eventually { held.count == 9 })
  held.answer(8)
  #expect(try await agent.object()["id"] as? Int == 10)
  // Neither cancelled request gets an answer, and the notification itself was not sent.
  #expect(try await agent.line(within: 0.2) == nil)
  let sent = gateway.requests().map { String(decoding: $0.body, as: UTF8.self) }
  #expect(sent.count == 9)
  #expect(!sent.contains { $0.contains("cancelled") || $0.contains(#""id":9,"#) })
  #expect(agent.stderr.isEmpty)
}

@Test func aFullQueueRefusesMoreAndStillCancels() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  let full = MCPBridge.maximumRequests + MCPBridge.maximumWaiting
  for id in 1...full { try agent.send(call("\(id)", "tools/list")) }
  #expect(await eventually { held.count == 8 })
  try agent.send(call("\(full + 1)", "tools/list"))
  let refused = try await agent.object()
  #expect(refused["id"] as? Int == full + 1)
  #expect(errorData(refused)?["code"] as? String == "too_many_requests")
  #expect(errorData(refused)?["dispatched"] as? Bool == false)

  // Request 9 is the next in the queue. Cancelled first, it is not sent when 1 makes room.
  for id in [9, 1] {
    try agent.send(
      #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#)
  }
  #expect(await eventually { held.closedCount == 1 && held.count == 9 })
  let sent = gateway.requests().map { String(decoding: $0.body, as: UTF8.self) }
  #expect(!sent.contains { $0.contains(#""id":9,"#) || $0.contains(#""id":\#(full + 1),"#) })
}

@Test func anAgentThatReadsNothingIsStillHeard() async throws {
  let held = Held()
  let big = String(repeating: "x", count: 1_000_000)
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    if String(decoding: request.body, as: UTF8.self).contains(#""id":1,"#) {
      held.hold(connection, request)
    } else {
      connection.send(
        content: json(#"{"jsonrpc":"2.0","id":2,"result":{"text":"\#(big)"}}"#),
        contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }
    return true
  }
  defer { gateway.stop() }
  // Read afterwards, every line is whole and in order.
  let slow = try Agent(state: gateway.directory)
  defer { slow.close() }
  try slow.send(call("2", "tools/list"))
  try await Task.sleep(for: .milliseconds(300))
  for _ in 0..<3 { try slow.send("not JSON") }
  #expect(((try await slow.object())["result"] as? [String: Any])?["text"] as? String == big)
  for _ in 0..<3 {
    #expect(errorData(try await slow.object())?["code"] as? String == "parse_error")
  }

  // With its output full, the bridge still sees a cancellation and the end of its input.
  let agent = try Agent(state: gateway.directory)
  defer { agent.close() }
  try agent.send(call("1", "tools/list"))
  try agent.send(call("2", "tools/list"))
  #expect(await eventually { held.count == 1 })
  try await Task.sleep(for: .milliseconds(300))
  for _ in 0..<3 { try agent.send("not JSON") }
  try agent.send(
    #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
  #expect(await eventually { held.closedCount == 1 })
  #expect(!agent.hasEnded)
  try agent.closeInput()
  #expect(await eventually(MCPBridge.drainTime + 2) { agent.hasEnded })
}

@Test func closingStdinEndsTheBridgeAndItsRequests() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  for (count, running) in [(1, 1), (MCPBridge.maximumRequests + MCPBridge.maximumWaiting, 8)] {
    let before = (held.count, held.closedCount)
    let agent = try Agent(state: gateway.directory)
    defer { agent.close() }
    for id in 1...count { try agent.send(call("\(id)", "tools/list")) }
    #expect(await eventually { held.count == before.0 + running })
    try agent.closeInput()
    #expect(await eventually { agent.hasEnded })
    #expect(await eventually { held.closedCount == before.1 + running })
    #expect(try await agent.line(within: 0.1) == nil)
    #expect(held.count == before.0 + running)
    #expect(agent.stderr.isEmpty)
  }
}

// MARK: The command

/// `macus mcp` as an agent starts it, with a home of its own.
private final class BridgeProcess {
  let process = Process()
  let home: URL
  let input = Pipe()
  let output = Pipe()
  let errors = Pipe()

  init(_ arguments: [String]) throws {
    home = URL(fileURLWithPath: "/private/tmp/macush\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(
      at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    process.executableURL = try macusExecutable()
    process.arguments = arguments
    process.environment = [
      "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path,
      "PATH": "/usr/bin:/bin",
    ]
    process.currentDirectoryURL = home
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    try process.run()
  }

  func send(_ text: String) throws {
    try input.fileHandleForWriting.write(contentsOf: Data((text + "\n").utf8))
  }

  /// Everything a pipe still gives until the process closes it.
  func rest(_ pipe: Pipe) async throws -> String {
    let handle = pipe.fileHandleForReading
    return try await SocketIO.run {
      String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
    }
  }

  func close() {
    if process.isRunning { process.terminate() }
    try? FileManager.default.removeItem(at: home)
  }
}

@Test func theCommandServesAnAgentAndKeepsSecretsToItself() async throws {
  let marker = "marker-\(UUID().uuidString)"
  let gateway = try ScriptedGateway { _, _, body in
    let text = String(decoding: body, as: UTF8.self)
    if text.contains("server/discover") {
      return json(
        #"{"jsonrpc":"2.0","id":0,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}"#
      )
    }
    if text.contains(#""lost""#) { return Data() }
    return json(
      #"{"jsonrpc":"2.0","id":\#(MCPRequestID((try? jsonObject(body))?["id"])?.json ?? "null"),"result":{"echo":"\#(marker)"}}"#
    )
  }
  defer { gateway.stop() }
  let token = gateway.directory.appendingPathComponent("agent.token")
  try writePrivate(Data((agentToken + "\n").utf8), to: token)
  let agent = try BridgeProcess([
    "mcp", "--token-file", token.path, "--state-dir", gateway.directory.path,
  ])
  defer { agent.close() }
  try agent.send(call("0", "server/discover"))
  try agent.send(call("1", "tools/call", #""name":"search","arguments":{"query":"\#(marker)"}"#))
  try agent.send(call("2", "tools/call", #""name":"execute","arguments":{"x":"\#(marker)"}"#))
  try agent.send(call("3", "tools/call", #""name":"lost","arguments":{"x":"\#(marker)"}"#))
  try agent.send("{\"\(marker)")
  let handle = agent.output.fileHandleForReading
  let lines = try await SocketIO.run {
    var data = Data()
    while data.filter({ $0 == 10 }).count < 5 {
      let chunk = handle.availableData
      if chunk.isEmpty { break }
      data.append(chunk)
    }
    return String(decoding: data, as: UTF8.self).split(separator: "\n")
  }
  #expect(lines.count == 5)
  // Only whole protocol messages on stdout.
  for line in lines {
    #expect(try jsonObject(Data(line.utf8))["jsonrpc"] as? String == "2.0")
  }
  try agent.input.fileHandleForWriting.close()
  #expect(try await agent.rest(agent.output).isEmpty)
  #expect(await eventually { !agent.process.isRunning })
  #expect(agent.process.terminationStatus == 0)

  let secret = String(repeating: "B", count: 43)
  let errors = try await agent.rest(agent.errors)
  #expect(errors.contains("macus mcp: The connection to the Macus server"))
  #expect(!errors.contains(marker))
  #expect(!errors.contains(secret))
  // Nothing on disk either, in the state or in the home and temporary directory it was given.
  for directory in [agent.home, gateway.directory] {
    let names = try FileManager.default.subpathsOfDirectory(atPath: directory.path)
    for file in names.map(directory.appendingPathComponent) where file.path != token.path {
      guard let data = try? Data(contentsOf: file) else { continue }
      #expect(data.range(of: Data(marker.utf8)) == nil, "\(file.path)")
      #expect(data.range(of: Data(secret.utf8)) == nil, "\(file.path)")
    }
  }
}

@Test func theCommandEndsWhenTheAgentEndsIt() async throws {
  let held = Held()
  let gateway = try ScriptedGateway { _, _, _ in Data() }
  gateway.takeover = { connection, request in
    held.hold(connection, request)
    return true
  }
  defer { gateway.stop() }
  let token = gateway.directory.appendingPathComponent("agent.token")
  try writePrivate(Data(agentToken.utf8), to: token)
  let agent = try BridgeProcess([
    "--state-dir", gateway.directory.path, "mcp", "--token-file", token.path,
  ])
  defer { agent.close() }
  try agent.send(call("1", "tools/list"))
  #expect(await eventually { held.count == 1 })
  agent.process.terminate()
  #expect(await eventually { !agent.process.isRunning })
  #expect(await eventually { held.closedCount == 1 })
  #expect(try await agent.rest(agent.output).isEmpty)
}

@Test func theCommandRefusesBadArgumentsAndTokenFiles() async throws {
  let gateway = try ScriptedGateway { _, _, body in json(result(body)) }
  defer { gateway.stop() }
  let state = ["--state-dir", gateway.directory.path]
  let token = gateway.directory.appendingPathComponent("agent.token")
  try writePrivate(Data(agentToken.utf8), to: token)
  #expect(chmod(token.path, 0o644) == 0)
  let link = gateway.directory.appendingPathComponent("link.token")
  #expect(symlink(token.path, link.path) == 0)
  let missing = gateway.directory.appendingPathComponent("missing.token")
  for (file, problem) in [(token, "0644"), (link, "is a link"), (missing, "does not exist")] {
    // It keeps running, so that the agent is told what is wrong, and sends nothing.
    let agent = try BridgeProcess(state + ["mcp", "--token-file", file.path])
    defer { agent.close() }
    try agent.send(call("1", "server/discover"))
    try agent.send(call("2", "tools/list"))
    let handle = agent.output.fileHandleForReading
    let answers = try await SocketIO.run {
      var data = Data()
      while data.filter({ $0 == 10 }).count < 2 {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        data.append(chunk)
      }
      return data.split(separator: 10)
    }
    #expect(answers.count == 2)
    for answer in answers {
      let object = try jsonObject(Data(answer))
      #expect(errorData(object)?["code"] as? String == "token_invalid")
      let message = (object["error"] as? [String: Any])?["message"] as? String ?? ""
      #expect(message.contains(file.path) && message.contains(problem))
    }
    #expect(agent.process.isRunning)
    try agent.input.fileHandleForWriting.close()
    let errors = try await agent.rest(agent.errors)
    #expect(errors.contains(file.path) && errors.contains(problem))
    #expect(await eventually { !agent.process.isRunning })
    #expect(agent.process.terminationStatus == 0)
  }
  #expect(chmod(token.path, 0o600) == 0)

  for arguments in [
    ["mcp"], ["mcp", "--token-file"], ["mcp", "--token-file", "relative"],
    ["mcp", "--token-file", token.path, "--json"], ["mcp", "other", "--token-file", token.path],
    ["mcp", "--token-file", token.path, "--timeout", "5"],
    ["mcp", "--token-file", token.path, "--token-file", token.path],
  ] {
    let refused = try await runMacus(state + arguments)
    #expect(refused.status == 2, "\(arguments)")
    #expect(refused.stdout.isEmpty)
    #expect(refused.stderr.hasPrefix("macus mcp: "))
  }
  #expect(gateway.connectionCount == 0)
  // Another command with "mcp" as a value stays that command.
  #expect(
    await MCPBridgeCommand.run(
      arguments: ["--remote", "mcp", "start"], environment: [:], streams: .standard) == nil)
  #expect(MacusCLI.helpText.contains("mcp --token-file ABSOLUTE_PATH"))
}
