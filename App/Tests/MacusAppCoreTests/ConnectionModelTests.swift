import Foundation
import Macus
import MacusAppCore
import Testing

// add-native-app tasks 4.3 and 5.1: the app connects when the server publishes its endpoint,
// joins the `runtime` topic only while the Overview is visible, and marks what it holds as not
// current when the connection is lost.

@MainActor
private final class MemorySettings: StateSettingsStore {
  var stateDirectory: String?
}

/// Hands each new client a connector the test scripts.
@MainActor
private final class Clients {
  let sleeps = Sleeps()
  private(set) var connectors: [ScriptedConnector] = []
  private(set) var endpoints: [GatewayEndpoint] = []
  var next: [Result<MemoryConnection, ChannelFailure>] = []

  func connect(_ endpoint: GatewayEndpoint) -> ChannelClient {
    let connector = ScriptedConnector(next)
    next = []
    connectors.append(connector)
    endpoints.append(endpoint)
    return ChannelClient(connector: connector, sleep: sleeps.sleep)
  }
}

@MainActor
private func model(_ directory: URL, _ clients: Clients) -> ConnectionModel {
  let state = StateModel(
    arguments: ["--state-dir", directory.path], environment: [:], settings: MemorySettings())
  return ConnectionModel(state: state, connect: clients.connect)
}

private let joinRuntime = #"["1","1","runtime","phx_join",{}]"#

private func reply(_ ref: String, _ response: String) -> String {
  #"["\#(ref)","\#(ref)","runtime","phx_reply",{"status":"ok","response":\#(response)}]"#
}

private let stopped =
  #"{"status":{"state":"stopped","ready":false,"operation":null,"phase":null,"elapsed_seconds":0,"last_error":null,"incus_access":"closed"},"incus":{"state":"closed"},"v":1}"#

private let starting =
  #"{"status":{"state":"starting","ready":false,"operation":"start","phase":"booting","elapsed_seconds":3,"last_error":null,"incus_access":"closed"},"incus":{"state":"closed"},"v":1}"#

@MainActor
@Test func theServerPublishingLaterIsConnectedToWithoutARefresh() async throws {
  let state = try StateFixture(endpoint: false)
  let clients = Clients()
  let connection = MemoryConnection()
  clients.next = [.success(connection)]
  let model = model(state.directory, clients)
  model.start()
  model.showRuntime(true)
  defer { model.stop() }

  guard case .notSetUp(.notSetUp) = model.overview else {
    Issue.record("not reported as not set up: \(model.overview)")
    return
  }
  #expect(clients.connectors.isEmpty)

  // The server starts and publishes; the model connects with no call from the test.
  try await Task.sleep(for: .milliseconds(50))
  try publish(state)
  await until("a client for the published endpoint") {
    await MainActor.run { !clients.connectors.isEmpty }
  }
  await until("the runtime join") { connection.sent.contains(joinRuntime) }
  #expect(clients.endpoints.first?.fingerprint == StateFixture.fingerprint)

  connection.deliver(reply("1", stopped))
  await until("the status shown") {
    await MainActor.run {
      if case .runtime(let value, _, true) = model.overview {
        value.headline == "Stopped"
      } else {
        false
      }
    }
  }

  // A change is pushed and shown without the app asking for it.
  connection.deliver(#"["1",null,"runtime","status",\#(starting)]"#)
  await until("the pushed status shown") {
    await MainActor.run {
      if case .runtime(let value, _, true) = model.overview {
        value.headline == "Starting" && value.phaseText == "Booting"
      } else {
        false
      }
    }
  }
}

@MainActor
@Test func theRuntimeTopicIsJoinedOnlyWhileShown() async throws {
  let state = try StateFixture()
  let clients = Clients()
  let connection = MemoryConnection()
  clients.next = [.success(connection)]
  let model = model(state.directory, clients)
  model.start()
  defer { model.stop() }

  await until("connected") { await MainActor.run { model.link == .connected } }
  try await Task.sleep(for: .milliseconds(50))
  #expect(!connection.sent.contains(joinRuntime), "joined with no view showing the runtime")

  model.showRuntime(true)
  await until("the runtime join") { connection.sent.contains(joinRuntime) }
  connection.deliver(reply("1", stopped))
  await until("the status shown") {
    await MainActor.run { if case .runtime(_, _, true) = model.overview { true } else { false } }
  }

  model.showRuntime(false)
  await until("the runtime leave") {
    connection.sent.contains(#"["1","2","runtime","phx_leave",{}]"#)
  }
  guard case .runtime(_, _, false) = model.overview else {
    Issue.record("still current after leaving: \(model.overview)")
    return
  }
}

@MainActor
@Test func aLostConnectionMarksTheRuntimeNotCurrentAndTheServerNotRunning() async throws {
  let state = try StateFixture()
  let clients = Clients()
  let connection = MemoryConnection()
  clients.next = [.success(connection)]
  let model = model(state.directory, clients)
  model.start()
  model.showRuntime(true)
  defer { model.stop() }

  await until("the runtime join") { connection.sent.contains(joinRuntime) }
  connection.deliver(reply("1", stopped))
  await until("the status shown") {
    await MainActor.run { if case .runtime(_, _, true) = model.overview { true } else { false } }
  }

  // The server goes away: the socket ends and the next connection is refused.
  clients.connectors[0].add(.failure(ChannelFailure(.unreachable, "connection refused")))
  connection.fail(ChannelFailure(.closed, "ended"))
  await until("reconnecting, with what was held not current") {
    await MainActor.run {
      if case .reconnecting(_, let last?) = model.overview {
        last.headline == "Stopped"
      } else {
        false
      }
    }
  }
  await clients.sleeps.release(.seconds(1))
  await until("reported as not running") {
    await MainActor.run {
      if case .serverNotRunning(let last?) = model.overview {
        last.headline == "Stopped"
      } else {
        false
      }
    }
  }
}

@MainActor
@Test func aRepublishedEndpointIsConnectedToWithoutWaitingForBackoff() async throws {
  let state = try StateFixture()
  let clients = Clients()
  clients.next = [.failure(ChannelFailure(.unreachable, "connection refused"))]
  let model = model(state.directory, clients)
  model.start()
  defer { model.stop() }

  await until("retrying") {
    await MainActor.run { if case .retrying = model.link { true } else { false } }
  }
  #expect(clients.sleeps.waiting(.seconds(1)))
  let connector = clients.connectors[0]
  #expect(connector.connects == 1)

  // The server restarts and replaces endpoint.json; the backoff sleep is never released.
  let connection = MemoryConnection()
  connector.add(.success(connection))
  try publish(state)
  await until("connected again") { await MainActor.run { model.link == .connected } }
  #expect(connector.connects == 2)
  #expect(clients.connectors.count == 1, "the same endpoint keeps its client")
}

@MainActor
@Test func refusedCredentialsAreNotRetried() async throws {
  let state = try StateFixture()
  let clients = Clients()
  clients.next = [.failure(ChannelFailure(.refused, "forbidden", status: 403))]
  let model = model(state.directory, clients)
  model.start()
  defer { model.stop() }

  await until("refused") {
    await MainActor.run { if case .refused = model.overview { true } else { false } }
  }
  try await Task.sleep(for: .milliseconds(50))
  #expect(clients.connectors[0].connects == 1)
  #expect(clients.sleeps.requested.isEmpty)
}

@MainActor
@Test func theModelChangesNothingInTheStateDirectory() async throws {
  let state = try StateFixture()
  let before = state.snapshot()
  let clients = Clients()
  clients.next = [.failure(ChannelFailure(.unreachable, "connection refused"))]
  let model = model(state.directory, clients)
  model.start()
  model.showRuntime(true)
  await until("retrying") {
    await MainActor.run { if case .retrying = model.link { true } else { false } }
  }
  model.refresh()
  model.stop()
  #expect(state.snapshot() == before)
}

@MainActor
@Test func accessFollowsOfflineChangesAndClearsOnStateSwitch() async throws {
  let first = try StateFixture(endpoint: false)
  let second = try StateFixture(endpoint: false)
  let logs = first.directory.appendingPathComponent("logs")
  try StateFixture.directory(logs)
  let file = logs.appendingPathComponent("gateway-access.log")
  try first.write("{\"id\":\"first-1\",\"time\":\"10:00\"}\n", to: file)
  let settings = MemorySettings()
  settings.stateDirectory = first.directory.path
  let model = ConnectionModel(
    state: StateModel(arguments: [], environment: [:], settings: settings))
  model.start()
  defer { model.stop() }
  model.showAccess(true)
  await until("offline access history") {
    await MainActor.run { model.access.records.map(\.id) == ["first-1"] }
  }
  try FileManager.default.moveItem(
    at: file, to: logs.appendingPathComponent("gateway-access.log.0"))
  try first.write("{\"id\":\"first-2\",\"time\":\"10:01\"}\n", to: file)
  await until("rotated access history") {
    await MainActor.run { model.access.records.map(\.id) == ["first-1", "first-2"] }
  }
  try model.state.choose(second.directory)
  #expect(model.access.records.isEmpty)
  try StateFixture.chmod(logs, 0o755)
  try model.state.choose(first.directory)
  await until("unsafe directory") { await MainActor.run { model.access.problem != nil } }
  #expect(model.access.records.isEmpty)
}

@MainActor
@Test func accessJoinsAndLeavesWithItsView() async throws {
  let state = try StateFixture()
  let clients = Clients()
  let socket = MemoryConnection()
  clients.next = [.success(socket)]
  let connection = model(state.directory, clients)
  connection.start()
  defer { connection.stop() }
  connection.showAccess(true)
  await until("joined access") { socket.sent.contains(#"["1","1","access","phx_join",{}]"#) }
  socket.deliver(
    #"["1","1","access","phx_reply",{"status":"ok","response":{"v":1,"records":[{"id":"boot-1","time":"10:00"}]}}]"#
  )
  await until("access records shown") {
    await MainActor.run { connection.access.live && connection.access.records.count == 1 }
  }
  connection.showAccess(false)
  await until("left access") { socket.sent.contains { $0.contains("phx_leave") } }
  #expect(connection.access.records.isEmpty)
}

@MainActor
@Test func menuAndWindowShareOneRuntimeSubscription() async throws {
  let state = try StateFixture()
  let clients = Clients()
  let socket = MemoryConnection()
  clients.next = [.success(socket)]
  let connection = model(state.directory, clients)
  connection.start()
  defer { connection.stop() }
  connection.showRuntime(true)
  await until { socket.sent.contains(joinRuntime) }
  connection.showRuntime(true, in: .menu)
  connection.showRuntime(false)
  socket.deliver(reply("1", stopped))
  await until { await MainActor.run { connection.runtime.current } }
  connection.showRuntime(false, in: .menu)
  await until { socket.sent.contains { $0.contains("phx_leave") } }
  #expect(!connection.runtime.current)
  connection.showRuntime(true, in: .menu)
  await until { socket.sent.contains(#"["3","3","runtime","phx_join",{}]"#) }
}

@MainActor
@Test func accessBridgesBurstAcrossRotationAndReconnect() async throws {
  let state = try StateFixture()
  let log = GatewayAccessLog(stateDirectory: state.directory)
  try StateFixture.directory(log.logsDirectory)
  func line(_ n: Int) -> String { #"{"id":"boot-\#(n)","time":"10:01"}"# }
  func joined(_ ref: String, _ range: ClosedRange<Int>) -> String {
    let records = range.map(line).joined(separator: ",")
    return
      #"["\#(ref)","\#(ref)","access","phx_reply",{"status":"ok","response":{"records":[\#(records)]}}]"#
  }
  func append(_ range: ClosedRange<Int>) throws {
    let handle = try FileHandle(forWritingTo: log.file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((range.map(line).joined(separator: "\n") + "\n").utf8))
  }
  try state.write(line(1) + "\n", to: log.file)
  let clients = Clients()
  let socket = MemoryConnection()
  clients.next = [.success(socket)]
  let connection = model(state.directory, clients)
  connection.start()
  defer { connection.stop() }
  connection.showAccess(true)
  await until { socket.sent.contains(#"["1","1","access","phx_join",{}]"#) }
  await until { await MainActor.run { connection.access.records.count == 1 } }
  socket.deliver(joined("1", 102...301))
  socket.deliver(#"["1",null,"access","records",{"records":[\#(line(302))]}]"#)
  await until { await MainActor.run { connection.access.records.count == 202 } }
  // The file writer is behind the join reply. No new server frame will fill the gap.
  try append(2...40)
  await until { await MainActor.run { connection.access.records.count == 241 } }
  try FileManager.default.moveItem(at: log.file, to: log.file.appendingPathExtension("0"))
  try state.write((41...302).map(line).joined(separator: "\n") + "\n", to: log.file)
  await until { await MainActor.run { connection.access.records.count == 302 } }

  let replacement = MemoryConnection()
  clients.connectors[0].add(.success(replacement))
  socket.fail(ChannelFailure(.closed, "lost"))
  await until { await MainActor.run { !connection.access.live } }
  try append(303...304)
  await until { await MainActor.run { connection.access.records.count == 304 } }
  await clients.sleeps.release(.seconds(1))
  await until { replacement.sent.contains(#"["2","2","access","phx_join",{}]"#) }
  replacement.deliver(joined("2", 303...305))
  await until {
    await MainActor.run { connection.access.live && connection.access.records.count == 305 }
  }
  #expect(connection.access.records.map(\.id) == (1...305).map { "boot-\($0)" })
}
