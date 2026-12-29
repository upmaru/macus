import Darwin
import Foundation

/// Guest contract versions this host can serve. A guest reports its contract in health; the
/// value is raised only when a host can no longer serve an older guest. 1 covers the
/// flow-controlled relay. A guest that answers health without the flow relay is recorded as
/// contract 0, so the next start can refuse it before booting.
public enum GuestContract {
  public static let minimum = 1
  static let preFlowRelay = 0
}

/// What the daemon last observed from a ready guest of this state. The daemon is its only
/// writer; it lives beside the disks so a backup carries it. A nil field is unknown.
struct GuestRecord: Codable, Sendable, Equatable {
  var schemaVersion: Int = 1
  var guestContract: Int?
  var payloadRevision: String?
  var applianceId: String?
  /// The full installed Incus package with its release suffix, never `server_version`.
  var incusPackage: String?
  /// `health` when the guest reported it, `catalog` when it came from a known prebuilt entry.
  var incusPackageSource: String?
  /// The Macus package that made the observation, when the build records one.
  var lastReadyPackage: String?
  /// The versions of the exOS state that the image of this root has. Nil for an image without
  /// such state, and empty if it has a list that cannot be read.
  var exosStateVersions: [String: Int]? = nil

  static let healthSource = "health"
  static let catalogSource = "catalog"
}

/// The ZFS pool this state owns, taken from a ready guest, so ownership survives replacement
/// of the root disk.
struct StorageIdentityRecord: Codable, Sendable, Equatable {
  var schemaVersion: Int = 1
  var backend: String
  var poolGuid: String
  var layout: String
  var source: String
  /// The versions of the exOS state that may have changed this data disk. They are written
  /// before exOS can start, so they can be too high and never too low. Nil while no image that
  /// keeps such state has had a seed.
  var stateVersions: [String: Int]? = nil
  /// True after the record was lost or damaged, until the guest has reported the record of the
  /// pool. `stateVersions` is then incomplete.
  var stateVersionsUnknown: Bool? = nil

  var stateRecord: ExosStateRecord {
    stateVersionsUnknown == true ? .unknown : .known(stateVersions ?? [:])
  }

  static let healthSource = "health"
  /// Written by a rollback from the pool its backup recorded.
  static let backupSource = "backup"
}

enum StorageIdentityOutcome: Sendable, Equatable {
  /// The guest reported no ready ZFS identity; the record, if any, is unchanged.
  case notApplicable
  case written
  case unchanged
  /// An existing record names a different pool. It is never replaced.
  case conflict(recorded: String, reported: String)
}

enum GuestRecordStore {
  static func loadGuest(paths: RuntimePaths) throws -> GuestRecord? {
    guard let data = try read(paths.guestRecord) else { return nil }
    let value = try JSON.decoder().decode(GuestRecord.self, from: data)
    guard value.schemaVersion == 1 else {
      throw RuntimeError(.invalidConfiguration, "Unsupported guest record schema")
    }
    return value
  }

  static func loadStorageIdentity(paths: RuntimePaths) throws -> StorageIdentityRecord? {
    try storageIdentity(at: paths.storageIdentity)
  }

  static func storageIdentity(at file: URL) throws -> StorageIdentityRecord? {
    guard let data = try read(file) else { return nil }
    let value = try JSON.decoder().decode(StorageIdentityRecord.self, from: data)
    guard value.schemaVersion == 1, value.backend == "zfs", !value.poolGuid.isEmpty,
      value.stateVersions.map(ExosStateVersions.areValid) ?? true
    else {
      throw RuntimeError(.invalidConfiguration, "Unsupported storage identity record")
    }
    return value
  }

  /// The record to continue from, or nil if it was lost or is damaged. A file that this Macus
  /// must not replace is an error: a link, one that cannot be read, or one of a later schema.
  static func usableStorageIdentity(paths: RuntimePaths) throws -> StorageIdentityRecord? {
    struct Schema: Decodable { let schemaVersion: Int }
    guard let data = try read(paths.storageIdentity) else { return nil }
    if let schema = try? JSON.decoder().decode(Schema.self, from: data), schema.schemaVersion > 1 {
      throw RuntimeError(.invalidConfiguration, "The storage identity is from a later Macus")
    }
    return try? loadStorageIdentity(paths: paths)
  }

  /// The pool that a damaged record still names. The damage of another field is no reason to
  /// take a different pool for the one of this state.
  private static func damagedRecordPool(paths: RuntimePaths) throws -> String? {
    struct Pool: Decodable { let poolGuid: String }
    guard let data = try read(paths.storageIdentity),
      let pool = try? JSON.decoder().decode(Pool.self, from: data), !pool.poolGuid.isEmpty
    else { return nil }
    return pool.poolGuid
  }

  /// The state versions of the current data disk. A record that is missing counts as never
  /// written only for a new disk; otherwise it was lost.
  static func stateRecord(paths: RuntimePaths) -> ExosStateRecord {
    do {
      if let record = try usableStorageIdentity(paths: paths) { return record.stateRecord }
      return try neverRecorded(paths: paths) ? .known([:]) : .unknown
    } catch {
      return .unknown
    }
  }

  private static func neverRecorded(paths: RuntimePaths) throws -> Bool {
    try FileIdentity.of(paths.storageIdentity) == nil && FileIdentity.of(paths.newDataDisk) != nil
  }

  /// The record for a ready guest's health. Every field reflects this health, so a restored
  /// backup or an older guest cannot leave a stale value, with one exception: a package the
  /// same appliance reported earlier is kept while its guest has not yet reported it again.
  static func observe(
    _ health: GuestHealth, previous: GuestRecord?, catalogPackage: String?,
    macusPackage: String?
  ) -> GuestRecord {
    var record = GuestRecord(
      guestContract: health.guestContract
        ?? (health.servesFlowRelay ? nil : GuestContract.preFlowRelay),
      payloadRevision: health.payloadRevision, applianceId: health.applianceId,
      lastReadyPackage: macusPackage,
      exosStateVersions: health.exos?.imageVersions)
    if let package = health.incusPackage {
      record.incusPackage = package
      record.incusPackageSource = GuestRecord.healthSource
    } else if let previous, previous.incusPackageSource == GuestRecord.healthSource,
      let appliance = health.applianceId, previous.applianceId == appliance
    {
      record.incusPackage = previous.incusPackage
      record.incusPackageSource = previous.incusPackageSource
    } else if let catalogPackage {
      record.incusPackage = catalogPackage
      record.incusPackageSource = GuestRecord.catalogSource
    }
    return record
  }

  /// The pinned Incus package of the state's catalog entry, only when the installed package
  /// knows that entry and it is a prebuilt appliance verified against its package manifest
  /// at first boot. Anything else is unknown.
  static func catalogPackage(catalogID: String?, catalog: ApplianceCatalogEntry) -> String? {
    guard let catalogID, catalogID == catalog.id, catalog.prebuiltIdentity != nil else {
      return nil
    }
    return catalog.qualifiedPackages["incus"]
  }

  static func saveGuest(_ record: GuestRecord, paths: RuntimePaths) throws {
    try write(JSON.encoder().encode(record), to: paths.guestRecord)
  }

  /// Records a ready guest's ZFS identity and the state versions its pool reports, and refuses
  /// to replace a record naming another pool.
  static func recordStorage(_ health: GuestHealth, paths: RuntimePaths) throws
    -> StorageIdentityOutcome
  {
    guard let storage = health.storage, storage.backend == "zfs", storage.phase == "ready",
      let guid = storage.poolGuid, let layout = storage.layout
    else { return .notApplicable }
    let existing = try usableStorageIdentity(paths: paths)
    if let recorded = try existing?.poolGuid ?? damagedRecordPool(paths: paths), recorded != guid {
      return .conflict(recorded: recorded, reported: guid)
    }
    var record = StorageIdentityRecord(
      backend: "zfs", poolGuid: guid, layout: layout, source: StorageIdentityRecord.healthSource,
      stateVersions: existing?.stateVersions, stateVersionsUnknown: existing?.stateVersionsUnknown)
    if existing == nil {
      record.stateVersionsUnknown = try neverRecorded(paths: paths) ? nil : true
    }
    if let pool = health.exos?.stateVersions {
      record.stateVersions = ExosStateVersions.raised(record.stateVersions, to: pool)
      record.stateVersionsUnknown = nil
    }
    if record != existing { try saveStorage(record, paths: paths) }
    if try FileIdentity.of(paths.newDataDisk) != nil {
      try FileManager.default.removeItem(at: paths.newDataDisk)
      try PrivateFile.sync(paths.runtimeDirectory)
    }
    return record == existing ? .unchanged : .written
  }

  /// Raises the record to the versions of the running image. It returns only when the record is
  /// on disk, so the caller may then let exOS change its state.
  static func raiseStateVersions(
    to image: [String: Int], health: GuestHealth, paths: RuntimePaths
  ) throws {
    switch try recordStorage(health, paths: paths) {
    case .notApplicable:
      throw RuntimeError(.unavailable, "The guest reports no ZFS pool")
    case .conflict:
      throw RuntimeError(.conflict, "The guest reports another pool than this state records")
    case .written, .unchanged: break
    }
    guard var record = try loadStorageIdentity(paths: paths) else {
      throw RuntimeError(.io, "The storage identity is missing")
    }
    let raised = ExosStateVersions.raised(record.stateVersions, to: image)
    if raised != record.stateVersions {
      record.stateVersions = raised
      try saveStorage(record, paths: paths)
    } else {
      // An earlier write can have failed after its rename.
      try PrivateFile.sync(paths.runtimeDirectory)
    }
  }

  private static func saveStorage(_ record: StorageIdentityRecord, paths: RuntimePaths) throws {
    try PrivateFile.write(
      JSON.encoder().encode(record), to: paths.storageIdentity, syncDirectory: true)
  }

  private static func read(_ file: URL) throws -> Data? {
    var info = stat()
    if lstat(file.path, &info) != 0 {
      guard errno == ENOENT else {
        throw RuntimeError(.io, "Cannot inspect \(file.lastPathComponent)")
      }
      return nil
    }
    try requireOwnedRegular(file)
    return try Data(contentsOf: file)
  }

  private static func write(_ data: Data, to file: URL) throws {
    try PrivateFile.write(data, to: file)
  }
}
