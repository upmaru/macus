import Foundation

// The client side of the Phoenix Channels V2 JSON protocol for the server's `/live` socket
// (add-native-app, decision 3): join, reply matching, the protocol heartbeat, and reconnecting
// and rejoining with capped backoff. The channels are a read-only feed, so a client only joins
// and leaves; it sends no other event.

/// One Channels V2 frame: `[join_ref, ref, topic, event, payload]`.
public struct ChannelMessage: Sendable, Equatable {
  public var joinRef: String?
  public var ref: String?
  public var topic: String
  public var event: String
  public var payload: JSONValue

  public init(
    joinRef: String?, ref: String?, topic: String, event: String, payload: JSONValue = [:]
  ) {
    self.joinRef = joinRef
    self.ref = ref
    self.topic = topic
    self.event = event
    self.payload = payload
  }

  /// Parses a text frame. Anything but a five-element array of the V2 shape is refused.
  public init(text: String) throws(ChannelFailure) {
    guard let value = try? JSONValue(json: Data(text.utf8)), case .array(let parts) = value,
      parts.count == 5, let joinRef = Self.optionalString(parts[0]),
      let ref = Self.optionalString(parts[1]), case .string(let topic) = parts[2],
      case .string(let event) = parts[3], case .object = parts[4]
    else { throw ChannelFailure(.protocolError, "The server sent a frame that is not Channels V2") }
    self.init(joinRef: joinRef, ref: ref, topic: topic, event: event, payload: parts[4])
  }

  /// The frame as compact JSON text.
  public var text: String {
    let parts: [JSONValue] = [
      joinRef.map(JSONValue.string) ?? .null, ref.map(JSONValue.string) ?? .null,
      .string(topic), .string(event), payload,
    ]
    return String(decoding: JSONValue.array(parts).json, as: UTF8.self)
  }

  // `.some(nil)` for JSON null, `nil` for anything that is neither null nor a string.
  private static func optionalString(_ value: JSONValue) -> String?? {
    switch value {
    case .null: .some(nil)
    case .string(let text): .some(text)
    default: nil
    }
  }
}

/// Why a socket could not be opened or was lost.
public struct ChannelFailure: Error, Sendable, Equatable, CustomStringConvertible {
  public enum Kind: String, Sendable, Equatable {
    /// The server presented a certificate other than the published one. Nothing was sent.
    case certificateMismatch = "certificate_mismatch"
    /// The server refused the credentials (HTTP 401 or 403).
    case refused
    /// The server answered the upgrade with another status, such as 503 when its sockets are
    /// all taken.
    case unavailable
    /// No connection could be made.
    case unreachable
    /// The connection ended.
    case closed
    /// The server did not answer a heartbeat before the next one was due.
    case heartbeatTimeout = "heartbeat_timeout"
    /// The server sent a frame the client cannot read.
    case protocolError = "protocol_error"
  }

  public let kind: Kind
  public let message: String
  /// The HTTP status of a refused upgrade.
  public let status: Int?

  public init(_ kind: Kind, _ message: String, status: Int? = nil) {
    self.kind = kind
    self.message = message
    self.status = status
  }

  /// Whether connecting again can succeed without something else changing first. A pin
  /// mismatch needs the endpoint discovered again, and refused credentials need new ones.
  public var retryable: Bool { kind != .certificateMismatch && kind != .refused }

  public var description: String { "\(kind.rawValue): \(message)" }
}

/// An open socket carrying text frames.
public protocol ChannelConnection: Sendable {
  func send(_ text: String) async throws(ChannelFailure)
  /// The next text frame; throws once the connection has ended.
  func receive() async throws(ChannelFailure) -> String
  /// Ends the connection. A pending `receive()` then throws.
  func close()
}

/// Opens sockets to one server.
public protocol ChannelConnector: Sendable {
  func connect() async throws(ChannelFailure) -> any ChannelConnection
}

/// What a joined topic delivers, in order.
public enum ChannelEvent: Sendable, Equatable {
  /// The join reply: after the first join and again after each rejoin. What arrived before a
  /// rejoin is replaced by it.
  case joined(JSONValue)
  /// The server refused the join with this response. The topic is not joined again and its
  /// stream ends.
  case refused(JSONValue)
  /// A push from the server.
  case message(event: String, payload: JSONValue)
  /// The topic was lost (the channel failed or closed, the socket was lost or the client
  /// stopped). Nothing delivered earlier is current. The client joins again when it can.
  case interrupted(String)
}

/// A Phoenix Channels V2 client for one server.
///
/// `start()` connects, joins every topic asked for, sends the protocol heartbeat and, while the
/// failure allows it, reconnects with backoff doubling from `Timing.backoff` to
/// `Timing.backoffCap`. A failure that retrying cannot fix (`ChannelFailure.retryable`) stops the
/// client. A topic whose channel fails is joined again with the same backoff. Topics stay asked
/// for across `stop()` and `start()` until `leave(_:)` or a refusal.
public actor ChannelClient {
  public enum State: Sendable, Equatable {
    case idle
    case connecting
    case connected
    /// Waiting `after` before connecting again.
    case retrying(after: Duration, ChannelFailure)
    /// Stopped by `stop()` (`nil`) or by a failure retrying cannot fix.
    case stopped(ChannelFailure?)
  }

  public struct Timing: Sendable, Equatable {
    /// Between heartbeats. The server closes a socket 60 s after its last heartbeat.
    public var heartbeat: Duration
    public var backoff: Duration
    public var backoffCap: Duration

    public init(
      heartbeat: Duration = .seconds(30), backoff: Duration = .seconds(1),
      backoffCap: Duration = .seconds(30)
    ) {
      self.heartbeat = heartbeat
      self.backoff = backoff
      self.backoffCap = backoffCap
    }

    func next(after delay: Duration?) -> Duration {
      guard let delay else { return backoff }
      return min(delay * 2, backoffCap)
    }
  }

  /// Suspends for a duration; throws when the calling task is cancelled.
  public typealias Sleep = @Sendable (Duration) async throws -> Void

  private enum Pending {
    case heartbeat
    case join(topic: String, joinRef: String)
    case leave
  }

  private struct Topic {
    var continuation: AsyncStream<ChannelEvent>.Continuation
    /// The ref of the join in flight or held; `nil` while not joined.
    var joinRef: String?
    var joined = false
    var delay: Duration?
    var rejoin: Task<Void, Never>?
  }

  private let connector: any ChannelConnector
  private let timing: Timing
  private let sleep: Sleep
  private let stateContinuation: AsyncStream<State>.Continuation

  /// Every state change, starting with the current state.
  public nonisolated let states: AsyncStream<State>
  public private(set) var state: State = .idle

  private var running = false
  private var generation = 0
  private var supervisor: Task<Void, Never>?
  private var connection: (any ChannelConnection)?
  private var connectionID = 0
  private var outgoing: AsyncStream<String>.Continuation?
  private var healthy = false
  private var heartbeatRef: String?
  private var lastRef = 0
  private var pending: [String: Pending] = [:]
  private var topics: [String: Topic] = [:]

  public init(
    connector: any ChannelConnector, timing: Timing = Timing(),
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
  ) {
    self.connector = connector
    self.timing = timing
    self.sleep = sleep
    (states, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    stateContinuation.yield(.idle)
  }

  /// Connects, and keeps connecting while failures allow.
  public func start() {
    guard !running else { return }
    running = true
    generation += 1
    let current = generation
    supervisor = Task { await self.supervise(current) }
  }

  /// Disconnects. Joined topics are interrupted and stay asked for.
  public func stop() {
    guard running else { return }
    halt(nil)
  }

  /// Asks for `topic` and returns its events. Joins at once when connected, else on connecting.
  /// Asking again for a topic already asked for ends the earlier stream.
  public func join(_ topic: String) -> AsyncStream<ChannelEvent> {
    let (stream, continuation) = AsyncStream<ChannelEvent>.makeStream(
      bufferingPolicy: .unbounded)
    if let earlier = topics.removeValue(forKey: topic) { end(earlier) }
    topics[topic] = Topic(continuation: continuation)
    if connection != nil { sendJoin(topic) }
    return stream
  }

  /// Leaves `topic` and ends its stream.
  public func leave(_ topic: String) {
    guard let held = topics.removeValue(forKey: topic) else { return }
    if connection != nil, let joinRef = held.joinRef {
      let ref = nextRef()
      pending[ref] = .leave
      send(ChannelMessage(joinRef: joinRef, ref: ref, topic: topic, event: "phx_leave"))
    }
    end(held)
  }

  // MARK: Connection lifecycle

  private func supervise(_ current: Int) async {
    var delay: Duration?
    while running, generation == current {
      set(.connecting)
      let failure: ChannelFailure
      do {
        let opened = try await connector.connect()
        guard running, generation == current else {
          opened.close()
          return
        }
        failure = await serve(opened)
        if healthy { delay = nil }
      } catch {
        failure = error
      }
      guard running, generation == current else { return }
      interruptAll(failure.description)
      guard failure.retryable else {
        halt(failure)
        return
      }
      let wait = timing.next(after: delay)
      delay = wait
      set(.retrying(after: wait, failure))
      do { try await sleep(wait) } catch { return }
    }
  }

  /// Serves one open connection until it fails or the client stops.
  private func serve(_ opened: any ChannelConnection) async -> ChannelFailure {
    let (stream, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
    connectionID += 1
    let mine = connectionID
    connection = opened
    outgoing = continuation
    healthy = false
    heartbeatRef = nil
    set(.connected)
    for topic in topics.keys.sorted() { sendJoin(topic) }

    let failure = await withTaskGroup(of: ChannelFailure.self) { group in
      group.addTask {
        for await text in stream {
          do throws(ChannelFailure) { try await opened.send(text) } catch { return error }
        }
        return ChannelFailure(.closed, "The client stopped")
      }
      group.addTask {
        while true {
          let text: String
          do throws(ChannelFailure) { text = try await opened.receive() } catch { return error }
          if let failure = await self.receive(text) { return failure }
        }
      }
      group.addTask { await self.beat() }
      let first = await group.next() ?? ChannelFailure(.closed, "The client stopped")
      group.cancelAll()
      continuation.finish()
      opened.close()
      return first
    }
    // A stop and start may already have opened the next connection.
    if connectionID == mine {
      connection = nil
      outgoing = nil
      pending = [:]
      heartbeatRef = nil
    }
    return failure
  }

  private func beat() async -> ChannelFailure {
    while true {
      do { try await sleep(timing.heartbeat) } catch {
        return ChannelFailure(.closed, "The client stopped")
      }
      if heartbeatRef != nil {
        return ChannelFailure(.heartbeatTimeout, "The server did not answer a heartbeat")
      }
      let ref = nextRef()
      pending[ref] = .heartbeat
      heartbeatRef = ref
      send(ChannelMessage(joinRef: nil, ref: ref, topic: "phoenix", event: "heartbeat"))
    }
  }

  private func halt(_ failure: ChannelFailure?) {
    running = false
    generation += 1
    supervisor?.cancel()
    supervisor = nil
    outgoing?.finish()
    connection?.close()
    interruptAll(failure?.description ?? "stopped")
    set(.stopped(failure))
  }

  private func set(_ new: State) {
    guard new != state else { return }
    state = new
    stateContinuation.yield(new)
  }

  // MARK: Frames

  private func receive(_ text: String) -> ChannelFailure? {
    let message: ChannelMessage
    do throws(ChannelFailure) { message = try ChannelMessage(text: text) } catch { return error }

    if message.event == "phx_reply" {
      guard let ref = message.ref, let kind = pending.removeValue(forKey: ref) else { return nil }
      let ok = message.payload["status"]?.string == "ok"
      let response = message.payload["response"] ?? [:]
      if ok { healthy = true }
      switch kind {
      case .heartbeat: if heartbeatRef == ref { heartbeatRef = nil }
      case .join(let topic, let joinRef): joinReplied(topic, joinRef, ok: ok, response)
      case .leave: break
      }
      return nil
    }

    guard var held = topics[message.topic], let joinRef = held.joinRef, held.joined,
      message.joinRef == nil || message.joinRef == joinRef
    else { return nil }
    switch message.event {
    case "phx_error", "phx_close":
      held.joined = false
      held.joinRef = nil
      topics[message.topic] = held
      let reason = message.payload["reason"]?.string ?? message.event
      held.continuation.yield(.interrupted(reason))
      scheduleRejoin(message.topic)
    default:
      held.continuation.yield(.message(event: message.event, payload: message.payload))
    }
    return nil
  }

  private func joinReplied(_ topic: String, _ joinRef: String, ok: Bool, _ response: JSONValue) {
    guard var held = topics[topic], held.joinRef == joinRef else { return }
    if ok {
      held.joined = true
      held.delay = nil
      topics[topic] = held
      held.continuation.yield(.joined(response))
    } else {
      topics[topic] = nil
      held.continuation.yield(.refused(response))
      end(held)
    }
  }

  private func scheduleRejoin(_ topic: String) {
    guard var held = topics[topic] else { return }
    let wait = timing.next(after: held.delay)
    held.delay = wait
    let current = generation
    held.rejoin = Task {
      do { try await self.sleep(wait) } catch { return }
      self.rejoin(topic, current)
    }
    topics[topic] = held
  }

  private func rejoin(_ topic: String, _ current: Int) {
    guard generation == current, connection != nil, var held = topics[topic], held.joinRef == nil
    else { return }
    held.rejoin = nil
    topics[topic] = held
    sendJoin(topic)
  }

  private func sendJoin(_ topic: String) {
    guard var held = topics[topic] else { return }
    held.rejoin?.cancel()
    held.rejoin = nil
    let ref = nextRef()
    pending[ref] = .join(topic: topic, joinRef: ref)
    held.joinRef = ref
    held.joined = false
    topics[topic] = held
    send(ChannelMessage(joinRef: ref, ref: ref, topic: topic, event: "phx_join"))
  }

  private func interruptAll(_ reason: String) {
    for name in topics.keys {
      guard var held = topics[name] else { continue }
      held.rejoin?.cancel()
      held.rejoin = nil
      if held.joinRef != nil { held.continuation.yield(.interrupted(reason)) }
      held.joinRef = nil
      held.joined = false
      topics[name] = held
    }
  }

  private func end(_ held: Topic) {
    held.rejoin?.cancel()
    held.continuation.finish()
  }

  private func nextRef() -> String {
    lastRef += 1
    return String(lastRef)
  }

  private func send(_ message: ChannelMessage) {
    outgoing?.yield(message.text)
  }
}
