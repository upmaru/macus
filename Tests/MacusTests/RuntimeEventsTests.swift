import Darwin
import Foundation
import Testing

@testable import Macus

// add-native-app task 3.1: the private runtime events stream.

/// What a reader has received so far.
actor EventLog {
  private(set) var events: [RuntimeEvent] = []
  func append(_ event: RuntimeEvent) { events.append(event) }
  var count: Int { events.count }
  var last: RuntimeEvent? { events.last }
  /// Whether the last line is `state` with no operation running.
  func settled(_ state: RuntimeState) -> Bool {
    events.last?.progress.state == state && events.last?.progress.operation == nil
  }
}

private func collect(_ stream: AsyncStream<RuntimeEvent>) -> (EventLog, Task<Void, Never>) {
  let log = EventLog()
  let task = Task { for await event in stream { await log.append(event) } }
  return (log, task)
}

/// Polls `condition` for up to `seconds`.
private func eventually(
  _ seconds: Double = 5, _ condition: @Sendable () async -> Bool
) async -> Bool {
  let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
  while ContinuousClock.now < deadline {
    if await condition() { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return await condition()
}

/// Each line differs from the one before it in a published field.
private func expectNoRepeats(
  _ events: [RuntimeEvent], sourceLocation: SourceLocation = #_sourceLocation
) {
  for (previous, next) in zip(events, events.dropFirst()) {
    #expect(
      previous.published != next.published, "repeated \(next.published)",
      sourceLocation: sourceLocation)
  }
}

private func runtime(_ driver: FakeVM, _ fixture: Fixture, refresh: Duration = .seconds(60))
  throws -> RuntimeService
{
  try RuntimeService(
    driver: driver, store: StateStore(paths: fixture.paths), stallLimit: .seconds(300),
    eventRefreshInterval: refresh)
}

@Test func eventsSendTheStatusAndEachChangeOnce() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try runtime(FakeVM(), fixture)
  let (log, reader) = collect(try await service.openEvents())
  defer { reader.cancel() }
  #expect(await eventually { await log.count == 1 })
  let first = try #require(await log.last)
  #expect(first.progress.state == .stopped)
  #expect(first.incusAccess == "closed")

  _ = try await service.start()
  #expect(await eventually { await log.settled(.ready) })
  let started = await log.events
  expectNoRepeats(started)
  #expect(started.contains { $0.progress.state == .starting && $0.incusAccess == "closed" })
  let ready = try #require(started.last)
  #expect(ready.incusAccess == "open")
  #expect(ready.progress.ready)
  #expect(ready.progress.lastError == nil)
  // Incus is open only while ready with health known.
  #expect(started.allSatisfy { $0.incusAccess == "closed" || $0.progress.state == .ready })

  // Reads that change nothing, and elapsed time alone, send nothing.
  for _ in 0..<5 { _ = await service.status() }
  try await Task.sleep(for: .milliseconds(1_100))
  #expect(await log.count == started.count)

  _ = try await service.stop()
  #expect(await eventually { await log.settled(.stopped) })
  let all = await log.events
  expectNoRepeats(all)
  #expect(all[started.count...].contains { $0.progress.state == .stopping })
  #expect(all.last?.incusAccess == "closed")
}

@Test func aGuestThatStopsOnItsOwnIsSentWithoutAStatusRead() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = FakeVM()
  let service = try runtime(driver, fixture)
  await service.observeGuestStops()
  _ = try await service.start()
  let (log, reader) = collect(try await service.openEvents())
  defer { reader.cancel() }
  #expect(await eventually { await log.last?.incusAccess == "open" })

  await driver.stopOnItsOwn()
  #expect(await eventually { await log.last?.progress.state == .failed })
  let failed = try #require(await log.last)
  #expect(failed.incusAccess == "closed")
  #expect(failed.progress.lastError == "Guest exited unexpectedly")
  #expect(await log.count == 2)
}

@Test func lostGuestHealthIsSentOnlyWhileAReaderIsConnected() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = FakeVM()
  let service = try runtime(driver, fixture, refresh: .milliseconds(50))
  _ = try await service.start()

  // No reader: no health check.
  let idle = await driver.healthCalls
  try await Task.sleep(for: .milliseconds(300))
  #expect(await driver.healthCalls == idle)

  let (log, reader) = collect(try await service.openEvents())
  #expect(await eventually { await driver.healthCalls > idle + 2 })
  #expect(await log.count == 1)
  await driver.setHealthy(false)
  #expect(await eventually { await log.last?.progress.state == .failed })
  #expect(await log.last?.incusAccess == "closed")
  #expect(await log.last?.progress.lastError?.contains("health unavailable") == true)

  // The reader leaves: it is released and the checks stop.
  reader.cancel()
  #expect(await eventually { await service.eventReaderCount == 0 })
  await driver.setHealthy(true)
  _ = try await service.stop(force: true)
  _ = try await service.start()
  let after = await driver.healthCalls
  try await Task.sleep(for: .milliseconds(300))
  #expect(await driver.healthCalls == after)
}

@Test func theLastReaderLeavingDuringAHealthCheckLeavesAHealthyRuntimeReady() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = FakeVM()
  let service = try runtime(driver, fixture, refresh: .milliseconds(20))
  _ = try await service.start()

  let (_, reader) = collect(try await service.openEvents())
  await driver.setHoldHealth(true)
  #expect(await eventually { await driver.healthWaiting })
  // The reader leaves while the refresh waits on health: the check is cancelled.
  reader.cancel()
  #expect(await eventually { await service.eventReaderCount == 0 })
  #expect(await eventually { await !driver.healthWaiting })

  await driver.setHoldHealth(false)
  let status = await service.status()
  #expect(status.state == .ready)
  #expect(status.lastError == nil)
}

@Test func aReaderJoiningWhileAPublishIsQueuedGetsTheStatusOnce() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try runtime(FakeVM(), fixture)
  let (first, firstReader) = collect(try await service.openEvents())
  defer { firstReader.cancel() }
  #expect(await eventually { await first.count == 1 })

  let (joined, joinedReader) = collect(
    try await service.openEventsWhilePublishQueued(lastError: "queued"))
  defer { joinedReader.cancel() }
  // The reader already here gets the change; the new one gets it once, as its first line.
  #expect(await eventually { await first.count == 2 })
  #expect(await eventually { await joined.count == 1 })
  try await Task.sleep(for: .milliseconds(100))
  #expect(await joined.count == 1)
  #expect(await joined.last?.progress.lastError == "queued")
  #expect(await first.last?.progress.lastError == "queued")
  #expect(await first.count == 2)
}

@Test func readersAreBoundedAndOneLeavingFreesItsPlace() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try runtime(FakeVM(), fixture)
  var readers: [(EventLog, Task<Void, Never>)] = []
  for _ in 0..<RuntimeService.maximumEventReaders {
    readers.append(collect(try await service.openEvents()))
  }
  let refused = await #expect(throws: RuntimeError.self) { _ = try await service.openEvents() }
  #expect(refused?.code == .unavailable)

  // The others keep receiving.
  _ = try await service.start()
  for (log, _) in readers {
    #expect(await eventually { await log.last?.incusAccess == "open" })
  }
  readers[0].1.cancel()
  #expect(
    await eventually { await service.eventReaderCount == RuntimeService.maximumEventReaders - 1 })
  let (log, last) = collect(try await service.openEvents())
  #expect(await eventually { await log.last?.incusAccess == "open" })
  for (_, task) in readers { task.cancel() }
  last.cancel()
}

// MARK: Upgrade and rollback

@Test func anUpgradeClosesIncusWhileReadyAndReopensItOnlyWhenItEnds() async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  try fixture.record()
  let driver = UpgradeVM()
  await driver.set(upgradeHealth(payload: oldRevision, appliance: "alpine-3.24.2-lts-1"))
  let service = try fixture.service(driver)
  _ = try await service.start()
  let id = try await fixture.stage(try await service.upgradePlan())
  await driver.set(upgradeHealth(payload: fixture.targetPayload, appliance: fixture.entry.id))

  let (log, reader) = collect(try await service.openEvents())
  defer { reader.cancel() }
  #expect(await eventually { await log.count == 1 })
  _ = try await service.upgrade(stagingID: id)
  #expect(await eventually { await log.last?.progress.operation == nil })
  let events = await log.events
  expectNoRepeats(events)

  // The staging checks run with Incus still open.
  let upgrading = events.filter { $0.progress.operation == "upgrade" }
  #expect(upgrading.first?.incusAccess == "open")
  #expect(upgrading.first?.progress.state == .ready)
  // Then it closes while the state is still ready, before the inventory is read.
  let closed = try #require(
    events.firstIndex { $0.progress.operation == "upgrade" && $0.incusAccess == "closed" })
  #expect(events[closed].progress.state == .ready)
  let reading = try #require(events.first { $0.progress.phase == "reading_inventory" })
  #expect(reading.progress.state == .ready)
  #expect(reading.incusAccess == "closed")
  // Nothing reports it open again until the upgrade has ended.
  for event in events[closed...] where event.incusAccess == "open" {
    #expect(event.progress.operation == nil)
  }
  #expect(events[closed...].contains { $0.progress.phase == "stopping" })
  #expect(events[closed...].contains { $0.progress.state == .starting })
  let end = try #require(events.last)
  #expect(end.progress.state == .ready)
  #expect(end.incusAccess == "open")

  // A rollback is sent as its own operation, ending stopped.
  let before = events.count
  _ = try await service.rollback(backupID: nil, discardDataSinceUpgrade: false)
  #expect(await eventually { await log.last?.progress.operation == nil })
  let rollback = Array(await log.events[before...])
  expectNoRepeats(await log.events)
  // It starts from the ready runtime, which it stops: Incus closes with the stop. Its own
  // disk steps never suspend, so they are not a separate line.
  #expect(rollback.first?.progress.operation == "rollback")
  #expect(rollback.first?.incusAccess == "open")
  #expect(rollback.dropFirst().allSatisfy { $0.incusAccess == "closed" })
  #expect(
    rollback.contains { $0.progress.operation == "rollback" && $0.progress.phase == "stopping" })
  #expect(rollback.last?.progress.state == .stopped)
  #expect(rollback.last?.progress.phase == nil)
}

@Test func aFailedUpgradeKeepsIncusClosedUntilItEnds() async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  try fixture.record()
  let driver = UpgradeVM()
  await driver.set(upgradeHealth(payload: oldRevision, appliance: "alpine-3.24.2-lts-1"))
  let service = try fixture.service(driver)
  _ = try await service.start()
  let id = try await fixture.stage(try await service.upgradePlan())
  // Ready, but reporting another pool: verification fails and the upgrade rolls back.
  await driver.set(
    upgradeHealth(guid: "555", payload: fixture.targetPayload, appliance: fixture.entry.id))

  let (log, reader) = collect(try await service.openEvents())
  defer { reader.cancel() }
  #expect(await eventually { await log.count == 1 })
  await #expect(throws: RuntimeError.self) { _ = try await service.upgrade(stagingID: id) }
  #expect(await eventually { await log.last?.progress.operation == nil })
  let events = await log.events
  expectNoRepeats(events)
  let closed = try #require(
    events.firstIndex { $0.progress.operation == "upgrade" && $0.incusAccess == "closed" })
  #expect(events[closed...].contains { $0.progress.phase == "rolling_back" })
  for event in events[closed...] where event.incusAccess == "open" {
    #expect(event.progress.operation == nil)
  }
}

// MARK: The control socket route

/// A raw reader of the chunked events body on the control socket.
private final class EventsConnection: @unchecked Sendable {
  private var descriptor: SocketDescriptor?
  private var socket: SocketDescriptor { descriptor! }
  private var buffer = Data()
  private(set) var status = 0

  init(_ path: URL) throws {
    let socket = try SocketDescriptor(Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
    descriptor = socket
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes = Array(path.path.utf8) + [0]
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let fd = socket.rawValue
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else { throw RuntimeError(.io, "connect \(errno)") }
    socket.timeout(seconds: 5)
    try socket.write(Data("GET /v1/runtime/events HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
  }

  private func fill() throws {
    let chunk = try socket.read()
    guard !chunk.isEmpty else { throw RuntimeError(.io, "closed") }
    buffer.append(chunk)
  }

  private func line() throws -> Data {
    while true {
      if let range = buffer.range(of: Data("\r\n".utf8)) {
        let line = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        buffer.removeSubrange(buffer.startIndex..<range.upperBound)
        return line
      }
      try fill()
    }
  }

  /// Reads the response head; returns the body when the response is not a stream.
  func head() throws -> Data? {
    let statusLine = String(decoding: try line(), as: UTF8.self)
    status = Int(statusLine.split(separator: " ")[1]) ?? 0
    var chunked = false
    var length = 0
    while true {
      let header = String(decoding: try line(), as: UTF8.self).lowercased()
      if header.isEmpty { break }
      if header == "transfer-encoding: chunked" { chunked = true }
      if header.hasPrefix("content-length:") {
        length =
          Int(header.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
      }
    }
    if chunked { return nil }
    while buffer.count < length { try fill() }
    return buffer.prefix(length)
  }

  /// The next chunk: an encoded event, or an empty line for the keep-alive.
  func chunk() throws -> Data {
    let size = Int(String(decoding: try line(), as: UTF8.self), radix: 16) ?? -1
    guard size > 0 else { throw RuntimeError(.io, "end of stream") }
    while buffer.count < size + 2 { try fill() }
    let data = buffer.prefix(size)
    buffer.removeFirst(size + 2)
    return Data(data)
  }

  func event() throws -> RuntimeEvent {
    while true {
      let data = try chunk()
      if data != Data("\n".utf8) { return try JSON.decoder().decode(RuntimeEvent.self, from: data) }
    }
  }

  /// Closes the descriptor, as a reader that goes away does.
  func close() { descriptor = nil }
}

@Test func theControlSocketStreamsEventsWithKeepAlivesWithinItsBound() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try runtime(FakeVM(), fixture)
  let server = try await MainActor.run {
    try APIServer(service: service, paths: fixture.paths, eventsKeepAlive: .milliseconds(100))
  }
  defer { Task { @MainActor in server.stop() } }
  let path = fixture.paths.controlSocket

  let first = try EventsConnection(path)
  #expect(try await SocketIO.run { try first.head() } == nil)
  #expect(first.status == 200)
  let initial = try await SocketIO.run { try first.event() }
  #expect(initial.progress.state == .stopped)
  #expect(initial.incusAccess == "closed")
  // The line is the progress object plus incus_access, in snake case.
  let keys = try #require(
    try JSONSerialization.jsonObject(with: JSON.encoder().encode(initial)) as? [String: Any])
  #expect(keys["incus_access"] as? String == "closed")
  #expect(keys["elapsed_seconds"] != nil)
  #expect(keys["state"] as? String == "stopped")

  // An idle stream carries keep-alive lines.
  #expect(try await SocketIO.run { try first.chunk() } == Data("\n".utf8))

  // Seven more fill the bound; the next is refused with a bounded failure.
  var others: [EventsConnection] = []
  for _ in 1..<RuntimeService.maximumEventReaders {
    let connection = try EventsConnection(path)
    #expect(try await SocketIO.run { try connection.head() } == nil)
    _ = try await SocketIO.run { try connection.event() }
    others.append(connection)
  }
  let refused = try EventsConnection(path)
  let body = try #require(try await SocketIO.run { try refused.head() })
  #expect(refused.status == 503)
  #expect(String(decoding: body, as: UTF8.self).contains("Too many runtime event readers"))

  // Existing readers continue, and see the start.
  _ = try await service.start()
  for connection in [first] + others {
    var event = try await SocketIO.run { try connection.event() }
    while event.progress.operation != nil || event.progress.state != .ready {
      event = try await SocketIO.run { try connection.event() }
    }
    #expect(event.incusAccess == "open")
  }

  // A reader that goes away is released at the next write, freeing its place.
  others.removeLast().close()
  #expect(
    await eventually { await service.eventReaderCount == RuntimeService.maximumEventReaders - 1 })
  let again = try EventsConnection(path)
  #expect(try await SocketIO.run { try again.head() } == nil)
  #expect(try await SocketIO.run { try again.event() }.incusAccess == "open")
  for connection in [first, again] + others { connection.close() }
  #expect(await eventually { await service.eventReaderCount == 0 })
}
