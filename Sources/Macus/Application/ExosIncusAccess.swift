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
  /// without it, and `unavailable` for one that does not answer.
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

  /// The part that everybody who may read the runtime's health can see: no project, no
  /// fingerprint and no address, whatever the guest sends in these two fields.
  var published: ExosIncusAccess {
    func word(_ value: String) -> String? {
      value.wholeMatch(of: /[a-z_]{1,64}/) == nil ? nil : value
    }
    return ExosIncusAccess(
      state: word(state) ?? Self.unavailable, reason: reason.flatMap(word))
  }

  static let absent = "absent"
  static let unavailable = "unavailable"
}

/// `exos_incus_access` in runtime health.
public struct ExosIncusAccess: Codable, Sendable, Equatable {
  public let state: String
  public let reason: String?
}

/// The signed list of the projects that agents may use, on the guest helper's port for the exOS
/// seed. The daemon passes the bytes on: the server signed them and exOS checks them, so
/// changing one would make the signature wrong. They are not kept, logged or named in an error.
enum IncusAccessDelivery {
  static let path = "/incus-access"
  static let maximum = 65_536
  /// Longer than the helper waits for the program: 5 s for a check that runs, 30 s for the list
  /// and 5 s for the status after it.
  static let timeout = Duration.seconds(45)

  static func send(_ list: Data, on stream: GuestStream) async throws -> GuestIncusAccess {
    let (status, body) = try await GuestHelperRequest.send(
      "PUT", path, body: list, on: stream, timeout: timeout, maximum: 65_536 + 1024,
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
    // The program's word for it, never a text of its own.
    let reason = code.flatMap { $0.wholeMatch(of: /[a-z_]{1,64}/) == nil ? nil : " (\($0))" } ?? ""
    throw RuntimeError(
      (400..<500).contains(status) ? .invalidRequest : .unavailable,
      (400..<500).contains(status)
        ? "exOS refused the list of agent projects\(reason)"
        : "exOS could not take the list of agent projects\(reason)")
  }

  static let unsupported = RuntimeError(
    .unavailable,
    "This appliance does not let exOS use Incus. \(RuntimeService.upgradeRemedy).")
}
