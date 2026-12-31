import Foundation

/// The exOS side of the appliance as the guest helper reports it. It never decides whether the
/// guest is healthy.
public struct GuestExos: Codable, Sendable, Equatable {
  /// The framing the helper speaks on `ExosRelay.port`.
  public let relayVersion: Int
  /// `"available"` when the socket of `exos-router` accepted a connection.
  public let router: String
  /// The exOS seed the helper installed. Absent from helpers that take none.
  public let seed: GuestExosSeed?
  /// The versions of the exOS state in the running image. Nil for an image that keeps none on
  /// the data disk, and empty if the image has a list that cannot be used.
  public let imageVersions: [String: Int]?
  /// The versions in the record of the pool, once the guest has read it.
  public let stateVersions: [String: Int]?
  /// What the guest refused on the data disk: exOS as a whole, or single providers.
  public let problems: [ExosProblem]
  /// What exOS may do in Incus. Nil for a helper that takes no list of agent projects.
  public let incusAccess: GuestIncusAccess?
  public init(
    relayVersion: Int, router: String, seed: GuestExosSeed? = nil,
    imageVersions: [String: Int]? = nil, stateVersions: [String: Int]? = nil,
    problems: [ExosProblem] = [], incusAccess: GuestIncusAccess? = nil
  ) {
    self.relayVersion = relayVersion
    self.router = router
    self.seed = seed
    self.imageVersions = imageVersions
    self.stateVersions = stateVersions
    self.problems = problems
    self.incusAccess = incusAccess
  }
  private enum CodingKeys: String, CodingKey {
    case relayVersion, router, seed, imageVersions, stateVersions, problems, incusAccess
  }
  /// What the helper reports and `problems` holds. It has `checkpoint_key` exactly for the
  /// images that have a list.
  private enum ReportKeys: String, CodingKey {
    case state, reason, refusedProviders, checkpointKey
  }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func versions(_ key: CodingKeys) -> [String: Int]? {
      guard let found = try? values.decode([String: Int].self, forKey: key) else { return nil }
      return ExosStateVersions.areValid(found) ? found : nil
    }
    let report = try decoder.container(keyedBy: ReportKeys.self)
    let hasList = values.contains(.imageVersions) || report.contains(.checkpointKey)
    self.init(
      relayVersion: try values.decode(Int.self, forKey: .relayVersion),
      router: try values.decode(String.self, forKey: .router),
      seed: try values.decodeIfPresent(GuestExosSeed.self, forKey: .seed),
      imageVersions: hasList ? versions(.imageVersions) ?? [:] : nil,
      stateVersions: versions(.stateVersions), problems: Self.problems(report),
      incusAccess: values.contains(.incusAccess)
        ? (try? values.decode(GuestIncusAccess.self, forKey: .incusAccess))
          ?? GuestIncusAccess(state: GuestIncusAccess.unavailable) : nil)
  }

  /// None of it can make the report unreadable: a part that is not as expected is left out.
  private static func problems(_ report: KeyedDecodingContainer<ReportKeys>) -> [ExosProblem] {
    struct Key: Decodable { let state: String }
    if (try? report.decode(String.self, forKey: .state)) == "refused" {
      let reason = (try? report.decode(String.self, forKey: .reason)) ?? ""
      return [ExosProblem(name: "exos", reason: ExosRefusal(guest: reason))]
    }
    let providers =
      (try? report.decode([String: String].self, forKey: .refusedProviders)) ?? [:]
    let damaged = (try? report.decode(Key.self, forKey: .checkpointKey))?.state == "damaged"
    return (damaged ? [ExosProblem(name: "keys", reason: .checkpointKeyDamaged)] : [])
      + providers.sorted { $0.key < $1.key }
      .filter { ExosStateVersions.isName($0.key) && $0.key != "exos" && $0.key != "keys" }
      .map { ExosProblem(name: $0.key, reason: ExosRefusal(guest: $0.value)) }
  }
  var servesRelay: Bool { relayVersion == FlowRelayProtocol.version }
}

/// Which exOS seed the appliance has, never what is in it.
public struct GuestExosSeed: Codable, Sendable, Equatable {
  /// `absent`, `installed`, `pending` (exOS has not restarted with it), `invalid` or `failed`.
  /// The answer to a delivery is `installed` or `unchanged`.
  public let state: String
  /// The SHA-256 of the installed seed's bytes.
  public let sha256: String?
  /// exOS's ID of the reader key in that seed.
  public let readerKeyId: String?
  /// The host that the data disk belongs to. Nil if the appliance does not say, which is not the
  /// same as a disk without one: the server makes a host ID only for that.
  public let host: Host?
  public enum Host: Sendable, Equatable {
    case unowned
    case id(String)
  }
  public init(
    state: String, sha256: String? = nil, readerKeyId: String? = nil, host: Host? = nil
  ) {
    self.state = state
    self.sha256 = sha256
    self.readerKeyId = readerKeyId
    self.host = host
  }
  private enum CodingKeys: String, CodingKey { case state, sha256, readerKeyId, hostId }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let host: Host? =
      !values.contains(.hostId)
      ? nil
      : try values.decodeNil(forKey: .hostId)
        // Anything else is not known.
        ? .unowned : (try? values.decode(String.self, forKey: .hostId)).map(Host.id)
    self.init(
      state: try values.decode(String.self, forKey: .state),
      sha256: try values.decodeIfPresent(String.self, forKey: .sha256),
      readerKeyId: try values.decodeIfPresent(String.self, forKey: .readerKeyId), host: host)
  }
  /// A disk without a host is `null`, and an appliance that does not say has no field.
  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(state, forKey: .state)
    try values.encodeIfPresent(sha256, forKey: .sha256)
    try values.encodeIfPresent(readerKeyId, forKey: .readerKeyId)
    switch host {
    case nil: break
    case .unowned: try values.encodeNil(forKey: .hostId)
    case .id(let id): try values.encode(id, forKey: .hostId)
    }
  }
}

/// exOS readiness in runtime health and status, apart from the state of the runtime itself.
public struct ExosStatus: Codable, Sendable, Equatable {
  public enum State: String, Codable, Sendable { case ready, starting, unavailable, incompatible }
  public let state: State
  /// Why exOS is not ready, and what to do about it where the owner can do something.
  public let detail: String?
  /// What the guest refused on the data disk. Absent if there is nothing, and it can name a
  /// provider while exOS itself is ready.
  public var problems: [ExosProblem]? = nil
}

/// `GET /runtime/health`: the guest's own health, with exOS readiness, the installed seed's
/// digest and the state of exOS's access to Incus beside it. The gateway publishes it.
public struct RuntimeHealth: Encodable, Sendable {
  public let guest: GuestHealth
  public let exos: ExosStatus
  private enum CodingKeys: String, CodingKey { case exos, exosSeed, exosIncusAccess }
  public func encode(to encoder: any Encoder) throws {
    try guest.encode(to: encoder)
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(exos, forKey: .exos)
    try container.encodeIfPresent(guest.exos?.seed, forKey: .exosSeed)
    try container.encodeIfPresent(
      guest.exos?.incusAccess.map(ExosIncusAccess.init), forKey: .exosIncusAccess)
  }
}

/// The relay to `exos-router`: bytes only. The server signs what it sends before it gets here.
enum ExosRelay {
  static let port: UInt32 = 8446
}

/// The guest helper's port for the exOS seed. The daemon passes the bytes on: the server built
/// them and the helper checks them. Neither they nor a part of them is kept, logged or named in
/// an error.
enum ExosSeedDelivery {
  static let port: UInt32 = 8449
  static let path = "/seed"
  static let maximum = 65_536
  /// Longer than the helper gives exOS to restart (120 s).
  static let timeout = Duration.seconds(135)

  static func send(_ seed: Data, on stream: GuestStream) async throws -> GuestExosSeed {
    let (status, body) = try await GuestHelperRequest.send(
      "PUT", path, body: seed, on: stream, timeout: timeout, maximum: 4096, name: "exOS seed")
    switch status {
    case 200: return try JSON.decoder().decode(GuestExosSeed.self, from: body)
    case 400, 413: throw RuntimeError(.invalidRequest, "The appliance refused the exOS seed")
    case 409:
      throw RuntimeError(.conflict, "The data disk belongs to another exOS host than the seed")
    default:
      struct Refusal: Decodable { let error: String }
      let refusal = try? JSON.decoder().decode(Refusal.self, from: body)
      throw RuntimeError(
        .unavailable,
        refusal?.error == "exos_not_restarted"
          ? "exOS did not restart with its new seed"
          : "The appliance could not install the exOS seed")
    }
  }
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
