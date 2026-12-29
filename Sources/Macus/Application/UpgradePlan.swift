import Foundation

/// An installed Incus package version from APK or Nix. The package's upstream version
/// provides cross-appliance ordering. APK revisions can resolve direction at the same version.
struct IncusPackageVersion: Sendable {
  let upstream: [Int]
  let apkRevision: Int?

  init?(_ text: String) {
    let components = text.split(separator: "-", omittingEmptySubsequences: false)
    guard let version = components.first else { return nil }
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.count <= 8,
      parts.allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy(\.isASCIIDigit) })
    else { return nil }

    switch components.count {
    case 1:
      apkRevision = nil
    case 2:
      let suffix = components[1]
      let revision = suffix.dropFirst()
      guard suffix.first == "r", !revision.isEmpty, revision.count <= 9,
        revision.allSatisfy(\.isASCIIDigit), let value = Int(revision)
      else { return nil }
      apkRevision = value
    case 5:
      guard components[1] == "unstable", Self.isSnapshotDate(components[2...]) else { return nil }
      apkRevision = nil
    default:
      return nil
    }
    upstream = parts.map { Int($0)! }
  }

  private static func isSnapshotDate(_ parts: ArraySlice<Substring>) -> Bool {
    let date = Array(parts)
    guard date[0].count == 4, date[1].count == 2, date[2].count == 2,
      date.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }),
      let year = Int(date[0]), let month = Int(date[1]), let day = Int(date[2]), year > 0
    else { return false }
    return DateComponents(
      calendar: Calendar(identifier: .gregorian), year: year, month: month, day: day
    ).isValidDate
  }

  /// Only APK revisions establish an order for differing packages at the same upstream version.
  func compare(to other: Self) -> ComparisonResult {
    let count = max(upstream.count, other.upstream.count)
    for index in 0..<count {
      let left = index < upstream.count ? upstream[index] : 0
      let right = index < other.upstream.count ? other.upstream[index] : 0
      if left != right { return left < right ? .orderedAscending : .orderedDescending }
    }
    guard let lhs = apkRevision, let rhs = other.apkRevision, lhs != rhs else {
      return .orderedSame
    }
    return lhs < rhs ? .orderedAscending : .orderedDescending
  }
}

extension Character {
  fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

public enum UpgradeClass: String, Codable, Sendable {
  /// The Incus package is exactly equal and no version of the exOS state rises: only the root is
  /// replaced.
  case reversible
  /// The Incus package or a version of the exOS state is newer or unknown: the data disk is
  /// copied before the new root boots.
  case migrating
}

/// The pool the upgrade seed names. The GUID only selects the pool; the guest proves it.
public struct UpgradeStorageIdentity: Codable, Sendable, Equatable {
  public let poolGuid: String
  public let layout: String
  /// `health` from the daemon's record, `serial` from the last storage marker in serial.log.
  public let source: String
}

public struct UpgradePlan: Codable, Sendable, Equatable {
  public var schemaVersion = 1
  /// The state's catalog ID and recorded payload revision both match the installed package.
  public var current: Bool
  public var fromCatalogId: String?
  public var toCatalogId: String
  public var fromPayloadRevision: String?
  public var toPayloadRevision: String
  /// Nil only when current.
  public var upgradeClass: UpgradeClass?
  public var recordedIncusPackage: String?
  public var recordedIncusPackageSource: String?
  public var targetIncusPackage: String?
  public var storage: UpgradeStorageIdentity?
  /// `none`, `clone` or `full`: how the data disk is copied.
  public var dataCopy: String
  /// Why it is copied: `incus_package`, `exos_state` or `exos_state_unknown`. Nil without a copy.
  public var dataCopyReasons: [String]?
  /// Free space the upgrade needs before it stops the runtime.
  public var requiredFreeBytes: UInt64
  public var availableBytes: UInt64
  /// What keeping the backup can cost once the guest has rewritten the whole data disk.
  public var backupWorstCaseBytes: UInt64

  static let noCopy = "none"
  static let cloneCopy = "clone"
  static let fullCopy = "full"
  static let incusReason = "incus_package"
  static let exosReason = "exos_state"
  static let exosUnknownReason = "exos_state_unknown"
}

/// What the last storage line in serial.log says about the pool.
enum SerialStorageMarker: Equatable {
  case zfs(guid: String)
  case ext4
}

enum UpgradePlanner {
  /// Read-only: evaluates the installed appliance against the state and writes nothing. Every
  /// refusal is a thrown error that names its reason.
  static func plan(
    paths: RuntimePaths, catalog: ApplianceCatalogEntry, payloadRevision: String,
    volume: any UpgradeVolume
  ) throws -> UpgradePlan {
    let recorded = try recordedState(paths: paths, catalog: catalog)
    let fromCatalog = recorded.catalogId
    let fromPayload = recorded.payloadRevision
    let recordedPackage = recorded.incusPackage
    let recordedSource = recorded.incusPackageSource
    let target = catalog.qualifiedPackages["incus"]
    var plan = UpgradePlan(
      current: fromCatalog == catalog.id && fromPayload == payloadRevision,
      fromCatalogId: fromCatalog, toCatalogId: catalog.id, fromPayloadRevision: fromPayload,
      toPayloadRevision: payloadRevision, recordedIncusPackage: recordedPackage,
      recordedIncusPackageSource: recordedSource, targetIncusPackage: target,
      dataCopy: UpgradePlan.noCopy, requiredFreeBytes: 0,
      availableBytes: try volume.availableBytes(at: paths.directory), backupWorstCaseBytes: 0)
    if plan.current { return plan }
    plan.storage = try identity(paths: paths)
    let reasons = [
      try classify(recorded: recordedPackage, target: target) == .migrating
        ? UpgradePlan.incusReason : nil,
      try stateReason(
        recorded: GuestRecordStore.stateRecord(paths: paths), target: catalog.exosStateVersions),
    ].compactMap(\.self)
    let upgradeClass = reasons.isEmpty ? UpgradeClass.reversible : .migrating
    plan.upgradeClass = upgradeClass
    plan.dataCopyReasons = reasons.isEmpty ? nil : reasons
    let root = GuestImageManager.rootBytes(imageBytes: UInt64(max(catalog.rawBytes, 0)))
    plan.requiredFreeBytes = root
    if upgradeClass == .migrating {
      let allocated = try volume.allocatedBytes(of: paths.dataDisk)
      plan.backupWorstCaseBytes = allocated
      if try volume.supportsCloning(at: paths.directory) {
        plan.dataCopy = UpgradePlan.cloneCopy
      } else {
        plan.dataCopy = UpgradePlan.fullCopy
        plan.requiredFreeBytes = root + allocated
      }
    }
    guard plan.availableBytes > plan.requiredFreeBytes else {
      throw RuntimeError(
        .conflict,
        "Upgrade needs more than \(plan.requiredFreeBytes) bytes free on the state volume (\(plan.dataCopy == UpgradePlan.fullCopy ? "the volume cannot clone the data disk, so it would be copied in full" : "a fully allocated new root")); \(plan.availableBytes) are available. Nothing was changed."
      )
    }
    return plan
  }

  struct RecordedState: Equatable {
    var catalogId: String?
    var payloadRevision: String?
    var incusPackage: String?
    var incusPackageSource: String?
    /// The versions of the exOS state in the image of the root.
    var exosStateVersions: [String: Int]?
  }

  /// The state's appliance, payload and Incus package as recorded: the daemon's guest record,
  /// then the creation journal, then the catalog fallback for the package (decision 3).
  static func recordedState(paths: RuntimePaths, catalog: ApplianceCatalogEntry) throws
    -> RecordedState
  {
    let record = try GuestRecordStore.loadGuest(paths: paths)
    let journal = try BootstrapStore.loadJournal(paths.directory)
    // A guest that predates identity reporting has a record without these fields: unknown.
    let catalogId = record?.applianceId ?? journal?.catalogID
    // The journal names the creation payload only while no guest has been recorded.
    var state = RecordedState(
      catalogId: catalogId,
      payloadRevision: record == nil ? journal?.payloadRevision : record?.payloadRevision)
    if let package = record?.incusPackage {
      state.incusPackage = package
      state.incusPackageSource = record?.incusPackageSource
    } else if let package = GuestRecordStore.catalogPackage(catalogID: catalogId, catalog: catalog)
    {
      state.incusPackage = package
      state.incusPackageSource = GuestRecord.catalogSource
    }
    let manifest = (try? StateStore(paths: paths).load())?.applianceManifestPath
    state.exosStateVersions =
      record?.exosStateVersions
      ?? ExosStateVersions.ofAppliance(catalogId, catalog: catalog, manifestPath: manifest)
    return state
  }

  /// Decision 4: exact equality is reversible; newer or unknown is migrating; older or an
  /// undeterminable direction is refused.
  static func classify(recorded: String?, target: String?) throws -> UpgradeClass {
    guard let target, let targetVersion = IncusPackageVersion(target) else {
      throw RuntimeError(
        .conflict,
        "The installed appliance's Incus package \(target ?? "is unrecorded"), so the upgrade direction cannot be determined. Nothing was changed."
      )
    }
    guard let recorded else { return .migrating }
    if recorded == target { return .reversible }
    guard let recordedVersion = IncusPackageVersion(recorded) else {
      throw RuntimeError(
        .conflict,
        "This state recorded Incus package \(recorded), which cannot be compared with \(target), so the upgrade direction cannot be determined. Nothing was changed."
      )
    }
    let direction = recordedVersion.compare(to: targetVersion)
    if direction == .orderedSame {
      throw RuntimeError(
        .conflict,
        "This state recorded Incus package \(recorded), which is not exactly \(target), so the upgrade direction cannot be determined. Nothing was changed."
      )
    }
    guard direction == .orderedAscending else {
      throw RuntimeError(
        .conflict,
        "This state last ran Incus package \(recorded), newer than \(target) in the installed Macus appliance. Incus is never downgraded: install a Macus whose appliance carries Incus \(recorded) or newer. Nothing was changed."
      )
    }
    return .migrating
  }

  /// Why the exOS state needs a copy of the data disk, or nil if it needs none. A version lower
  /// than that of the data disk is refused. A name that only one side has changes nothing.
  static func stateReason(recorded: ExosStateRecord, target: [String: Int]?) throws -> String? {
    guard case .known(let versions) = recorded else { return UpgradePlan.exosUnknownReason }
    let target = target ?? [:]
    let changed = target.filter { versions[$0.key] != nil && versions[$0.key] != $0.value }
    if let (name, version) = changed.sorted(by: { $0.key < $1.key })
      .first(where: { $0.value < versions[$0.key]! })
    {
      throw RuntimeError(
        .conflict,
        "The data disk has state of \(ExosStateVersions.label(name)) at version \(versions[name]!), newer than version \(version) in the installed Macus appliance. This state is never downgraded: install a Macus whose appliance has version \(versions[name]!) or newer. Nothing was changed."
      )
    }
    return changed.isEmpty ? nil : UpgradePlan.exosReason
  }

  /// Decision 2: the daemon's record, then the last storage marker in serial.log. Nothing is
  /// guessed, and a legacy ext4 state is refused. A damaged record counts as a missing one.
  static func identity(paths: RuntimePaths) throws -> UpgradeStorageIdentity {
    if let record = try GuestRecordStore.usableStorageIdentity(paths: paths) {
      guard record.layout == StorageAdoption.supportedLayout else {
        throw RuntimeError(
          .conflict,
          "This state's pool uses layout \(record.layout), which upgrade does not support. Nothing was changed."
        )
      }
      return UpgradeStorageIdentity(
        poolGuid: record.poolGuid, layout: record.layout, source: record.source)
    }
    switch try lastStorageMarker(paths.serialLog) {
    case .zfs(let guid):
      // Storage prints the ready marker only after checking the zfs-v1 layout.
      return UpgradeStorageIdentity(
        poolGuid: guid, layout: StorageAdoption.supportedLayout, source: "serial")
    case .ext4:
      throw RuntimeError(
        .conflict,
        "This state uses legacy ext4 storage, which upgrade does not convert. Nothing was changed."
      )
    case nil:
      throw RuntimeError(
        .conflict,
        "This state has no recorded pool identity and serial.log has no storage ready marker, so the pool to keep cannot be named. Nothing was changed."
      )
    }
  }

  static let zfsReadyMarker = "TAMA_STORAGE_ZFS_READY "
  static let ext4ReadyMarker = "TAMA_STORAGE_EXT4_READY"

  /// The last storage ready marker in serial.log, read in bounded chunks. Guest-written
  /// text: the GUID must be digits, and it only selects a pool for the guest to verify.
  static func lastStorageMarker(_ url: URL) throws -> SerialStorageMarker? {
    var info = stat()
    if lstat(url.path, &info) != 0 { return nil }
    try requireOwnedRegular(url)
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var last: SerialStorageMarker?
    var carry = Data()
    func scan(_ line: Data) {
      guard let text = String(data: line, encoding: .utf8) else { return }
      if let range = text.range(of: zfsReadyMarker, options: .backwards) {
        let guid = text[range.upperBound...].prefix { ("0"..."9").contains($0) }
        let rest = text[range.upperBound...].dropFirst(guid.count)
        if (1...20).contains(guid.count), rest.first.map({ $0 == " " || $0 == "\r" }) ?? true {
          last = .zfs(guid: String(guid))
        }
      } else if text.contains(ext4ReadyMarker) {
        last = .ext4
      }
    }
    while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      carry.append(chunk)
      while let newline = carry.firstIndex(of: 0x0A) {
        scan(carry[carry.startIndex..<newline])
        carry.removeSubrange(carry.startIndex...newline)
      }
      // A line longer than the console would ever print is dropped, not buffered.
      if carry.count > 64 * 1024 { carry.removeAll() }
    }
    if !carry.isEmpty { scan(carry) }
    return last
  }
}

public struct UpgradeResult: Codable, Sendable {
  public var schemaVersion = 1
  public var backupId: String
  public var upgradeClass: UpgradeClass
  public var fromCatalogId: String?
  public var toCatalogId: String
  public var poolGuid: String
  public var dataCopy: String
  public var inventory: UpgradeInventoryOutcome
  public var status: RuntimeStatus
}
