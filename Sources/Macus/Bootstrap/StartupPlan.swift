import Darwin
import Foundation

/// The checks `start` makes before it creates anything, shared with `start --plan` so both refuse
/// the same hosts with the same words. They read only.
enum StartupPreflight {
  static func host(
    stateDirectory: URL, capabilities: @Sendable () async -> HostCapabilities,
    hasEntitlement: @Sendable () -> Bool
  ) async throws {
    try BootstrapStore.validateState(stateDirectory)
    guard await capabilities().supported else {
      throw RuntimeError(
        .unavailable,
        "Apple virtualization is unavailable on this host. macus start will not download or create a runtime."
      )
    }
    guard hasEntitlement() else {
      throw RuntimeError(
        .unavailable,
        "The macus executable is missing the virtualization entitlement. Install the entitled binary before macus start."
      )
    }
  }

  /// The Incus client start would use, or the Homebrew that would install it. Runs neither.
  static func client(_ service: IncusClientService, override: String?) throws -> IncusAvailability {
    let availability = try service.availability(override: override)
    if availability == .missing {
      throw RuntimeError(
        .unavailable,
        "Incus CLI was not found on PATH and Homebrew is not installed. Install Homebrew from https://brew.sh, then rerun macus start. macus does not install Homebrew or use sudo."
      )
    }
    return availability
  }
}

/// What `start` would do for a state (`macus start --plan`). Making one takes no lock, contacts no
/// Macus service and writes nothing.
struct StartupPlan: Sendable, Equatable {
  struct Stage: Sendable, Equatable {
    var stage: StartupStage
    var skip: Bool
  }

  var stateDirectory: String
  var runtime: ExistingRuntime
  /// The appliance a new runtime would be created from.
  var applianceID: String?
  /// The unpacked appliance is there with the catalog's size. `start` also checks its SHA-256,
  /// which reads several gigabytes, and downloads it again when that does not match.
  var cached: Bool
  var downloadBytes: Int64
  var cpuCount: Int
  var memoryMib: UInt64
  var dataDiskGib: UInt64
  var stages: [Stage]

  static func make(
    stateDirectory: URL, catalog: ApplianceCatalogEntry, withoutClient: Bool
  ) throws -> StartupPlan {
    let paths = RuntimePaths(directory: stateDirectory)
    let runtime = try BootstrapStore.existingRuntime(paths.directory)
    let cached = try runtime == .absent && isCached(catalog, paths: paths)
    let configuration = try configuration(paths, runtime: runtime)
    let existing: [StartupStage] = [.acquisition, .verification, .preparation, .runtimeCreation]
    return StartupPlan(
      stateDirectory: paths.directory.path, runtime: runtime,
      applianceID: runtime == .absent ? catalog.id : nil, cached: cached,
      downloadBytes: runtime == .absent && !cached ? catalog.archiveBytes : 0,
      cpuCount: configuration.cpuCount, memoryMib: configuration.memoryMib,
      dataDiskGib: configuration.dataDiskGib,
      stages: StartupStage.startStages.map {
        Stage(
          stage: $0,
          skip: runtime == .existing && existing.contains($0) || $0 == .clientSetup && withoutClient
        )
      })
  }

  private static func isCached(_ entry: ApplianceCatalogEntry, paths: RuntimePaths) throws -> Bool {
    let root = paths.applianceCache(entry.id).appendingPathComponent("root.raw")
    guard FileManager.default.fileExists(atPath: root.path) else { return false }
    try requireOwnedRegular(root)
    return try fileSize(root) == entry.rawBytes
  }

  /// The runtime's own resources, or those start gives a new one.
  private static func configuration(_ paths: RuntimePaths, runtime: ExistingRuntime) throws
    -> RuntimeConfiguration
  {
    guard runtime == .existing else { return RuntimeConfiguration(applianceManifestPath: "/") }
    do {
      return try JSON.decoder().decode(
        RuntimeConfiguration.self, from: Data(contentsOf: paths.config))
    } catch {
      throw RuntimeError(
        .invalidConfiguration,
        "The runtime's configuration at \(paths.config.path) cannot be read. Nothing was changed.")
    }
  }

  var object: [String: Any] {
    var appliance: [String: Any] = [
      "cached": cached, "download_required": downloadBytes > 0, "download_bytes": downloadBytes,
    ]
    if let applianceID { appliance["id"] = applianceID }
    return [
      "plan": 1,
      "state_directory": stateDirectory,
      "runtime": runtime == .existing ? "existing" : "absent",
      "appliance": appliance,
      "configuration": [
        "cpu_count": cpuCount, "memory_mib": memoryMib, "data_disk_gib": dataDiskGib,
      ],
      "stages": stages.map { ["stage": $0.stage.rawValue, "skip": $0.skip] as [String: Any] },
    ]
  }
}

extension StartupStage {
  /// The stages `start` reports, in order.
  static let startStages: [StartupStage] = [
    .preflight, .acquisition, .verification, .preparation, .serviceActivation, .runtimeCreation,
    .provisioning, .readiness, .clientSetup,
  ]
}
