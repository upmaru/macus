import Foundation
import MacusAppCore
import Testing

/// The frames `MacusWeb.LiveSocketTest` records from the server's `/live` socket and checks on
/// every server test run (`Fixtures/live-frames.json`).
struct Recording: Decodable {
  struct Step: Decodable {
    /// A frame the client sends, verbatim.
    let send: String?
    /// Something the server did on its own before the frames that follow.
    let server: String?
    let receive: [String]
  }

  let steps: [Step]

  static func load() throws -> Recording {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Fixtures/live-frames.json")
    return try JSONDecoder().decode(Recording.self, from: Data(contentsOf: url))
  }
}

/// Plays the server's side of a recording: each frame the client sends must be the next recorded
/// one, and is answered with the recorded frames, followed by those the server sent on its own.
final class RecordedPeer: @unchecked Sendable {
  private let lock = NSLock()
  private var steps: [Recording.Step]
  private var unexpected: [String] = []

  init(_ recording: Recording) { steps = recording.steps }

  /// The frames to send after `text`.
  func answer(_ text: String) -> [String] {
    lock.withLock {
      guard let step = steps.first, step.send == text else {
        unexpected.append(text)
        return []
      }
      steps.removeFirst()
      var frames = step.receive
      while let next = steps.first, next.server != nil {
        frames += next.receive
        steps.removeFirst()
      }
      return frames
    }
  }

  /// Frames the client sent that the recording did not expect.
  var mismatches: [String] { lock.withLock { unexpected } }
  var remaining: Int { lock.withLock { steps.count } }
}

/// Polls `condition` until it holds, for up to five seconds.
func until(
  _ what: String = "condition", sourceLocation: SourceLocation = #_sourceLocation,
  _ condition: @Sendable () async -> Bool
) async {
  for _ in 0..<5_000 {
    if await condition() { return }
    try? await Task.sleep(for: .milliseconds(1))
  }
  Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
}

/// A sleep the test ends by hand, so heartbeats and backoff run without waiting.
final class Sleeps: @unchecked Sendable {
  private struct Waiter {
    let id: UUID
    let duration: Duration
    let continuation: CheckedContinuation<Void, any Error>
  }

  private let lock = NSLock()
  private var waiters: [Waiter] = []
  private var history: [Duration] = []

  var sleep: ChannelClient.Sleep {
    { [self] duration in try await self.wait(duration) }
  }

  /// Every duration asked for, in order.
  var requested: [Duration] { lock.withLock { history } }

  func waiting(_ duration: Duration) -> Bool {
    lock.withLock { waiters.contains { $0.duration == duration } }
  }

  /// Ends the oldest sleep of `duration`, once one is waiting.
  func release(_ duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
    await until("a \(duration) sleep", sourceLocation: sourceLocation) {
      self.waiting(duration)
    }
    let waiter: Waiter? = lock.withLock {
      guard let index = waiters.firstIndex(where: { $0.duration == duration }) else { return nil }
      return waiters.remove(at: index)
    }
    waiter?.continuation.resume()
  }

  private func wait(_ duration: Duration) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let cancelled = lock.withLock {
          history.append(duration)
          if Task.isCancelled { return true }
          waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
          return false
        }
        if cancelled { continuation.resume(throwing: CancellationError()) }
      }
    } onCancel: {
      let waiter: Waiter? = lock.withLock {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return waiters.remove(at: index)
      }
      waiter?.continuation.resume(throwing: CancellationError())
    }
  }
}

/// An in-memory connection. Frames the client sends are recorded, and answered by `peer` when
/// there is one.
final class MemoryConnection: ChannelConnection, @unchecked Sendable {
  private let lock = NSLock()
  private let peer: RecordedPeer?
  private var outbox: [String] = []
  private var inbox: [Result<String, ChannelFailure>] = []
  private var waiter: CheckedContinuation<Result<String, ChannelFailure>, Never>?
  private var ended = false

  init(peer: RecordedPeer? = nil) { self.peer = peer }

  var sent: [String] { lock.withLock { outbox } }
  var closed: Bool { lock.withLock { ended } }

  func send(_ text: String) async throws(ChannelFailure) {
    let isOpen = lock.withLock {
      if !ended { outbox.append(text) }
      return !ended
    }
    guard isOpen else { throw ChannelFailure(.closed, "closed") }
    for frame in peer?.answer(text) ?? [] { deliver(frame) }
  }

  func receive() async throws(ChannelFailure) -> String {
    let result = await withCheckedContinuation { continuation in
      let ready: Result<String, ChannelFailure>? = lock.withLock {
        if !inbox.isEmpty { return inbox.removeFirst() }
        if ended { return .failure(ChannelFailure(.closed, "closed")) }
        waiter = continuation
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
    return try result.get()
  }

  /// A frame from the server.
  func deliver(_ text: String) { push(.success(text)) }

  /// The connection fails with `failure`.
  func fail(_ failure: ChannelFailure) { push(.failure(failure)) }

  func close() {
    let waiting: CheckedContinuation<Result<String, ChannelFailure>, Never>? = lock.withLock {
      ended = true
      defer { waiter = nil }
      return waiter
    }
    waiting?.resume(returning: .failure(ChannelFailure(.closed, "closed")))
  }

  private func push(_ result: Result<String, ChannelFailure>) {
    let waiting: CheckedContinuation<Result<String, ChannelFailure>, Never>? = lock.withLock {
      guard !ended else { return nil }
      guard let waiter else {
        inbox.append(result)
        return nil
      }
      self.waiter = nil
      return waiter
    }
    waiting?.resume(returning: result)
  }
}

/// Answers each `connect()` with the next scripted outcome; with none left, waits for one.
final class ScriptedConnector: ChannelConnector, @unchecked Sendable {
  private let lock = NSLock()
  private var outcomes: [Result<MemoryConnection, ChannelFailure>]
  private var attempts = 0

  init(_ outcomes: [Result<MemoryConnection, ChannelFailure>] = []) { self.outcomes = outcomes }

  var connects: Int { lock.withLock { attempts } }

  func add(_ outcome: Result<MemoryConnection, ChannelFailure>) {
    lock.withLock { outcomes.append(outcome) }
  }

  func connect() async throws(ChannelFailure) -> any ChannelConnection {
    lock.withLock { attempts += 1 }
    while true {
      let next: Result<MemoryConnection, ChannelFailure>? = lock.withLock {
        outcomes.isEmpty ? nil : outcomes.removeFirst()
      }
      if let next { return try next.get() }
      if Task.isCancelled { throw ChannelFailure(.closed, "cancelled") }
      try? await Task.sleep(for: .milliseconds(1))
    }
  }
}

/// Collects a stream's elements as they arrive.
final class Collected<Element: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var elements: [Element] = []
  private var ended = false

  init(_ stream: AsyncStream<Element>) {
    Task {
      for await element in stream { self.lock.withLock { self.elements.append(element) } }
      self.lock.withLock { self.ended = true }
    }
  }

  var all: [Element] { lock.withLock { elements } }
  var finished: Bool { lock.withLock { ended } }

  /// Waits until `count` elements have arrived, and returns them all.
  func first(
    _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
  ) async -> [Element] {
    await until("\(count) elements", sourceLocation: sourceLocation) { self.all.count >= count }
    return all
  }
}
