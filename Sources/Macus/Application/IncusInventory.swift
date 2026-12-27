import Foundation

/// Names Incus lists in one project: instances, default-pool volumes, managed networks and
/// profiles. Names only; nothing here reads or changes a workload.
public struct IncusProjectInventory: Codable, Sendable, Equatable {
  public var name: String
  public var instances: [String]
  /// `type/name`, such as `custom/backups` or `container/web`. Image volumes are left out:
  /// Incus expires cached images on its own schedule, which is not a loss.
  public var volumes: [String]
  /// Managed networks only; unmanaged entries are the guest's own interfaces.
  public var networks: [String]
  public var profiles: [String]
}

public struct IncusInventory: Codable, Sendable, Equatable {
  public var schemaVersion = 1
  /// Sorted by name.
  public var projects: [IncusProjectInventory]

  public init(projects: [IncusProjectInventory]) {
    self.projects = projects.sorted { $0.name < $1.name }
  }

  /// Every name in `earlier` that this inventory lacks, as `kind name (project p)`. New names
  /// are allowed.
  func missing(from earlier: IncusInventory) -> [String] {
    var result: [String] = []
    let now = Dictionary(projects.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    for project in earlier.projects {
      guard let current = now[project.name] else {
        result.append("project \(project.name)")
        continue
      }
      let kinds: [(String, [String], [String])] = [
        ("instance", project.instances, current.instances),
        ("volume", project.volumes, current.volumes),
        ("network", project.networks, current.networks),
        ("profile", project.profiles, current.profiles),
      ]
      for (kind, before, after) in kinds {
        let present = Set(after)
        for name in before where !present.contains(name) {
          result.append("\(kind) \(name) (project \(project.name))")
        }
      }
    }
    return result
  }
}

/// What the upgrade result says about the comparison.
public struct UpgradeInventoryOutcome: Codable, Sendable, Equatable {
  /// False when the previous guest could not be queried.
  public var compared: Bool
  public var skippedReason: String?
  /// The inventory of the upgraded runtime, for the user to check.
  public var current: IncusInventory
}

extension IncusInventory {
  /// One Incus API read, returning the response's `metadata`.
  protocol Querying: Sendable {
    func get(_ path: String) async throws -> Data
  }
}

extension IncusInventory {
  /// The guest an upgrade reads, for the daemon's own reads. It does not depend on the runtime
  /// being ready, so it works while the relays are closed to clients.
  struct Guest: Sendable {
    /// Whether the guest helper lists the names itself. Helpers before exOS do not.
    let servesInventory: Bool
    let open: @Sendable (_ port: UInt32) async throws -> GuestStream
  }

  /// Production reads the guest helper and Incus; tests substitute their own source.
  protocol Source: Sendable {
    /// Returns once Incus runs no background task, so a read is not taken mid-change.
    func awaitIdle(_ guest: Guest) async throws
    func read(_ guest: Guest) async throws -> IncusInventory
  }
}

/// Names come from the guest helper, which needs neither exOS nor the Incus relay. A guest whose
/// helper does not list them is an older root about to be replaced: it is read over the Incus
/// relay, as is whether Incus is still busy, until the relay goes in stage 3.
struct GuestInventorySource: IncusInventory.Source {
  var timeout = 30

  private func incus(_ guest: IncusInventory.Guest) -> RelayIncusQuery {
    RelayIncusQuery(open: { try await guest.open(FlowRelayProtocol.port) }, timeout: timeout)
  }
  func awaitIdle(_ guest: IncusInventory.Guest) async throws {
    try await IncusInventory.Reader.awaitIdle(incus(guest))
  }
  func read(_ guest: IncusInventory.Guest) async throws -> IncusInventory {
    guard guest.servesInventory else { return try await IncusInventory.Reader.read(incus(guest)) }
    return try await GuestInventory.read(try await guest.open(GuestInventory.port))
  }
}

/// The guest helper's read-only inventory endpoint. It accepts this one request.
enum GuestInventory {
  static let port: UInt32 = 8448
  static let path = "/inventory"
  static let maximum = 16 * 1_048_576
  /// Longer than the helper gives itself to read Incus (30 s) and to answer (10 s).
  static let timeout = Duration.seconds(45)

  static func read(_ stream: GuestStream) async throws -> IncusInventory {
    let (status, body) = try await GuestHelperRequest.get(
      path, on: stream, timeout: timeout, maximum: maximum, name: "Guest inventory")
    guard status == 200 else {
      throw RuntimeError(.unavailable, "The guest helper answered \(status) for the inventory")
    }
    let inventory = try JSON.decoder().decode(IncusInventory.self, from: body)
    guard inventory.schemaVersion == 1 else {
      throw RuntimeError(
        .unavailable, "The guest helper lists inventory version \(inventory.schemaVersion)")
    }
    return IncusInventory(projects: inventory.projects)
  }
}

extension IncusInventory {
  enum Reader {
    /// The pool bootstrap creates on `tama-data/workloads`.
    static let pool = "default"

    static let operationsPath = "/1.0/operations?all-projects=true&recursion=1"

    /// Polls until no task operation runs in any project. Websocket operations, such as an
    /// exec session whose client was closed out, are not waited for.
    static func awaitIdle(
      _ query: any Querying, timeout: Duration = .seconds(60),
      poll: Duration = .milliseconds(500)
    ) async throws {
      let deadline = ContinuousClock.now.advanced(by: timeout)
      while true {
        let running = try runningTasks(try await query.get(operationsPath))
        if running.isEmpty { return }
        guard ContinuousClock.now < deadline else {
          throw RuntimeError(
            .unavailable,
            "Incus is still running \(running.count) operation(s): \(running.prefix(3).joined(separator: "; "))"
          )
        }
        try await Task.sleep(for: poll)
      }
    }

    /// The descriptions of running task operations in an operations listing's metadata.
    static func runningTasks(_ metadata: Data) throws -> [String] {
      let object = try JSONSerialization.jsonObject(with: metadata, options: [.fragmentsAllowed])
      let running = (object as? [String: Any])?["running"] as? [[String: Any]] ?? []
      return running.filter { $0["class"] as? String == "task" }.map {
        $0["description"] as? String ?? "task"
      }
    }

    static func read(_ query: any Querying) async throws -> IncusInventory {
      let projectURLs = try decodeURLs(try await query.get("/1.0/projects"))
      var projects: [IncusProjectInventory] = []
      for url in projectURLs {
        let name = try lastName(url, prefix: "/1.0/projects")
        let scope = "project=\(queryEscape(name))"
        let instances = try decodeURLs(try await query.get("/1.0/instances?\(scope)"))
          .map { try lastName($0, prefix: "/1.0/instances") }
        let volumes = try decodeURLs(
          try await query.get("/1.0/storage-pools/\(pool)/volumes?\(scope)")
        )
        .map { try lastName($0, prefix: "/1.0/storage-pools/\(pool)/volumes") }
        .filter { !$0.hasPrefix("image/") }
        let networks = try JSON.decoder().decode(
          [NetworkEntry].self, from: try await query.get("/1.0/networks?\(scope)&recursion=1")
        )
        .filter(\.managed).map(\.name)
        let profiles = try decodeURLs(try await query.get("/1.0/profiles?\(scope)"))
          .map { try lastName($0, prefix: "/1.0/profiles") }
        projects.append(
          IncusProjectInventory(
            name: name, instances: instances.sorted(), volumes: volumes.sorted(),
            networks: networks.sorted(), profiles: profiles.sorted()))
      }
      return IncusInventory(projects: projects)
    }

    private struct NetworkEntry: Decodable {
      let name: String
      let managed: Bool
    }

    private static func decodeURLs(_ data: Data) throws -> [String] {
      try JSON.decoder().decode([String].self, from: data)
    }

    /// The path below `prefix`, without its query, each component percent-decoded.
    static func lastName(_ url: String, prefix: String) throws -> String {
      let path = url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
      guard path.hasPrefix(prefix + "/") else {
        throw RuntimeError(.io, "Unexpected Incus URL \(url)")
      }
      let components = path.dropFirst(prefix.count + 1).split(
        separator: "/", omittingEmptySubsequences: false)
      let decoded = try components.map { component -> String in
        guard !component.isEmpty, let value = String(component).removingPercentEncoding else {
          throw RuntimeError(.io, "Unexpected Incus URL \(url)")
        }
        return value
      }
      return decoded.joined(separator: "/")
    }

    static func queryEscape(_ value: String) -> String {
      var allowed = CharacterSet.alphanumerics
      allowed.insert(charactersIn: "-._~")
      return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
  }
}

/// Incus requests over an internal relay stream (`RelayedRequest`).
struct RelayIncusQuery: IncusInventory.Querying {
  let open: @Sendable () async throws -> GuestStream
  let timeout: Int

  func get(_ path: String) async throws -> Data {
    let response = try await RelayedRequest.get(
      path, open: open, deadline: .now.advanced(by: .seconds(timeout)))
    guard response.status == 200 else {
      throw RuntimeError(.unavailable, "Incus answered \(response.status) for \(path)")
    }
    guard
      let object = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
      let metadata = object["metadata"]
    else { throw RuntimeError(.io, "Incus returned no metadata for \(path)") }
    return try JSONSerialization.data(withJSONObject: metadata, options: [.fragmentsAllowed])
  }
}
