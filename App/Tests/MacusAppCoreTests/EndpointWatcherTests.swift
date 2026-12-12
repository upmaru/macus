import Foundation
import MacusAppCore
import Testing

// add-native-app task 4.3: the app learns that a server has published its endpoint from
// file-system events on the state directory, never from a timer.

/// Counts handler calls.
final class Calls: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  var count: Int { lock.withLock { value } }
  func record() { lock.withLock { value += 1 } }
}

/// Replaces `endpoint.json` the way the server does: a sibling file renamed over it.
func publish(_ state: borrowing StateFixture) throws {
  let staged = state.server.appendingPathComponent(".endpoint.json.\(UUID().uuidString)")
  try state.write(
    #"{"schema_version":1,"url":"\#(StateFixture.url)","certificate_fingerprint":"\#(StateFixture.fingerprint)"}"#,
    to: staged)
  guard rename(staged.path, state.endpoint.path) == 0 else { throw POSIXError(.EIO) }
}

@Test func publishingTheEndpointIsReported() async throws {
  let state = try StateFixture(endpoint: false)
  let calls = Calls()
  let watcher = EndpointWatcher(stateDirectory: state.directory) { calls.record() }
  defer { watcher.stop() }
  await until("the watch on server/") { watcher.watched?.path == state.server.path }

  try publish(state)
  await until("the publication") { calls.count > 0 }

  // A restarted server replaces the file again, which is reported again.
  let first = calls.count
  try publish(state)
  await until("the republication") { calls.count > first }
}

@Test func theWatchMovesDownAsTheStateDirectoryIsCreated() async throws {
  let directory = StateFixture.missing()
  defer { try? FileManager.default.removeItem(at: directory) }
  let calls = Calls()
  let watcher = EndpointWatcher(stateDirectory: directory) { calls.record() }
  defer { watcher.stop() }
  await until("the watch on the parent") {
    watcher.watched?.path == directory.deletingLastPathComponent().path
  }

  try StateFixture.directory(directory)
  await until("the watch on the state directory") {
    watcher.watched?.path == directory.path
  }
  await until("the creation reported") { calls.count > 0 }

  let server = directory.appendingPathComponent("server", isDirectory: true)
  try StateFixture.directory(server)
  await until("the watch on server/") { watcher.watched?.path == server.path }

  let before = calls.count
  try Data("{}".utf8).write(to: server.appendingPathComponent("endpoint.json"))
  await until("the endpoint written into the new directory") { calls.count > before }
}

@Test func noChangeIsReportedAfterStop() async throws {
  let state = try StateFixture(endpoint: false)
  let calls = Calls()
  let watcher = EndpointWatcher(stateDirectory: state.directory) { calls.record() }
  await until("the watch on server/") { watcher.watched != nil }
  watcher.stop()
  #expect(watcher.watched == nil)

  try publish(state)
  try await Task.sleep(for: .milliseconds(200))
  #expect(calls.count == 0)
}

@Test func watchingReadsAndChangesNothing() async throws {
  let state = try StateFixture(endpoint: false)
  let before = state.snapshot()
  let watcher = EndpointWatcher(stateDirectory: state.directory) {}
  await until("the watch on server/") { watcher.watched != nil }
  watcher.stop()
  #expect(state.snapshot() == before)
}
