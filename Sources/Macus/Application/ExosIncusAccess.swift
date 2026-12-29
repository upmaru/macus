import Foundation

/// What exOS may do in Incus, as its own program in the appliance reports it over the guest
/// helper. It holds names of projects and a fingerprint, so only the server gets all of it.
public struct GuestIncusAccess: Codable, Sendable, Equatable {
  public struct Certificate: Codable, Sendable, Equatable {
    public let fingerprint: String
    public let generation: Int
    /// The end of its validity in Unix milliseconds.
    public let notAfter: Int64
  }
  public struct Skipped: Codable, Sendable, Equatable {
    public let project: String
    /// `missing` or `unrestricted`.
    public let reason: String
  }
  public struct Correction: Codable, Sendable, Equatable {
    /// Unix milliseconds.
    public let at: Int64
    public let kind: String
  }
  /// `waiting`, `ready` or `refused` from the program. The helper adds `absent` for an image
  /// without it, `unavailable` for one that does not answer, and `unknown` until it has asked.
  public let state: String
  public let reason: String?
  /// The value of the present start of the guest, which a list has to name.
  public let start: String?
  public let certificate: Certificate?
  /// The highest numbers that exOS accepted. It reports them while it waits as well, so a server
  /// that lost its own can go on above them.
  public let revision: Int?
  public let generation: Int?
  /// The projects in force.
  public let projects: [String]?
  public let skipped: [Skipped]?
  public let corrected: Correction?

  init(state: String, reason: String? = nil) {
    self.state = state
    self.reason = reason
    start = nil
    certificate = nil
    revision = nil
    generation = nil
    projects = nil
    skipped = nil
    corrected = nil
  }

  static let absent = "absent"
  static let unavailable = "unavailable"
}

/// `exos_incus_access` in runtime health, for everybody who may read it. It is made of words that
/// are written here and of nothing that the guest sent, so no project, fingerprint or address can
/// come through, also from a field that is added to the report later.
public struct ExosIncusAccess: Encodable, Sendable, Equatable {
  public enum State: String, Encodable, Sendable, CaseIterable {
    case waiting, ready, refused, absent, unavailable, unknown
  }
  public enum Reason: String, Encodable, Sendable, CaseIterable {
    case stateDamaged = "state_damaged"
    case notValid = "not_valid"
    case entryRemoved = "entry_removed"
    case entryExchanged = "entry_exchanged"
    case listenerConflict = "listener_conflict"
    case listenerUnavailable = "listener_unavailable"
    case incusUnavailable = "incus_unavailable"
    case noAuthority = "no_authority"
    /// Any other word of the guest.
    case other
  }
  public let state: State
  public let reason: Reason?

  init(_ access: GuestIncusAccess) {
    state = State(rawValue: access.state) ?? .unavailable
    reason = access.reason.map { Reason(rawValue: $0) ?? .other }
  }
}

/// The signed list of the projects that agents may use, on the guest helper's port for the exOS
/// seed. The daemon passes the bytes on: the server signed them and exOS checks them, so
/// changing one would make the signature wrong. They are not kept, logged or named in an error.
enum IncusAccessDelivery {
  static let path = "/incus-access"
  static let maximum = 65_536
  /// Longer than the helper can need: 30 s for a list, and before and after it a check of 5 s for
  /// the program and 5 s for systemd.
  static let timeout = Duration.seconds(55)
  /// Longer than the longest status, which has all projects and those left out.
  private static let maximumAnswer = 65_536 + 1024
  /// The program's and the helper's words for a list that was not taken.
  private static let refusals: Set = [
    "list_malformed", "list_too_large", "format_unsupported", "signature_invalid", "wrong_issuer",
    "wrong_target", "wrong_start", "old_generation", "old_revision", "revision_conflict",
    "no_authority", "verification_unavailable", "access_unavailable",
  ]

  static func send(_ list: Data, on stream: GuestStream) async throws -> GuestIncusAccess {
    let (status, body) = try await GuestHelperRequest.send(
      "PUT", path, body: list, on: stream, timeout: timeout, maximum: maximumAnswer,
      name: "List of agent projects")
    if status == 200 {
      guard let access = try? JSON.decoder().decode(GuestIncusAccess.self, from: body) else {
        throw RuntimeError(.unavailable, "exOS gave no valid answer to the list of agent projects")
      }
      return access
    }
    struct Refusal: Decodable { let error: String }
    let code = (try? JSON.decoder().decode(Refusal.self, from: body))?.error
    if code == "access_absent" { throw unsupported }
    // A known word, never a text of the guest.
    let reason = code.flatMap { refusals.contains($0) ? " (\($0))" : nil } ?? ""
    throw RuntimeError(
      (400..<500).contains(status) ? .invalidRequest : .unavailable,
      (400..<500).contains(status)
        ? "exOS refused the list of agent projects\(reason)"
        : "exOS could not take the list of agent projects\(reason)")
  }

  /// What is true now. The helper asks the program for each of these requests.
  static func read(on stream: GuestStream) async throws -> GuestIncusAccess {
    let (status, body) = try await GuestHelperRequest.get(
      path, on: stream, timeout: timeout, maximum: maximumAnswer,
      name: "Access of exOS to Incus")
    guard status == 200, let access = try? JSON.decoder().decode(GuestIncusAccess.self, from: body)
    else {
      throw RuntimeError(.unavailable, "The guest gave no valid answer about exOS and Incus")
    }
    return access
  }

  static let unsupported = RuntimeError(
    .unavailable,
    "This appliance does not let exOS use Incus. \(RuntimeService.upgradeRemedy).")
}
