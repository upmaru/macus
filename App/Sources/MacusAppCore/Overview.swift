import Foundation

/// What the Overview shows (add-native-app, decision 8): the server not set up, not reachable or
/// refusing, kept apart from a reachable server whose runtime is in one of its states.
public enum Overview: Sendable, Equatable {
  /// The selected state has no usable published endpoint; the condition says why and what to
  /// run.
  case notSetUp(EndpointCondition)
  /// The endpoint is published and the first connection is being made.
  case connecting
  /// The published server cannot be reached: it is not running. What was last received is kept
  /// for reference and is not current.
  case serverNotRunning(last: RuntimeValue?)
  /// The connection was lost or the server is busy, and the client is connecting again.
  case reconnecting(ChannelFailure, last: RuntimeValue?)
  /// The server refused the credentials or presented another certificate. Connecting again will
  /// not help until the endpoint or the credentials change.
  case refused(ChannelFailure)
  /// Connected, and waiting for the server's first runtime status.
  case waiting
  /// The server is reachable but cannot observe the runtime, with its reason.
  case runtimeUnavailable(String, current: Bool)
  /// The server sent a runtime payload this app cannot read.
  case unreadable
  /// The runtime's status. `current` is false while the topic is being joined again.
  case runtime(RuntimeValue, receivedAt: Date, current: Bool)

  /// Combines discovery, the socket's state and the topic's feed. `failure` is the socket's
  /// last failure since it was last connected.
  public init(
    condition: EndpointCondition, connected: Bool, failure: ChannelFailure?, feed: RuntimeFeed
  ) {
    guard case .published = condition else {
      self = .notSetUp(condition)
      return
    }
    if let failure, !connected {
      if !failure.retryable {
        self = .refused(failure)
      } else if failure.kind == .unreachable {
        self = .serverNotRunning(last: feed.lastValue)
      } else {
        self = .reconnecting(failure, last: feed.lastValue)
      }
      return
    }
    guard connected else {
      self = .connecting
      return
    }
    switch feed.content {
    case .waiting: self = .waiting
    case .unavailable(let reason): self = .runtimeUnavailable(reason, current: feed.current)
    case .unreadable: self = .unreadable
    case .value(let value, let receivedAt):
      self = .runtime(value, receivedAt: receivedAt, current: feed.current)
    }
  }
}

extension RuntimeValue {
  /// How the runtime's condition reads at a glance, for its colour.
  public enum Tone: Sendable, Equatable {
    case ready
    case busy
    case stopped
    case failed
  }

  /// Whether the runtime is presented as ready: ready, with Incus open to clients and no
  /// operation running. An upgrade keeps `state` ready while it closes Incus, so `state` alone
  /// never decides this.
  public var isReady: Bool {
    status.state == "ready" && status.incusAccess == "open" && status.operation == nil
  }

  /// One or two words for the runtime's condition. A running upgrade or rollback is named before
  /// the state it runs in.
  public var headline: String {
    switch status.operation {
    case "upgrade": return "Upgrading"
    case "rollback": return "Rolling back"
    default: break
    }
    switch status.state {
    case "ready": return isReady ? "Ready" : "Waiting for Incus"
    case "starting": return "Starting"
    case "stopping": return "Stopping"
    case "stopped": return "Stopped"
    case "failed": return "Failed"
    case "absent": return "Not created"
    default: return Self.humanized(status.state)
    }
  }

  public var tone: Tone {
    if isReady { return .ready }
    if status.operation != nil { return .busy }
    switch status.state {
    case "failed": return .failed
    case "stopped", "absent": return .stopped
    default: return .busy
    }
  }

  /// The running operation's phase, in words.
  public var phaseText: String? { status.phase.map(Self.humanized) }

  /// Whether the Incus figures are current: Incus is open and they have been read.
  public var incusCurrent: Bool {
    guard status.incusAccess == "open", case .open = incus else { return false }
    return true
  }

  /// Seconds since the runtime started (or the running operation began), counted on from the
  /// status received at `receivedAt`.
  public func elapsed(receivedAt: Date, now: Date) -> Int {
    status.elapsedSeconds + max(0, Int(now.timeIntervalSince(receivedAt)))
  }

  /// `reading_inventory` becomes "Reading inventory".
  static func humanized(_ value: String) -> String {
    let words = value.replacingOccurrences(of: "_", with: " ")
    return words.prefix(1).uppercased() + words.dropFirst()
  }
}

extension Overview {
  /// A short line about a failure, never naming a credential.
  public static func explain(_ failure: ChannelFailure) -> String {
    switch failure.kind {
    case .certificateMismatch:
      "The server presented a certificate other than the published one. Nothing was sent."
    case .refused:
      "The server refused this app's credentials (HTTP \(failure.status.map(String.init) ?? "403"))."
    case .unavailable:
      "The server is busy (HTTP \(failure.status.map(String.init) ?? "503")). Trying again."
    case .unreachable: "The server is not reachable."
    case .closed: "The connection to the server ended."
    case .heartbeatTimeout: "The server stopped answering."
    case .protocolError: "The server sent something this app cannot read."
    }
  }
}
