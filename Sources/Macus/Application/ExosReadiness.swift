import Foundation

/// The exOS side of the appliance as the guest helper reports it. It never decides whether the
/// guest is healthy.
public struct GuestExos: Codable, Sendable, Equatable {
  /// The framing the helper speaks on `ExosRelay.port`.
  public let relayVersion: Int
  /// `"available"` when the socket of `exos-router` accepted a connection.
  public let router: String
  public init(relayVersion: Int, router: String) {
    self.relayVersion = relayVersion
    self.router = router
  }
  var servesRelay: Bool { relayVersion == FlowRelayProtocol.version }
}

/// exOS readiness in runtime health and status, apart from the state of the runtime itself.
public struct ExosStatus: Codable, Sendable, Equatable {
  public enum State: String, Codable, Sendable { case ready, starting, unavailable, incompatible }
  public let state: State
  /// Why exOS is not ready, and what to do about it where the owner can do something.
  public let detail: String?
}

/// `GET /runtime/health`: the guest's own health, with exOS readiness beside it.
public struct RuntimeHealth: Encodable, Sendable {
  public let guest: GuestHealth
  public let exos: ExosStatus
  private enum CodingKeys: String, CodingKey { case exos }
  public func encode(to encoder: any Encoder) throws {
    try guest.encode(to: encoder)
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(exos, forKey: .exos)
  }
}

/// The relay to `exos-router`: bytes only. The server signs what it sends before it gets here.
enum ExosRelay {
  static let port: UInt32 = 8446
}

/// The readiness route of `exos-router` (design decision 13), read through the same relay as
/// every other exOS request. It needs no assertion and names no workload.
enum ExosProbe {
  static let path = "/ready"
  /// The router protocol this Macus requires.
  static let routerProtocol = "exos-router/1"

  enum Result: Sendable, Equatable {
    case ready
    /// No answer in time, or an answer that exOS itself is down.
    case silent
    /// A router that answered, but not with the protocol this Macus requires.
    case incompatible
  }

  static func run(
    open: @escaping @Sendable () async throws -> GuestStream, timeout: Duration
  ) async -> Result {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    guard
      let response = try? await RelayedRequest.get(path, open: open, deadline: deadline)
    else { return .silent }
    return judge(response)
  }

  static func judge(_ response: LocalHTTPResponse) -> Result {
    struct Answer: Decodable { let `protocol`: String }
    if response.status >= 500 { return .silent }
    guard response.status == 200,
      let answer = try? JSON.decoder().decode(Answer.self, from: response.body),
      answer.protocol == routerProtocol
    else { return .incompatible }
    return .ready
  }
}
