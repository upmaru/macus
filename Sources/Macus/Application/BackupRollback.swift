import Darwin
import Foundation

extension BackupCatalog {
  /// One `backups/<id>/` directory as rollback, the listing and prune see it.
  struct Entry: Sendable, Equatable {
    let id: String
    /// Nil for a rolled-back or interrupted upgrade, which only holds diagnostics.
    let record: UpgradeBackupRecord?
    let hasRoot: Bool
    let hasConfig: Bool
    /// Recorded and still present: a later rollback may have moved it back into `runtime/`.
    let hasDataCopy: Bool
    /// The versions of the exOS state in its data disk copy.
    let stateRecord: ExosStateRecord
    let allocatedBytes: UInt64

    var status: String {
      guard record != nil else { return BackupSummary.incomplete }
      return hasRoot && hasConfig ? BackupSummary.available : BackupSummary.restored
    }
  }
}

/// What an explicit rollback does with `data.raw` (decision 5, explicit rollback).
enum RestoreData: String, Codable, Sendable {
  /// Case 1: the root's package and exOS state versions fit the current data; the disk stays.
  case kept
  /// Case 2: the backup's own data copy, at its root's package.
  case own
  /// Case 3: the earliest later backup's data copy recorded at the root's package, with exOS
  /// state versions that fit the root.
  case later
}

/// What a root has to match to run against a data disk.
struct DataDiskRecord: Sendable, Equatable {
  var incusPackage: String?
  /// The pool on the disk, when it is known.
  var poolGuid: String?
  var state: ExosStateRecord
}

struct RestoreDecision: Equatable, Sendable {
  var data: RestoreData
  /// The backup whose data copy is restored; nil when the data disk stays.
  var dataFrom: String?
}

public struct BackupSummary: Codable, Sendable, Equatable {
  public var id: String
  /// `available`, `restored` (its root was put back by a rollback) or `incomplete` (a
  /// rolled-back or interrupted upgrade, kept for diagnosis).
  public var status: String
  public var operation: String?
  public var createdAt: String?
  public var upgradeClass: UpgradeClass?
  public var fromCatalogId: String?
  public var toCatalogId: String?
  public var rootIncusPackage: String?
  public var rootIncusPackageSource: String?
  /// Whether the backup still holds its data disk copy.
  public var dataCopy: Bool
  /// Blocks allocated to the backup's files. A clone shares blocks with the disk it was
  /// taken from, so this is the most removing the backup can free.
  public var allocatedBytes: UInt64
  /// Whether rollback to this backup can run now, under the pairing rules.
  public var restorable: Bool
  /// `kept`, `own` or `later`: what rollback would do with the data disk.
  public var restoreData: String?
  public var dataFrom: String?
  /// When rollback restores a data copy: that copy's time. Everything written since is lost,
  /// so rollback requires the discard confirmation.
  public var discardsDataSince: String?
  public var refusal: String?
  /// Backups that would stop being restorable if this one were pruned.
  public var pruneBreaks: [String]

  static let available = "available"
  static let restored = "restored"
  static let incomplete = "incomplete"
}

public struct BackupRollbackResult: Codable, Sendable {
  public var schemaVersion = 1
  public var restoredBackupId: String
  /// The backup now holding the state the rollback replaced.
  public var safetyBackupId: String
  public var restoreData: String
  public var dataFrom: String?
  public var dataCopyCreatedAt: String?
  public var rootIncusPackage: String?
  public var status: RuntimeStatus
}

public struct BackupPruneResult: Codable, Sendable, Equatable {
  public var schemaVersion = 1
  public var removed: String
  public var allocatedBytes: UInt64
  public var noLongerRestorable: [String]
}

enum BackupCatalog {
  static let dataName = "data.raw"

  /// Every backup directory with a valid ID, oldest first. Other entries are ignored.
  static func load(paths: RuntimePaths) throws -> [Entry] {
    guard try PrivateFile.isOwnedDirectory(paths.backupsDirectory) else { return [] }
    let names = try FileManager.default.contentsOfDirectory(atPath: paths.backupsDirectory.path)
    return try names.filter(UpgradeID.isValid).sorted().compactMap { id in
      try PrivateFile.isOwnedDirectory(paths.backup(id)) ? try entry(id, paths: paths) : nil
    }
  }

  static func entry(_ id: String, paths: RuntimePaths) throws -> Entry {
    let directory = paths.backup(id)
    let recordURL = directory.appendingPathComponent(UpgradeJournal.backupRecordName)
    var record: UpgradeBackupRecord?
    if try FileIdentity.of(recordURL) != nil {
      record = try? JSON.decoder().decode(
        UpgradeBackupRecord.self, from: Data(contentsOf: recordURL))
      if record?.id != id { record = nil }
    }
    let dataPresent = try FileIdentity.of(directory.appendingPathComponent(dataName)) != nil
    let hasData = record?.dataCopy == true && dataPresent
    return Entry(
      id: id, record: record,
      hasRoot: try FileIdentity.of(directory.appendingPathComponent("root.raw")) != nil,
      hasConfig: try FileIdentity.of(directory.appendingPathComponent("config.json")) != nil,
      hasDataCopy: hasData, stateRecord: stateRecord(directory, poolGuid: record?.poolGuid),
      allocatedBytes: allocated(directory))
  }

  /// The storage identity saved with a backup. It was copied after the root stopped, so it
  /// belongs to the backup's data copy.
  static func savedIdentity(_ directory: URL, poolGuid: String?) -> StorageIdentityRecord? {
    let file = directory.appendingPathComponent(UpgradeJournal.storageIdentityName)
    guard let record = try? GuestRecordStore.storageIdentity(at: file) else { return nil }
    if let poolGuid, !poolGuid.isEmpty, record.poolGuid != poolGuid { return nil }
    return record
  }

  private static func stateRecord(_ directory: URL, poolGuid: String?) -> ExosStateRecord {
    savedIdentity(directory, poolGuid: poolGuid)?.stateRecord ?? .unknown
  }

  private static func allocated(_ directory: URL) -> UInt64 {
    var total: UInt64 = 0
    guard
      let walker = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: nil, options: [])
    else { return 0 }
    for case let url as URL in walker {
      var info = stat()
      if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
        total += UInt64(info.st_blocks) * 512
      }
    }
    return total
  }

  static func currentData(paths: RuntimePaths, catalog: ApplianceCatalogEntry) throws
    -> DataDiskRecord
  {
    DataDiskRecord(
      incusPackage: try UpgradePlanner.recordedState(paths: paths, catalog: catalog).incusPackage,
      poolGuid: (try? UpgradePlanner.identity(paths: paths))?.poolGuid,
      state: GuestRecordStore.stateRecord(paths: paths))
  }

  /// The pairing rules: a restored root never boots against data at another Incus package, a
  /// pool other than the one it owns, or exOS state of another version. A backup's own copy
  /// was made after its root stopped, so it always fits.
  static func decide(_ entry: Entry, all: [Entry], current: DataDiskRecord) -> Result<
    RestoreDecision, RuntimeError
  > {
    guard let record = entry.record, entry.hasRoot, entry.hasConfig else {
      let reason =
        entry.record == nil
        ? "is an incomplete upgrade kept for diagnosis" : "no longer holds its root disk"
      return .failure(
        RuntimeError(.conflict, "Backup \(entry.id) \(reason); it cannot be restored."))
    }
    let package = record.rootIncusPackage
    // The root imports only the pool it owns; an empty GUID matches nothing.
    let pool = record.poolGuid.isEmpty ? nil : record.poolGuid
    let image = record.rootExosStateVersions
    let fitsWithoutState =
      package != nil && package == current.incusPackage && pool != nil && pool == current.poolGuid
    if fitsWithoutState, current.state.fits(image) {
      return .success(RestoreDecision(data: .kept))
    }
    if entry.hasDataCopy {
      return .success(RestoreDecision(data: .own, dataFrom: entry.id))
    }
    let later = all.filter {
      $0.id > entry.id && $0.hasDataCopy && package != nil && $0.record?.rootIncusPackage == package
        && pool != nil && $0.record?.poolGuid == pool
    }
    if let fitting = later.first(where: { $0.stateRecord.fits(image) }) {
      return .success(RestoreDecision(data: .later, dataFrom: fitting.id))
    }
    if fitsWithoutState || !later.isEmpty {
      return .failure(
        RuntimeError(
          .conflict,
          "Backup \(entry.id) holds a root with its own versions of the exOS state, but \(misfit(image, fitsWithoutState ? current.state : nil)) and no data disk copy that is known to match remains. Restoring the root would run exOS on state of another version. Nothing was changed."
        ))
    }
    if let package, package == current.incusPackage {
      return .failure(
        RuntimeError(
          .conflict,
          "Backup \(entry.id) holds a root that owns \(pool.map { "pool \($0)" } ?? "an unrecorded pool"), but the data disk holds \(current.poolGuid.map { "pool \($0)" } ?? "an unrecorded pool") and no data disk copy of the root's pool remains. Restoring the root would boot it against a pool it refuses. Nothing was changed."
        ))
    }
    guard let package else {
      return .failure(
        RuntimeError(
          .conflict,
          "Backup \(entry.id) holds a root whose Incus package is unknown and no data disk copy of its own, so no data disk is known to match it. Nothing was changed."
        ))
    }
    return .failure(
      RuntimeError(
        .conflict,
        "Backup \(entry.id) holds a root that ran Incus package \(package), but the data disk is now at \(current.incusPackage ?? "an unknown package") and no data disk copy at \(package) remains. Restoring the root alone would boot it against a different Incus database. Nothing was changed."
      ))
  }

  /// Why the data disk in place cannot be used, in the words of a refusal. Nil stands for a
  /// disk that another rule already excludes.
  private static func misfit(_ image: [String: Int]?, _ state: ExosStateRecord?) -> String {
    guard let state else { return "the data disk does not fit it" }
    guard case .known(let recorded) = state, let image,
      let (name, version) = image.sorted(by: { $0.key < $1.key })
        .first(where: { recorded[$0.key] != nil && recorded[$0.key] != $0.value })
    else { return "it is not known whether they fit the data disk" }
    return
      "\(ExosStateVersions.label(name)) is at version \(version) in the root and at version \(recorded[name]!) on the data disk"
  }

  static func summaries(paths: RuntimePaths, current: DataDiskRecord) throws -> [BackupSummary] {
    let all = try load(paths: paths)
    return all.map { entry in
      let decision = decide(entry, all: all, current: current)
      let record = entry.record
      var summary = BackupSummary(
        id: entry.id, status: entry.status,
        operation: record?.operation
          ?? record.map { _ in
            UpgradeBackupRecord.upgradeOperation
          }, createdAt: record?.createdAt, upgradeClass: record?.upgradeClass,
        fromCatalogId: record?.fromCatalogId, toCatalogId: record?.toCatalogId,
        rootIncusPackage: record?.rootIncusPackage,
        rootIncusPackageSource: record?.rootIncusPackageSource, dataCopy: entry.hasDataCopy,
        allocatedBytes: entry.allocatedBytes, restorable: false,
        pruneBreaks: breaks(pruning: entry.id, all: all, current: current))
      switch decision {
      case .success(let value):
        summary.restorable = true
        summary.restoreData = value.data.rawValue
        summary.dataFrom = value.dataFrom
        summary.discardsDataSince = value.dataFrom.flatMap { id in
          all.first { $0.id == id }?.record?.dataTakenAt
        }
      case .failure(let error):
        summary.refusal = entry.status == BackupSummary.available ? error.message : nil
      }
      return summary
    }
  }

  /// Backups restorable now that would not be once `id` is removed.
  static func breaks(pruning id: String, all: [Entry], current: DataDiskRecord) -> [String] {
    let remaining = all.filter { $0.id != id }
    return remaining.filter { entry in
      guard case .success = decide(entry, all: all, current: current),
        case .failure = decide(entry, all: remaining, current: current)
      else { return false }
      return true
    }.map(\.id)
  }
}

// MARK: Explicit rollback

/// One rename, by the identity of the file it moves. Paths are relative to the state
/// directory and validated before use.
struct StateMove: Codable, Sendable, Equatable {
  var from: String
  var to: String
  var identity: FileIdentity
}

extension RollbackJournal {
  enum Step: String, Codable, Sendable, Comparable {
    case journaled
    case backupCreated = "backup_created"
    case moving
    case moved
    case recordsRestored = "records_restored"
    /// The undo put every file and record back; only removing the new backup remains.
    case undone

    private var order: Int {
      switch self {
      case .journaled: 0
      case .backupCreated: 1
      case .moving: 2
      case .moved: 3
      case .recordsRestored: 4
      case .undone: 5
      }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
  }
}

extension RollbackJournal {
  /// `STATE/rollback.pending`. An interrupted rollback is undone at daemon start: every move is
  /// reversed by identity and the records the rollback replaced are restored.
  struct Intent: Codable, Sendable, Equatable {
    var schemaVersion = 1
    /// The new backup that receives the state being replaced.
    var id: String
    /// The backup being restored.
    var source: String
    var restoreData: RestoreData
    var dataFrom: String?
    var step: Step
    var moves: [StateMove]
    /// Written to `backups/<id>/backup.json` when the rollback commits.
    var record: UpgradeBackupRecord
  }
}

/// A rollback checked against the state before anything stops.
struct PreparedRollback: Sendable {
  let entry: BackupCatalog.Entry
  let decision: RestoreDecision
  let configuration: RuntimeConfiguration
  let current: UpgradePlanner.RecordedState
  let currentPool: String?
  let dataCopyCreatedAt: String?
}

enum BackupRollback {
  /// Selects the named backup, or the latest available one, and applies the pairing rules.
  /// Read-only: every refusal leaves the state unchanged.
  static func prepare(
    paths: RuntimePaths, catalog: ApplianceCatalogEntry, id: String?, discardData: Bool
  ) throws -> PreparedRollback {
    if let id { try UpgradeID.validate(id) }
    let all = try BackupCatalog.load(paths: paths)
    let selected: BackupCatalog.Entry
    if let id {
      guard let entry = all.first(where: { $0.id == id }) else {
        throw RuntimeError(.notFound, "No backup \(id)")
      }
      selected = entry
    } else {
      guard let latest = all.last(where: { $0.status == BackupSummary.available }) else {
        throw RuntimeError(.notFound, "No backup can be restored")
      }
      selected = latest
    }
    let current = try UpgradePlanner.recordedState(paths: paths, catalog: catalog)
    let data = try BackupCatalog.currentData(paths: paths, catalog: catalog)
    let decision = try BackupCatalog.decide(selected, all: all, current: data).get()
    let copyTime = decision.dataFrom.flatMap { source in
      all.first { $0.id == source }?.record?.dataTakenAt
    }
    if decision.data != .kept, !discardData {
      // A later backup's copy is named; the selected backup's own is not named twice.
      let origin = decision.dataFrom.flatMap { $0 == selected.id ? nil : " from backup \($0)" }
      throw RuntimeError(
        .conflict,
        "Rolling back to backup \(selected.id) restores the data disk copy\(origin ?? "") taken at \(copyTime ?? "an unrecorded time"); everything written to the data disk since then is discarded. Confirm with --discard-data-since-upgrade. Nothing was changed."
      )
    }
    let directory = paths.backup(selected.id)
    try requireOwnedRegular(directory.appendingPathComponent("root.raw"))
    let configURL = directory.appendingPathComponent("config.json")
    try requireOwnedRegular(configURL)
    let configuration = try JSON.decoder().decode(
      RuntimeConfiguration.self, from: Data(contentsOf: configURL))
    try configuration.validate()
    if let source = decision.dataFrom {
      try requireOwnedRegular(paths.backup(source).appendingPathComponent(BackupCatalog.dataName))
    }
    return PreparedRollback(
      entry: selected, decision: decision, configuration: configuration, current: current,
      currentPool: data.poolGuid, dataCopyCreatedAt: copyTime)
  }

  /// The journal for a prepared rollback, with the identities of the files as they are now.
  /// Called after the runtime stopped.
  static func intent(
    _ prepared: PreparedRollback, paths: RuntimePaths, macusPackage: String?, now: Date = Date()
  ) throws -> RollbackJournal.Intent {
    let id = UpgradeID.next(paths: paths, now: now)
    let source = "backups/\(prepared.entry.id)"
    let target = "backups/\(id)"
    var moves: [StateMove] = []
    for name in UpgradeJournal.disks {
      if let identity = try FileIdentity.of(paths.runtimeDirectory.appendingPathComponent(name)) {
        moves.append(
          StateMove(from: "runtime/\(name)", to: "\(target)/\(name)", identity: identity))
      } else if name == "root.raw" {
        throw RuntimeError(.io, "Missing runtime/root.raw")
      }
      if let identity = try FileIdentity.of(
        paths.backup(prepared.entry.id).appendingPathComponent(name))
      {
        moves.append(
          StateMove(from: "\(source)/\(name)", to: "runtime/\(name)", identity: identity))
      }
    }
    if let dataFrom = prepared.decision.dataFrom {
      let data = BackupCatalog.dataName
      guard let current = try FileIdentity.of(paths.dataDisk),
        let copy = try FileIdentity.of(paths.backup(dataFrom).appendingPathComponent(data))
      else { throw RuntimeError(.io, "A data disk to exchange is missing") }
      moves.append(StateMove(from: "runtime/\(data)", to: "\(target)/\(data)", identity: current))
      moves.append(
        StateMove(from: "backups/\(dataFrom)/\(data)", to: "runtime/\(data)", identity: copy))
    }
    let replacesData = prepared.decision.dataFrom != nil
    let createdAt = ISO8601DateFormatter().string(from: now)
    // The replaced state's pool is the current one; the restored root's matches it unless
    // its data disk copy is restored with it.
    let record = UpgradeBackupRecord(
      id: id, createdAt: createdAt,
      upgradeClass: replacesData ? .migrating : .reversible,
      fromCatalogId: prepared.current.catalogId, toCatalogId: prepared.entry.record?.fromCatalogId,
      rootIncusPackage: prepared.current.incusPackage,
      rootIncusPackageSource: prepared.current.incusPackageSource, dataCopy: replacesData,
      poolGuid: prepared.currentPool ?? "", macusPackage: macusPackage,
      operation: UpgradeBackupRecord.rollbackOperation, restoredFrom: prepared.entry.id,
      dataFrom: prepared.decision.dataFrom, dataCopiedAt: replacesData ? createdAt : nil,
      rootExosStateVersions: prepared.current.exosStateVersions)
    return RollbackJournal.Intent(
      id: id, source: prepared.entry.id, restoreData: prepared.decision.data,
      dataFrom: prepared.decision.dataFrom, step: .journaled, moves: moves, record: record)
  }
}

enum RollbackJournal {
  static func load(paths: RuntimePaths) throws -> Intent? {
    var info = stat()
    if lstat(paths.rollbackIntent.path, &info) != 0 {
      guard errno == ENOENT else { throw RuntimeError(.io, "Cannot inspect rollback.pending") }
      return nil
    }
    do {
      try requireOwnedRegular(paths.rollbackIntent)
      let intent = try JSON.decoder().decode(
        Intent.self, from: Data(contentsOf: paths.rollbackIntent))
      guard intent.schemaVersion == 1, UpgradeID.isValid(intent.id),
        UpgradeID.isValid(intent.source), intent.dataFrom.map(UpgradeID.isValid) ?? true
      else { throw RuntimeError(.invalidConfiguration, "Unsupported rollback intent") }
      for move in intent.moves {
        _ = try resolve(move.from, paths: paths)
        _ = try resolve(move.to, paths: paths)
      }
      return intent
    } catch {
      throw RuntimeError(
        .invalidConfiguration,
        "rollback.pending cannot be read, so the interrupted rollback was not resolved and every file was preserved. Put the disks back from STATE/backups by hand, or ask for help, before removing rollback.pending."
      )
    }
  }

  static func save(_ intent: Intent, paths: RuntimePaths) throws {
    try PrivateFile.write(
      try JSON.encoder().encode(intent), to: paths.rollbackIntent, syncDirectory: true)
  }

  /// A journaled path: `runtime/<disk>` or `backups/<id>/<disk>`, nothing else.
  static func resolve(_ relative: String, paths: RuntimePaths) throws -> URL {
    let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    let disk = Set(UpgradeJournal.disks + [BackupCatalog.dataName])
    if parts.count == 2, parts[0] == "runtime", disk.contains(parts[1]) {
      return paths.runtimeDirectory.appendingPathComponent(parts[1])
    }
    if parts.count == 3, parts[0] == "backups", UpgradeID.isValid(parts[1]),
      disk.contains(parts[2])
    {
      return paths.backup(parts[1]).appendingPathComponent(parts[2])
    }
    throw RuntimeError(.invalidConfiguration, "Unexpected journaled path \(relative)")
  }

  /// Copies the records aside, moves the disks, restores the selected backup's records and
  /// commits. Each step is journaled before it acts.
  static func forward(_ intent: inout Intent, paths: RuntimePaths, hook: UpgradeHook?)
    throws
  {
    let target = paths.backup(intent.id)
    let source = paths.backup(intent.source)
    intent.step = .backupCreated
    try save(intent, paths: paths)
    if !(try PrivateFile.isOwnedDirectory(paths.backupsDirectory)) {
      try PrivateFile.makeDirectory(paths.backupsDirectory)
    }
    if !(try PrivateFile.isOwnedDirectory(target)) { try PrivateFile.makeDirectory(target) }
    try copyRecords(paths: paths, into: target)
    try PrivateFile.sync(paths.backupsDirectory)
    try hook?("rollback_backup_created")
    intent.step = .moving
    try save(intent, paths: paths)
    for move in intent.moves {
      let from = try resolve(move.from, paths: paths)
      let to = try resolve(move.to, paths: paths)
      if try FileIdentity.of(to) == move.identity { continue }
      guard try FileIdentity.of(from) == move.identity else {
        throw RuntimeError(.conflict, "\(move.from) changed during the rollback")
      }
      try PrivateFile.move(from, to: to)
      try PrivateFile.sync(from.deletingLastPathComponent())
      try PrivateFile.sync(to.deletingLastPathComponent())
      try hook?("move:\(move.from)")
    }
    intent.step = .moved
    try save(intent, paths: paths)
    try hook?("moved")
    try restoreRecords(from: source, paths: paths)
    if let dataFrom = intent.dataFrom { try adoptIdentity(of: dataFrom, paths: paths) }
    intent.step = .recordsRestored
    try save(intent, paths: paths)
    try hook?("records_restored")
    try PrivateFile.write(
      try JSON.encoder().encode(intent.record),
      to: target.appendingPathComponent(UpgradeJournal.backupRecordName), syncDirectory: true)
    try hook?("rollback_recorded")
    try FileManager.default.removeItem(at: paths.rollbackIntent)
    try PrivateFile.sync(paths.directory)
  }

  /// Reverses every move by identity, restores the records the rollback replaced and removes
  /// the new backup, which then holds only copies of those records. A file in neither place
  /// it could be stops the undo with everything preserved. The restore is journaled before
  /// the removal, so a repeated undo never reads a partly removed backup.
  static func undo(_ intent: Intent, paths: RuntimePaths, hook: UpgradeHook? = nil)
    throws
  {
    var intent = intent
    let target = paths.backup(intent.id)
    let hasTarget = try PrivateFile.isOwnedDirectory(target)
    if intent.step != .undone {
      try putBack(intent, target: target, hasTarget: hasTarget, paths: paths)
      intent.step = .undone
      try save(intent, paths: paths)
      try hook?("undo_restored")
    }
    if hasTarget {
      for name in UpgradeJournal.disks + [BackupCatalog.dataName] {
        guard try FileIdentity.of(target.appendingPathComponent(name)) == nil else {
          throw RuntimeError(
            .io, "backups/\(intent.id)/\(name) remains after the undo; every file was preserved")
        }
      }
      try FileManager.default.removeItem(at: target)
      try PrivateFile.sync(paths.backupsDirectory)
    }
    try FileManager.default.removeItem(at: paths.rollbackIntent)
    try PrivateFile.sync(paths.directory)
  }

  private static func putBack(
    _ intent: Intent, target: URL, hasTarget: Bool, paths: RuntimePaths
  ) throws {
    for move in intent.moves.reversed() {
      let from = try resolve(move.from, paths: paths)
      let to = try resolve(move.to, paths: paths)
      if try FileIdentity.of(from) == move.identity { continue }
      guard try FileIdentity.of(to) == move.identity else {
        throw RuntimeError(
          .io,
          "\(move.from) is neither where the rollback found it nor where it was moving it; every file was preserved"
        )
      }
      try PrivateFile.move(to, to: from)
      try PrivateFile.sync(from.deletingLastPathComponent())
      try PrivateFile.sync(to.deletingLastPathComponent())
    }
    // The copies are complete once the moves began; before that nothing was replaced.
    if hasTarget, intent.step >= .moving {
      try restoreRecords(from: target, paths: paths)
      if intent.dataFrom != nil { try putBackIdentity(from: target, paths: paths) }
    }
  }

  private static func copyRecords(paths: RuntimePaths, into backup: URL) throws {
    for name in UpgradeJournal.records {
      let url = paths.directory.appendingPathComponent(name)
      if try FileIdentity.of(url) != nil {
        try PrivateFile.write(try Data(contentsOf: url), to: backup.appendingPathComponent(name))
      }
    }
    let runtime = [
      (paths.guestRecord, UpgradeJournal.guestRecordName),
      (paths.storageIdentity, UpgradeJournal.storageIdentityName),
    ]
    for (url, name) in runtime where try FileIdentity.of(url) != nil {
      try PrivateFile.write(try Data(contentsOf: url), to: backup.appendingPathComponent(name))
    }
    try PrivateFile.sync(backup)
  }

  /// The storage identity follows the data disk. After a rollback exchanged the disk, the
  /// record is the one saved with the backup that the copy came from, with the versions of the
  /// exOS state in that copy. If it does not name the backup's pool, one is written from the
  /// backup's recorded pool. A backup that recorded no pool leaves none in place, so the next
  /// ready guest reports it; nothing is guessed.
  private static func adoptIdentity(of source: String, paths: RuntimePaths) throws {
    let pool = try BackupCatalog.entry(source, paths: paths).record?.poolGuid ?? ""
    var identity = BackupCatalog.savedIdentity(paths.backup(source), poolGuid: pool)
    if identity == nil, !pool.isEmpty {
      identity = StorageIdentityRecord(
        backend: "zfs", poolGuid: pool, layout: StorageAdoption.supportedLayout,
        source: StorageIdentityRecord.backupSource, stateVersionsUnknown: true)
    }
    if let identity {
      try PrivateFile.write(try JSON.encoder().encode(identity), to: paths.storageIdentity)
    } else if try FileIdentity.of(paths.storageIdentity) != nil {
      try FileManager.default.removeItem(at: paths.storageIdentity)
    }
    // The disk in place is not new, whatever the replaced one was. If this is undone, the
    // record of that one counts as lost, which only costs a copy.
    if try FileIdentity.of(paths.newDataDisk) != nil {
      try FileManager.default.removeItem(at: paths.newDataDisk)
    }
    try PrivateFile.sync(paths.runtimeDirectory)
  }

  /// Undo: the identity as the rollback found it. A new backup without one means the state
  /// had none.
  private static func putBackIdentity(from backup: URL, paths: RuntimePaths) throws {
    let saved = backup.appendingPathComponent(UpgradeJournal.storageIdentityName)
    if try FileIdentity.of(saved) != nil {
      try PrivateFile.write(try Data(contentsOf: saved), to: paths.storageIdentity)
    } else if try FileIdentity.of(paths.storageIdentity) != nil {
      try FileManager.default.removeItem(at: paths.storageIdentity)
    }
    try PrivateFile.sync(paths.runtimeDirectory)
  }

  /// Puts a backup's records in place. A backup without a guest record had none, so the one
  /// in place, which describes another root, is removed; a copy of it is in the other backup.
  private static func restoreRecords(from backup: URL, paths: RuntimePaths) throws {
    for name in UpgradeJournal.records {
      let saved = backup.appendingPathComponent(name)
      if try FileIdentity.of(saved) != nil {
        try PrivateFile.write(
          try Data(contentsOf: saved), to: paths.directory.appendingPathComponent(name))
      }
    }
    let guest = backup.appendingPathComponent(UpgradeJournal.guestRecordName)
    if try FileIdentity.of(guest) != nil {
      try PrivateFile.write(try Data(contentsOf: guest), to: paths.guestRecord)
    } else if try FileIdentity.of(paths.guestRecord) != nil {
      try FileManager.default.removeItem(at: paths.guestRecord)
    }
    try PrivateFile.sync(paths.runtimeDirectory)
    try PrivateFile.sync(paths.directory)
  }
}
