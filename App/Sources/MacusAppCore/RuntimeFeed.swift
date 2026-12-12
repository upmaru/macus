import Foundation

// The `runtime` topic of the server's `/live` channel (add-native-app, decision 5, "The
// `runtime` topic's payload"), reduced to what the Overview shows. Every payload carries
// `"v": 1`; a key this client does not know is ignored, and a value it cannot read makes the
// payload unreadable rather than guessed.

/// One status line from the daemon's runtime state stream, restricted to the documented keys.
public struct RuntimeStatusLine: Sendable, Equatable {
  /// `absent`, `stopped`, `starting`, `ready`, `stopping` or `failed`, or a newer value shown as
  /// sent.
  public var state: String
  public var ready: Bool
  /// `start`, `upgrade` or `rollback` while a lifecycle operation runs.
  public var operation: String?
  public var phase: String?
  /// Seconds since the runtime's start (or the running operation's start) when the line was
  /// sent. Lines are not sent for elapsed time alone, so the client counts on from here.
  public var elapsedSeconds: Int
  public var lastError: String?
  /// `"open"` only while Incus serves clients. Whether Incus data can be current is decided from
  /// this alone, never from `state` or `ready`.
  public var incusAccess: String

  public init(
    state: String, ready: Bool = false, operation: String? = nil, phase: String? = nil,
    elapsedSeconds: Int = 0, lastError: String? = nil, incusAccess: String = "closed"
  ) {
    self.state = state
    self.ready = ready
    self.operation = operation
    self.phase = phase
    self.elapsedSeconds = elapsedSeconds
    self.lastError = lastError
    self.incusAccess = incusAccess
  }

  init?(_ value: JSONValue) {
    guard let state = value["state"]?.string, let access = value["incus_access"]?.string,
      case .bool(let ready) = value["ready"] ?? .bool(false),
      let operation = Self.optional(value["operation"]),
      let phase = Self.optional(value["phase"]),
      let lastError = Self.optional(value["last_error"])
    else { return nil }
    let elapsed: Int
    switch value["elapsed_seconds"] {
    case .integer(let seconds)?: elapsed = Int(clamping: max(0, seconds))
    case nil, .null?: elapsed = 0
    default: return nil
    }
    self.init(
      state: state, ready: ready, operation: operation, phase: phase, elapsedSeconds: elapsed,
      lastError: lastError, incusAccess: access)
  }

  // `.some(nil)` for absent or null, `nil` for anything that is not a string.
  private static func optional(_ value: JSONValue?) -> String?? {
    switch value {
    case nil, .null?: .some(nil)
    case .string(let text)?: .some(text)
    default: nil
    }
  }
}

/// A figure the server read from Incus, or why it could not.
public enum IncusFigure<Value: Sendable & Equatable>: Sendable, Equatable {
  case value(Value)
  case unavailable(String)
}

/// The Incus resource figures the server reads each time Incus opens.
public struct IncusResources: Sendable, Equatable {
  public var cpus: Int
  public var memoryTotal: Int64
  public var memoryUsed: Int64
  public var diskTotal: Int64

  public init(cpus: Int, memoryTotal: Int64, memoryUsed: Int64, diskTotal: Int64) {
    self.cpus = cpus
    self.memoryTotal = memoryTotal
    self.memoryUsed = memoryUsed
    self.diskTotal = diskTotal
  }
}

/// What the server knows about Incus, beside the runtime status.
public enum IncusState: Sendable, Equatable {
  /// Incus is closed to clients: no figure is current and none is read.
  case closed
  /// Incus has opened and the figures are being read.
  case reading
  case open(version: IncusFigure<String>, resources: IncusFigure<IncusResources>)
}

/// The `runtime` topic's value: `{"status", "incus"}`.
public struct RuntimeValue: Sendable, Equatable {
  public var status: RuntimeStatusLine
  public var incus: IncusState

  public init(status: RuntimeStatusLine, incus: IncusState) {
    self.status = status
    self.incus = incus
  }

  /// Reads a value payload; `nil` when it is not one.
  public init?(_ payload: JSONValue) {
    guard let status = payload["status"].flatMap(RuntimeStatusLine.init),
      let incus = payload["incus"].flatMap(Self.incus)
    else { return nil }
    self.init(status: status, incus: incus)
  }

  private static func incus(_ value: JSONValue) -> IncusState? {
    switch value["state"]?.string {
    case "closed": return .closed
    case "reading": return .reading
    case "open":
      guard let version = value["version"].flatMap({ figure($0, \.string) }),
        let resources = value["resources"].flatMap({ figure($0, Self.resources) })
      else { return nil }
      return .open(version: version, resources: resources)
    default: return nil
    }
  }

  private static func figure<T>(_ value: JSONValue, _ read: (JSONValue) -> T?) -> IncusFigure<T>? {
    if let reason = value["unavailable"]?.string { return .unavailable(reason) }
    guard let inner = value["value"], let read = read(inner) else { return nil }
    return .value(read)
  }

  private static func resources(_ value: JSONValue) -> IncusResources? {
    guard case .integer(let cpus)? = value["cpus"],
      case .integer(let total)? = value["memory"]?["total"],
      case .integer(let used)? = value["memory"]?["used"],
      case .integer(let disk)? = value["disk"]?["total"]
    else { return nil }
    return IncusResources(
      cpus: Int(clamping: cpus), memoryTotal: total, memoryUsed: used, diskTotal: disk)
  }
}

/// What the `runtime` topic last delivered, and whether it is still current.
public struct RuntimeFeed: Sendable, Equatable {
  public enum Content: Sendable, Equatable {
    /// Nothing has arrived yet, or the server has no status yet (`pending`).
    case waiting
    /// The server cannot observe the runtime, with its reason (for example
    /// `runtime_unavailable` when the runtime service is not running).
    case unavailable(String)
    /// The latest value and when it arrived, for counting uptime on.
    case value(RuntimeValue, receivedAt: Date)
    /// A payload this client cannot read.
    case unreadable
  }

  public private(set) var content: Content = .waiting
  /// False once the topic is interrupted: what is held is shown as not current until the next
  /// join reply or push replaces it.
  public private(set) var current = false

  public init() {}

  /// The last value received, current or not.
  public var lastValue: RuntimeValue? {
    if case .value(let value, _) = content { value } else { nil }
  }

  /// Applies one event of the `runtime` topic.
  public mutating func apply(_ event: ChannelEvent, at now: Date) {
    switch event {
    case .joined(let payload):
      current = true
      if payload["pending"] == .bool(true) {
        content = .waiting
      } else if let reason = payload["unavailable"]?.string {
        content = .unavailable(reason)
      } else {
        content = Self.value(payload, now)
      }
    case .message(event: "status", let payload):
      current = true
      content = Self.value(payload, now)
    case .message(event: "unavailable", let payload):
      current = true
      content = .unavailable(payload["reason"]?.string ?? "unavailable")
    case .message:
      break
    case .refused, .interrupted:
      current = false
    }
  }

  /// Marks what is held as not current, as when the socket is lost.
  public mutating func interrupt() { current = false }

  private static func value(_ payload: JSONValue, _ now: Date) -> Content {
    RuntimeValue(payload).map { .value($0, receivedAt: now) } ?? .unreadable
  }
}
