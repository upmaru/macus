import Foundation
import os

public actor RuntimeService {
  private let driver: any VirtualMachineDriver
  private let store: StateStore
  private var configuration: RuntimeConfiguration?
  // Every field the events stream publishes queues a publish when it changes (`changed()`).
  private var state: RuntimeState { didSet { changed() } }
  private var lastError: String? { didSet { changed() } }
  private var guestHealth: GuestHealth? { didSet { changed() } }
  private var mutationActive = false { didSet { changed() } }
  private var generation: UInt64 = 0
  private var startingTask: Task<RuntimeStatus, Error>?
  private var startedAt: Date? {
    didSet {
      exosAnswer = nil
      exosWasReady = false
      exosProbe = nil
    }
  }
  private let logger = Logger(subsystem: "com.upmaru.macus", category: "runtime")
  private var bootPhase: String? { didSet { changed() } }
  private var bootExpectedReboot = false
  private var bootStartedAt: ContinuousClock.Instant?
  private let stallLimit: Duration
  /// The installed package's appliance, for the catalog Incus package fallback and for
  /// reporting whether an upgrade is available.
  private let catalog: ApplianceCatalogEntry
  private let payloadRevision: String
  private let macusPackage: String?
  private let volume: any UpgradeVolume
  /// Test seam: called at labelled points of an upgrade, its rollback and a seed delivery.
  private let upgradeHook: UpgradeHook?
  /// Reads the Incus inventory before and after an upgrade.
  private let inventorySource: any IncusInventory.Source
  /// The operation progress reports while a mutation runs, when it is not a plain start.
  private var operation: String? { didSet { changed() } }
  /// Set while an upgrade reads its inventory baseline and replaces the root, so no client
  /// request changes what the comparison expects. Open client streams are tracked to be ended.
  private var clientsClosed = false { didSet { changed() } }
  private var clientStreams: [Int: SocketDescriptor] = [:]
  private var nextClientStream = 0
  /// Set when an interrupted upgrade could not be rolled back at daemon start: every
  /// mutation is refused until it is resolved by hand.
  private var recoveryError: String?
  /// A failed upgrade whose new root could not be stopped. Every mutation is refused except an
  /// explicit forced stop, which rolls the upgrade back once the guest is down.
  private var unstoppedUpgrade: UpgradeJournal.Intent?
  /// Readers of the events stream, the last line they were sent, and whether a publish is
  /// queued. A publish runs as its own job on this actor, so the assignments one step makes
  /// before it next suspends are sent as one line.
  private var eventReaders: [Int: AsyncStream<RuntimeEvent>.Continuation] = [:]
  private var nextEventReader = 0
  private var lastPublished: RuntimeEvent.Published?
  private var publishQueued = false
  /// While a reader is connected, guest health is checked this often without a client read.
  private let eventRefreshInterval: Duration
  private var eventRefresh: Task<Void, Never>?
  static let maximumEventReaders = 8
  /// What `exos-router` last answered since `startedAt`, and whether it was ever ready since.
  private var exosAnswer: ExosProbe.Result?
  private var exosWasReady = false
  private var exosProbe: Task<ExosProbe.Result, Never>?
  private let exosProbeTimeout: Duration
  /// How long after a boot an exOS that has not been ready yet still counts as starting.
  private let exosStartLimit: Duration

  public init(driver: any VirtualMachineDriver, store: StateStore) throws {
    try self.init(driver: driver, store: store, stallLimit: .seconds(300))
  }

  init(
    driver: any VirtualMachineDriver, store: StateStore, stallLimit: Duration,
    catalog: ApplianceCatalogEntry = .current,
    payloadRevision: String = EmbeddedGuestPayload.revision,
    macusPackage: String? = BuildIdentity.current.version,
    volume: any UpgradeVolume = HostVolume(), upgradeHook: UpgradeHook? = nil,
    inventory: any IncusInventory.Source = GuestInventorySource(),
    eventRefreshInterval: Duration = .seconds(5), exosProbeTimeout: Duration = .seconds(1),
    exosStartLimit: Duration = .seconds(120)
  ) throws {
    self.driver = driver
    self.eventRefreshInterval = eventRefreshInterval
    self.exosProbeTimeout = exosProbeTimeout
    self.exosStartLimit = exosStartLimit
    self.store = store
    self.stallLimit = stallLimit
    self.catalog = catalog
    self.payloadRevision = payloadRevision
    self.macusPackage = macusPackage
    self.volume = volume
    self.upgradeHook = upgradeHook
    self.inventorySource = inventory
    // An upgrade or rollback that did not commit is undone before anything else is accepted.
    // The VM runs inside this process, so nothing is running yet.
    var recovered: String?
    var failure: String?
    do {
      if let intent = try UpgradeJournal.load(paths: store.paths) {
        try UpgradeJournal.rollback(intent, paths: store.paths)
        recovered = Self.rolledBackAtStart(intent)
      }
    } catch {
      failure =
        "An interrupted upgrade could not be rolled back automatically: \(error.localizedDescription) Runtime changes are refused until it is resolved."
    }
    if failure == nil {
      do {
        if let intent = try RollbackJournal.load(paths: store.paths) {
          try RollbackJournal.undo(intent, paths: store.paths, hook: upgradeHook)
          recovered =
            "A rollback to backup \(intent.source) did not complete before the daemon stopped, so it was undone: the runtime is as it was before the rollback."
        }
      } catch {
        failure =
          "An interrupted rollback could not be undone automatically: \(error.localizedDescription) Runtime changes are refused until it is resolved."
      }
    }
    if let failure {
      recoveryError = failure
      configuration = try? store.load()
      state = .failed
      lastError = failure
    } else {
      configuration = try store.load()
      state = configuration == nil ? .absent : .stopped
      lastError = recovered
    }
  }

  static func rolledBackAtStart(_ intent: UpgradeJournal.Intent) -> String {
    let data =
      intent.upgradeClass == .migrating && intent.step >= .booting ? ", data disk" : ""
    return
      "An upgrade (backup \(intent.backupId)) did not commit before the daemon stopped, so it was rolled back: the previous root\(data) and configuration were restored."
  }

  public func status() async -> RuntimeStatus {
    await refresh()
    await refreshExos()
    return snapshot()
  }
  public func capabilities() async -> RuntimeCapabilities {
    await refresh()
    return RuntimeCapabilities(
      host: await driver.capabilities(), health: guestHealth,
      nestingEnabled: configuration?.nestedVirtualization == true)
  }
  public func config() throws -> RuntimeConfiguration {
    guard let configuration else { throw RuntimeError(.notFound, "Runtime has not been created") }
    return configuration
  }
  public func health() async throws -> GuestHealth {
    await refresh()
    guard let guestHealth else {
      throw RuntimeError(.unavailable, lastError ?? "Incus is not ready")
    }
    return guestHealth
  }
  /// The guest's health and exOS readiness. exOS never makes an answering guest unhealthy.
  public func runtimeHealth() async throws -> RuntimeHealth {
    _ = try await health()
    await refreshExos()
    // The guest can stop while the router is asked, so only what is known now is returned.
    guard let guestHealth else {
      throw RuntimeError(.unavailable, lastError ?? "Incus is not ready")
    }
    return RuntimeHealth(guest: guestHealth, exos: exosStatus())
  }
  public func create(_ value: RuntimeConfiguration) async throws -> RuntimeStatus {
    try beginMutation()
    defer { mutationActive = false }
    if let configuration {
      guard configuration == value else {
        throw RuntimeError(.conflict, "Runtime exists with a different configuration")
      }
      return snapshot()
    }
    try value.validate()
    let store = self.store
    try await Task.detached { try GuestImageManager.create(configuration: value, store: store) }
      .value
    configuration = value
    state = .stopped
    lastError = nil
    try RebootAllowanceStore.ensureAvailable(
      paths: store.paths, catalogID: value.applianceManifestPath)
    return snapshot()
  }
  public func update(_ value: RuntimeConfiguration) async throws -> RuntimeStatus {
    try beginMutation()
    defer { mutationActive = false }
    let current = try config()
    guard !(await driver.isRunning()) else {
      throw RuntimeError(.conflict, "Configuration requires a stopped VM")
    }
    try value.validate()
    guard value.applianceManifestPath == current.applianceManifestPath,
      value.seedPath == current.seedPath
    else {
      throw RuntimeError(
        .invalidConfiguration, "Replace the appliance with macus runtime upgrade")
    }
    guard value.dataDiskGib >= current.dataDiskGib else {
      throw RuntimeError(.invalidConfiguration, "Disk shrink is unsupported")
    }
    try store.resizeData(gib: value.dataDiskGib)
    try store.save(value)
    configuration = value
    state = .stopped
    lastError = nil
    return snapshot()
  }
  public func start() async throws -> RuntimeStatus {
    try await start(remainingSeconds: nil)
  }
  public func start(remainingSeconds: Int?) async throws -> RuntimeStatus {
    if let remainingSeconds, !(1...3_600).contains(remainingSeconds) {
      throw RuntimeError(.invalidRequest, "remaining_seconds must be an integer from 1 to 3600")
    }
    try beginMutation()
    let operationGeneration = generation
    defer { if generation == operationGeneration { mutationActive = false } }
    return try await boot(
      remainingSeconds: remainingSeconds, operationGeneration: operationGeneration)
  }
  public func progress() -> RuntimeProgress {
    let elapsed: Int
    if let bootStartedAt {
      elapsed = max(0, Int(bootStartedAt.duration(to: .now).components.seconds))
    } else {
      elapsed = startedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
    }
    return RuntimeProgress(
      apiVersion: 1, schemaVersion: 1, state: state, ready: state == .ready && guestHealth != nil,
      operation: operation ?? (state == .starting || mutationActive ? "start" : nil),
      phase: bootPhase,
      elapsedSeconds: elapsed, expectedReboot: bootExpectedReboot, detail: nil, lastError: lastError
    )
  }
  public func stop(force: Bool = false) async throws -> RuntimeStatus {
    if force, !mutationActive, let intent = unstoppedUpgrade {
      return try await finishUnstoppedUpgrade(intent)
    }
    if force, mutationActive, state == .starting, let startingTask {
      // Emergency stop owns the mutation gate after cancelling the boot task.
      generation &+= 1
      state = .stopping
      startingTask.cancel()
      _ = try? await startingTask.value
      defer { mutationActive = false }
      return try await stopLocked(force: true)
    }
    try beginMutation(stopping: true)
    defer { mutationActive = false }
    return try await stopLocked(force: force)
  }
  public func restart() async throws -> RuntimeStatus {
    try beginMutation()
    let operationGeneration = generation
    defer { if generation == operationGeneration { mutationActive = false } }
    _ = try await stopLocked(force: false)
    return try await boot(remainingSeconds: nil, operationGeneration: operationGeneration)
  }
  public func delete(confirm: Bool) async throws -> RuntimeStatus {
    try beginMutation()
    defer { mutationActive = false }
    guard confirm else { throw RuntimeError(.invalidRequest, "Deletion requires confirm=true") }
    guard !(await driver.isRunning()) else {
      throw RuntimeError(.conflict, "Stop the VM before deleting runtime data")
    }
    try store.delete()
    configuration = nil
    state = .absent
    guestHealth = nil
    lastError = nil
    startedAt = nil
    return snapshot()
  }
  /// Read-only: what an upgrade to the installed appliance would do. Refusals are errors.
  public func upgradePlan() async throws -> UpgradePlan {
    if let recoveryError { throw RuntimeError(.conflict, recoveryError) }
    _ = try config()
    let paths = store.paths
    let catalog = self.catalog
    let payloadRevision = self.payloadRevision
    let volume = self.volume
    return try await Task.detached {
      try UpgradePlanner.plan(
        paths: paths, catalog: catalog, payloadRevision: payloadRevision, volume: volume)
    }.value
  }

  /// Replaces the root with a staged one and boots it against the same data disk. Everything
  /// that can fail without changing state is checked before the stop; after the intent is
  /// written, any failure restores the previous state before returning.
  public func upgrade(stagingID: String) async throws -> UpgradeResult {
    try beginMutation()
    let operationGeneration = generation
    defer { if generation == operationGeneration { mutationActive = false } }
    operation = "upgrade"
    defer { operation = nil }
    // A refusal before the journal leaves nothing behind: the staged root is a whole disk
    // image, and every client stages under a new ID. Once journaled, rollback owns it.
    var journaled = false
    let stagingPaths = store.paths
    defer {
      if !journaled, UpgradeID.isValid(stagingID) {
        try? FileManager.default.removeItem(at: stagingPaths.staging(stagingID))
      }
    }
    let previous = try config()
    let plan = try await upgradePlan()
    guard !plan.current, let upgradeClass = plan.upgradeClass, let storage = plan.storage else {
      throw RuntimeError(
        .conflict,
        "This runtime already runs the installed appliance and payload; nothing was changed.")
    }
    let paths = store.paths
    let catalog = self.catalog
    let root = try UpgradePlanner.recordedState(paths: paths, catalog: catalog)
    let staged = try await Task.detached {
      try UpgradeStaging.verify(id: stagingID, paths: paths, entry: catalog, plan: plan)
    }.value
    var next = previous
    next.applianceManifestPath = staged.manifest.path
    next.seedPath = staged.creationSeed.path
    try next.validate()
    var before: IncusInventory?
    var skipped: String?
    // Clients are closed out before the baseline and until the upgrade ends; operations Incus
    // already accepted finish before the baseline is read.
    await closeClientAccess()
    defer { clientsClosed = false }
    if state == .ready, await driver.isRunning() {
      bootPhase = "reading_inventory"
      do {
        let guest = inventoryGuest(guestHealth)
        try await inventorySource.awaitIdle(guest)
        before = try await inventorySource.read(guest)
      } catch {
        throw RuntimeError(
          .unavailable,
          "The running guest's Incus inventory could not be read (\(error.localizedDescription)), so it could not be compared after the upgrade. Nothing was changed. To upgrade without the comparison, stop the runtime first."
        )
      }
    } else {
      skipped =
        "The previous guest was not serving Incus to this host, so its inventory was not read and the comparison was skipped."
    }
    if await driver.isRunning() {
      bootPhase = "stopping"
      do {
        _ = try await stopLocked(force: false)
      } catch {
        throw RuntimeError(
          .timeout,
          "The runtime did not stop within \(previous.shutdownTimeoutSeconds) s, so the upgrade stopped before any disk was moved; the guest may still be running. \(error.localizedDescription)"
        )
      }
    }
    guestHealth = nil
    // The staging ID sorted after every backup when staging began; a rollback since may have
    // made a newer one, and the latest backup must be the state this upgrade replaces.
    let backupId =
      UpgradeID.sortsAfterBackups(stagingID, paths: paths)
      ? stagingID : UpgradeID.next(paths: paths)
    var intent = UpgradeJournal.Intent(
      backupId: backupId, stagingId: stagingID, upgradeClass: upgradeClass, step: .journaled,
      fromCatalogId: plan.fromCatalogId, toCatalogId: catalog.id, poolGuid: storage.poolGuid,
      root: try Self.identity(paths.rootDisk), efi: try FileIdentity.of(paths.efiStore),
      seed: try FileIdentity.of(paths.seed), data: try Self.identity(paths.dataDisk),
      stagedRoot: try Self.identity(staged.root), stagedSeed: try Self.identity(staged.seed))
    do {
      try upgradeHook?("journaling")
      try UpgradeJournal.save(intent, paths: paths)
    } catch let saveError {
      // Nothing has moved. A journal installed before the failure is withdrawn, so the staged
      // root goes with it; one that cannot be withdrawn keeps it for the start-time rollback.
      do {
        if try FileIdentity.of(paths.upgradeIntent) != nil {
          try FileManager.default.removeItem(at: paths.upgradeIntent)
          try PrivateFile.sync(paths.directory)
        }
      } catch {
        journaled = true
        recoveryError =
          "upgrade.pending could not be written or withdrawn (\(error.localizedDescription)). Nothing was moved; restart the runtime service, which rolls the unfinished upgrade back. Runtime changes are refused until then."
      }
      throw saveError
    }
    journaled = true
    do {
      try upgradeHook?("journaled")
      try UpgradeJournal.createBackup(&intent, paths: paths, hook: upgradeHook)
      if let before {
        try PrivateFile.write(
          try JSON.encoder().encode(before),
          to: paths.backup(intent.backupId).appendingPathComponent(Self.inventoryBefore))
      }
      var dataCopy = plan.dataCopy
      var dataCopiedAt: String?
      if upgradeClass == .migrating {
        bootPhase = "copying_data"
        // The guest is stopped, so the copy holds the data as of now, not as of the commit.
        dataCopiedAt = ISO8601DateFormatter().string(from: Date())
        dataCopy = try UpgradeJournal.copyData(
          &intent, paths: paths, method: plan.dataCopy, volume: volume, hook: upgradeHook)
      }
      try GuestImageManager.prepareRoot(staged.root)
      intent.step = .rootPrepared
      try UpgradeJournal.save(intent, paths: paths)
      try upgradeHook?("root_prepared")
      try UpgradeJournal.swap(
        &intent, paths: paths, staged: staged, configuration: next, store: store,
        hook: upgradeHook)
      configuration = next
      intent.step = .booting
      try UpgradeJournal.save(intent, paths: paths)
      try upgradeHook?("booting")
      guard (await driver.capabilities()).supported else {
        throw RuntimeError(.unavailable, "Apple virtualization is unavailable on this host")
      }
      let deadline = ContinuousClock.now.advanced(by: .seconds(next.readinessTimeoutSeconds))
      let health = try await bootGuest(
        next, deadline: deadline, operationGeneration: operationGeneration)
      bootPhase = "verifying"
      try Self.verifyUpgraded(health, poolGuid: storage.poolGuid)
      let after: IncusInventory
      do {
        after = try await inventorySource.read(inventoryGuest(health))
      } catch {
        throw RuntimeError(
          .unavailable,
          "The new root did not serve the Incus API to this host: \(error.localizedDescription)")
      }
      try PrivateFile.write(
        try JSON.encoder().encode(after),
        to: paths.backup(intent.backupId).appendingPathComponent(Self.inventoryAfter))
      if let before { try Self.verifyInventory(after, before: before) }
      intent.step = .verified
      try UpgradeJournal.save(intent, paths: paths)
      try upgradeHook?("verified")
      // Unlike ordinary readiness, a commit needs the record: without it the next plan would
      // still describe the old appliance and offer the same upgrade again.
      try writeReadyRecords(health)
      let record = UpgradeBackupRecord(
        id: intent.backupId, createdAt: ISO8601DateFormatter().string(from: Date()),
        upgradeClass: upgradeClass, fromCatalogId: plan.fromCatalogId, toCatalogId: catalog.id,
        rootIncusPackage: plan.recordedIncusPackage,
        rootIncusPackageSource: plan.recordedIncusPackageSource,
        dataCopy: intent.dataCopy != nil, poolGuid: storage.poolGuid, macusPackage: macusPackage,
        dataCopiedAt: intent.dataCopy == nil ? nil : dataCopiedAt,
        rootExosStateVersions: root.exosStateVersions)
      try UpgradeJournal.commit(intent, record: record, paths: paths, hook: upgradeHook)
      // Only now is the relay served to the server and clients.
      guestHealth = health
      state = .ready
      bootPhase = "ready"
      lastError = nil
      logger.notice("Upgrade \(intent.backupId, privacy: .public) committed")
      return UpgradeResult(
        backupId: intent.backupId, upgradeClass: upgradeClass, fromCatalogId: plan.fromCatalogId,
        toCatalogId: catalog.id, poolGuid: storage.poolGuid, dataCopy: dataCopy,
        inventory: UpgradeInventoryOutcome(
          compared: before != nil, skippedReason: skipped, current: after),
        status: snapshot())
    } catch let interruption as UpgradeInterruption {
      throw interruption
    } catch {
      throw await rollBackUpgrade(intent, value: next, reason: error)
    }
  }

  static let inventoryBefore = "inventory-before.json"
  static let inventoryAfter = "inventory-after.json"

  /// Every name Incus listed before the upgrade must still be listed. New names are allowed.
  static func verifyInventory(_ after: IncusInventory, before: IncusInventory) throws {
    let missing = after.missing(from: before)
    guard !missing.isEmpty else { return }
    let shown = missing.prefix(10).joined(separator: ", ")
    let more = missing.count > 10 ? " and \(missing.count - 10) more" : ""
    throw RuntimeError(
      .unavailable, "Incus on the new root no longer lists \(shown)\(more).")
  }

  /// Helpers have served the inventory for as long as they have reported their exOS side.
  private func inventoryGuest(_ health: GuestHealth?) -> IncusInventory.Guest {
    let driver = self.driver
    return IncusInventory.Guest(servesInventory: health?.exos != nil) {
      try await driver.openStream(port: $0)
    }
  }

  private static func identity(_ url: URL) throws -> FileIdentity {
    guard let identity = try FileIdentity.of(url) else {
      throw RuntimeError(.io, "Missing \(url.lastPathComponent)")
    }
    return identity
  }

  /// The new root must serve this host and report the pool the upgrade named.
  static func verifyUpgraded(_ health: GuestHealth, poolGuid: String) throws {
    if let reason = incompatibility(health) {
      throw RuntimeError(.unavailable, "The new root is not compatible with this host: \(reason)")
    }
    guard let storage = health.storage, storage.backend == "zfs", storage.phase == "ready",
      storage.poolGuid == poolGuid
    else {
      throw RuntimeError(
        .unavailable,
        "The new root did not report pool \(poolGuid) as ready (it reported \(health.storage?.poolGuid ?? "no pool"))"
      )
    }
  }

  /// Stops the new root (graceful, then forced: every qualified root shares one host identity,
  /// so the previous root imports a pool the new one left imported) and restores the
  /// previous state. Returns the error to report.
  private func rollBackUpgrade(
    _ intent: UpgradeJournal.Intent, value: RuntimeConfiguration, reason: Error
  )
    async -> RuntimeError
  {
    bootPhase = "rolling_back"
    logger.error(
      "Upgrade \(intent.backupId, privacy: .public) failed: \(reason.localizedDescription, privacy: .public)"
    )
    guestHealth = nil
    if await driver.isRunning() {
      state = .stopping
      try? await driver.requestStop()
      let deadline = ContinuousClock.now.advanced(by: .seconds(value.shutdownTimeoutSeconds))
      while await driver.isRunning(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(100))
      }
      if await driver.isRunning() { try? await driver.forceStop() }
    }
    startedAt = nil
    let detail = reason.localizedDescription
    guard !(await driver.isRunning()) else {
      // The journal stays: the uncommitted root must never be served or replaced, so every
      // runtime change but a forced stop is refused until the rollback runs.
      let message =
        "The upgrade failed (\(detail)) and the new root could not be stopped, so nothing was rolled back yet. Runtime changes are refused until it is: run macus runtime stop --force, which rolls the upgrade back once the guest stops, or restart the runtime service, which rolls it back when it starts."
      unstoppedUpgrade = intent
      recoveryError = message
      state = .failed
      lastError = message
      return RuntimeError(.unavailable, message)
    }
    do {
      let current = try UpgradeJournal.load(paths: store.paths) ?? intent
      try UpgradeJournal.rollback(current, paths: store.paths, hook: upgradeHook)
      configuration = try store.load()
      state = .stopped
      let data =
        intent.upgradeClass == .migrating && intent.step >= .booting
        ? ", and the data disk was replaced by its copy" : ""
      let message =
        "The upgrade did not complete: \(Self.withoutBootFailureRecovery(detail)) The previous root and configuration were restored\(data) and the runtime is stopped; diagnostics are in backups/\(intent.backupId)/failed and serial.log. Run macus start to boot the previous root."
      lastError = message
      return RuntimeError((reason as? RuntimeError)?.code ?? .unavailable, message)
    } catch {
      let message =
        "The upgrade failed (\(detail)) and could not be rolled back automatically: \(error.localizedDescription) Runtime changes are refused until it is resolved."
      recoveryError = message
      state = .failed
      lastError = message
      return RuntimeError(.io, message)
    }
  }

  // MARK: Backups

  /// Read-only: every backup with its size and whether it can be restored now.
  public func backups() async throws -> [BackupSummary] {
    let paths = store.paths
    let catalog = self.catalog
    return try await Task.detached {
      let current = try BackupCatalog.currentData(paths: paths, catalog: catalog)
      return try BackupCatalog.summaries(paths: paths, current: current)
    }.value
  }

  /// Restores a backup's root, firmware store, seed and configuration, and a data disk copy
  /// when the pairing rules require one. The state it replaces becomes a new backup, so
  /// nothing is deleted and the rollback can itself be rolled back. The runtime is left
  /// stopped.
  public func rollback(backupID: String?, discardDataSinceUpgrade: Bool) async throws
    -> BackupRollbackResult
  {
    try beginMutation()
    let operationGeneration = generation
    defer { if generation == operationGeneration { mutationActive = false } }
    operation = "rollback"
    defer { operation = nil }
    let previous = try config()
    let paths = store.paths
    let catalog = self.catalog
    let prepared = try await Task.detached {
      try BackupRollback.prepare(
        paths: paths, catalog: catalog, id: backupID, discardData: discardDataSinceUpgrade)
    }.value
    if await driver.isRunning() {
      bootPhase = "stopping"
      do {
        _ = try await stopLocked(force: false)
      } catch {
        throw RuntimeError(
          .timeout,
          "The runtime did not stop within \(previous.shutdownTimeoutSeconds) s, so the rollback stopped before any disk was moved; the guest may still be running. Stop it with macus runtime stop --force first. \(error.localizedDescription)"
        )
      }
    }
    guestHealth = nil
    startedAt = nil
    bootPhase = "rolling_back"
    var intent = try BackupRollback.intent(prepared, paths: paths, macusPackage: macusPackage)
    try RollbackJournal.save(intent, paths: paths)
    do {
      try upgradeHook?("rollback_journaled")
      try RollbackJournal.forward(&intent, paths: paths, hook: upgradeHook)
    } catch let interruption as UpgradeInterruption {
      throw interruption
    } catch {
      let detail = error.localizedDescription
      do {
        try RollbackJournal.undo(intent, paths: paths, hook: upgradeHook)
      } catch let undoError {
        let message =
          "The rollback to backup \(prepared.entry.id) failed (\(detail)) and could not be undone automatically: \(undoError.localizedDescription) Runtime changes are refused until it is resolved."
        recoveryError = message
        state = .failed
        lastError = message
        throw RuntimeError(.io, message)
      }
      configuration = try? store.load()
      state = .stopped
      let message =
        "The rollback to backup \(prepared.entry.id) did not complete: \(detail) The runtime was put back as it was before the rollback."
      lastError = message
      throw RuntimeError((error as? RuntimeError)?.code ?? .io, message)
    }
    configuration = try store.load()
    state = .stopped
    bootPhase = nil
    lastError = nil
    logger.notice(
      "Rolled back to backup \(prepared.entry.id, privacy: .public); the replaced state is backup \(intent.id, privacy: .public)"
    )
    return BackupRollbackResult(
      restoredBackupId: prepared.entry.id, safetyBackupId: intent.id,
      restoreData: prepared.decision.data.rawValue, dataFrom: prepared.decision.dataFrom,
      dataCopyCreatedAt: prepared.dataCopyCreatedAt,
      rootIncusPackage: prepared.entry.record?.rootIncusPackage, status: snapshot())
  }

  /// Removes one backup. Without confirmation nothing is removed, and the refusal names the
  /// backups that depend on its data copy.
  public func pruneBackup(id: String, confirm: Bool) async throws -> BackupPruneResult {
    try UpgradeID.validate(id)
    try beginMutation()
    let operationGeneration = generation
    defer { if generation == operationGeneration { mutationActive = false } }
    let paths = store.paths
    let catalog = self.catalog
    return try await Task.detached {
      let all = try BackupCatalog.load(paths: paths)
      guard let entry = all.first(where: { $0.id == id }) else {
        throw RuntimeError(.notFound, "No backup \(id)")
      }
      let current = try BackupCatalog.currentData(paths: paths, catalog: catalog)
      let breaks = BackupCatalog.breaks(pruning: id, all: all, current: current)
      let dependents =
        breaks.isEmpty
        ? ""
        : " Backups \(breaks.joined(separator: ", ")) depend on its data disk copy and would no longer be restorable."
      guard confirm else {
        throw RuntimeError(
          .invalidRequest,
          "Pruning backup \(id) permanently removes it (\(entry.allocatedBytes) bytes allocated).\(dependents) Confirm to remove it; nothing was removed."
        )
      }
      try FileManager.default.removeItem(at: paths.backup(id))
      try PrivateFile.sync(paths.backupsDirectory)
      return BackupPruneResult(
        removed: id, allocatedBytes: entry.allocatedBytes, noLongerRestorable: breaks)
    }.value
  }

  /// The explicit forced stop of a failed upgrade's new root, then the rollback it waited for.
  private func finishUnstoppedUpgrade(_ intent: UpgradeJournal.Intent) async throws -> RuntimeStatus
  {
    mutationActive = true
    defer { mutationActive = false }
    if await driver.isRunning() { try await driver.forceStop() }
    guard !(await driver.isRunning()) else {
      throw RuntimeError(
        .unavailable,
        "The failed upgrade's new root is still running after a forced stop; nothing was rolled back. Restart the runtime service to roll the upgrade back."
      )
    }
    startedAt = nil
    do {
      let current = try UpgradeJournal.load(paths: store.paths) ?? intent
      try UpgradeJournal.rollback(current, paths: store.paths, hook: upgradeHook)
    } catch {
      let message =
        "The failed upgrade's new root was stopped, but the upgrade could not be rolled back: \(error.localizedDescription) Runtime changes are refused until it is resolved."
      unstoppedUpgrade = nil
      recoveryError = message
      lastError = message
      throw RuntimeError(.io, message)
    }
    unstoppedUpgrade = nil
    recoveryError = nil
    configuration = try store.load()
    state = .stopped
    lastError =
      "The failed upgrade's new root was stopped and the previous root and configuration were restored; diagnostics are in backups/\(intent.backupId)/failed."
    return snapshot()
  }

  // MARK: Events stream

  /// `"open"` exactly when `openIncusStream()` would admit a client.
  private var incusAccess: String {
    state == .ready && guestHealth != nil && !clientsClosed ? "open" : "closed"
  }

  private func event() -> RuntimeEvent {
    RuntimeEvent(progress: progress(), incusAccess: incusAccess)
  }

  /// Opens a reader of the events stream: the current status first, then one status for each
  /// change of state, operation, phase, last error or Incus access. At most
  /// `maximumEventReaders` are open at once; ending the iteration releases the reader.
  public func openEvents() throws -> AsyncStream<RuntimeEvent> {
    guard eventReaders.count < Self.maximumEventReaders else {
      throw RuntimeError(.unavailable, "Too many runtime event readers")
    }
    // Statuses are whole, so a reader that falls behind needs only the latest ones.
    let (stream, continuation) = AsyncStream<RuntimeEvent>.makeStream(
      bufferingPolicy: .bufferingNewest(16))
    nextEventReader += 1
    let id = nextEventReader
    // A change whose publish is still queued goes to the readers already here first, so the
    // new reader's first line is not sent to it again when that publish runs.
    if eventReaders.isEmpty { lastPublished = event().published } else { publish() }
    let current = event()
    eventReaders[id] = continuation
    continuation.onTermination = { _ in Task { await self.closeEvents(id) } }
    continuation.yield(current)
    if eventRefresh == nil {
      let interval = eventRefreshInterval
      eventRefresh = Task {
        while !Task.isCancelled {
          try? await Task.sleep(for: interval)
          guard !Task.isCancelled else { return }
          await self.refresh()
        }
      }
    }
    return stream
  }

  private func closeEvents(_ id: Int) {
    eventReaders[id] = nil
    if eventReaders.isEmpty {
      eventRefresh?.cancel()
      eventRefresh = nil
      lastPublished = nil
    }
  }

  var eventReaderCount: Int { eventReaders.count }

  #if DEBUG
    /// Test seam: records `message` as the last error and opens a reader in the same actor
    /// turn, so the reader joins while that change's publish is still queued.
    func openEventsWhilePublishQueued(lastError message: String) throws -> AsyncStream<
      RuntimeEvent
    > {
      lastError = message
      return try openEvents()
    }
  #endif

  private func changed() {
    guard !eventReaders.isEmpty, !publishQueued else { return }
    publishQueued = true
    Task { self.publish() }
  }

  private func publish() {
    publishQueued = false
    let current = event()
    guard current.published != lastPublished else { return }
    lastPublished = current.published
    for reader in eventReaders.values { reader.yield(current) }
  }

  /// Routes the driver's stop callbacks here, so a guest that stops on its own is reported
  /// without a client read.
  public func observeGuestStops() async {
    await driver.onGuestStop { [weak self] in await self?.guestStopped() }
  }

  /// The transition a status read would make for a guest that stopped.
  func guestStopped() async { await refresh() }

  public func openIncusStream() async throws -> GuestStream {
    try await openClientStream(port: FlowRelayProtocol.port, unavailable: "Incus is not ready")
  }

  func openPortStream() async throws -> GuestStream {
    try await openClientStream(port: GuestPortRelay.port, unavailable: "Guest ports are not ready")
  }

  /// Refused for a guest whose helper does not relay to exOS, which leaves the request unsent:
  /// there is no other path for it.
  func openExosStream() async throws -> GuestStream {
    guard guestHealth?.exos?.servesRelay == true else {
      throw RuntimeError(.unavailable, "exOS is not available")
    }
    return try await openClientStream(port: ExosRelay.port, unavailable: "exOS is not available")
  }

  /// Gives the appliance the exOS seed. The helper decides whether it is valid and whether exOS
  /// has to restart for it, so sending one again is harmless.
  func deliverExosSeed(_ seed: Data) async throws -> GuestExosSeed {
    guard seed.count <= ExosSeedDelivery.maximum else {
      throw RuntimeError(
        .invalidRequest, "An exOS seed has at most \(ExosSeedDelivery.maximum) bytes")
    }
    // A rollback or an upgrade reads the record first and stops the guest later. A seed in
    // between could change the state behind its decision.
    guard state == .ready, !mutationActive, let guestHealth else {
      throw RuntimeError(.unavailable, "The runtime is not ready")
    }
    guard guestHealth.exos?.seed != nil else {
      throw RuntimeError(
        .unavailable, "This appliance does not take an exOS seed. \(Self.upgradeRemedy).")
    }
    // exOS starts with the seed and can then convert its state at any time. So this comes first,
    // and without it nothing is sent.
    try recordStateVersions(guestHealth)
    try upgradeHook?("state_versions_recorded")
    let stream = try await openClientStream(
      port: ExosSeedDelivery.port, unavailable: "The runtime is not ready")
    return try await ExosSeedDelivery.send(seed, on: stream)
  }

  /// Gives exOS the signed list of agent projects. The program in the appliance decides whether
  /// it is valid, so sending one again is harmless.
  func deliverIncusAccess(_ list: Data) async throws -> GuestIncusAccess {
    guard list.count <= IncusAccessDelivery.maximum else {
      throw RuntimeError(
        .invalidRequest,
        "A list of agent projects has at most \(IncusAccessDelivery.maximum) bytes")
    }
    // Before an upgrade is committed the new root gets no list.
    guard state == .ready, !mutationActive, let guestHealth else {
      throw RuntimeError(.unavailable, "The runtime is not ready")
    }
    guard let access = guestHealth.exos?.incusAccess, access.state != GuestIncusAccess.absent else {
      throw IncusAccessDelivery.unsupported
    }
    let stream = try await openClientStream(
      port: ExosSeedDelivery.port, unavailable: "The runtime is not ready")
    return try await IncusAccessDelivery.send(list, on: stream)
  }

  /// What exOS may do in Incus now, asked anew each time: an earlier report is never given out.
  /// `absent` means that the appliance has no such feature. All else without a report is an error.
  func exosIncusAccess() async throws -> GuestIncusAccess {
    // A root that is being replaced says nothing about the next one.
    guard state == .ready, !mutationActive, let guestHealth else {
      throw RuntimeError(.unavailable, "The runtime is not ready")
    }
    guard guestHealth.exos?.incusAccess != nil else {
      return GuestIncusAccess(state: GuestIncusAccess.absent)
    }
    let stream = try await openClientStream(
      port: ExosSeedDelivery.port, unavailable: "The runtime is not ready")
    return try await IncusAccessDelivery.read(on: stream)
  }

  /// Gives the appliance the baseline for exOS. The helper changes nothing if it has these bytes,
  /// and never restarts exOS for them. It needs no seed: on a new root the baseline comes first.
  func deliverExosPolicy(_ baseline: Data) async throws -> GuestExosPolicy {
    guard baseline.count <= ExosPolicyDelivery.maximum else {
      throw RuntimeError(
        .invalidRequest, "A baseline for exOS has at most \(ExosPolicyDelivery.maximum) bytes")
    }
    // An earlier helper would answer before it has read a long body, and closing the connection
    // then can lose its answer. So it is asked without one first.
    let present = try await exosPolicy()
    guard present.state != .unsupported else { return present }
    guard let stream = try await openPolicyStream() else { return .unsupported }
    return try await ExosPolicyDelivery.send(baseline, on: stream)
  }

  /// The baseline on the appliance and exOS's report about it, asked anew each time.
  func exosPolicy() async throws -> GuestExosPolicy {
    guard let stream = try await openPolicyStream() else { return .unsupported }
    return try await ExosPolicyDelivery.read(on: stream)
  }

  /// Nil for an appliance without the port. It is asked again for every request, because an
  /// operation can start between two of them. Before an upgrade is committed the new root gets no
  /// baseline, and a root that is being replaced says nothing about the next one.
  private func openPolicyStream() async throws -> GuestStream? {
    guard state == .ready, !mutationActive, let guestHealth else {
      throw RuntimeError(.unavailable, "The runtime is not ready")
    }
    guard guestHealth.exos?.seed != nil else { return nil }
    return try await openClientStream(
      port: ExosSeedDelivery.port, unavailable: "The runtime is not ready")
  }

  /// Compares the state versions of the running image with those of its catalog entry and raises
  /// the record of the data disk to them. An image without such state leaves the record as it is.
  private func recordStateVersions(_ health: GuestHealth) throws {
    let image = health.exos?.imageVersions
    guard
      image
        == ExosStateVersions.ofAppliance(
          health.applianceId, catalog: catalog,
          manifestPath: configuration?.applianceManifestPath)
    else {
      throw RuntimeError(
        .unavailable,
        "exOS was not started: the appliance does not report the versions of the exOS state in its catalog entry."
      )
    }
    guard let image else { return }
    do {
      try GuestRecordStore.raiseStateVersions(to: image, health: health, paths: store.paths)
    } catch {
      logger.error(
        "Cannot record the exOS state versions: \(error.localizedDescription, privacy: .public)")
      throw RuntimeError(
        .unavailable,
        "exOS was not started: the versions of its state could not be recorded on this Mac. Check that its disk is writable and has free space."
      )
    }
  }

  // MARK: exOS readiness

  /// Asks the router whether exOS is ready. It runs once for all callers waiting at the same
  /// time and within `exosProbeTimeout`, and it is not asked where the helper already knows
  /// that nothing answers.
  private func refreshExos() async {
    guard state == .ready, !mutationActive, let exos = guestHealth?.exos, exos.servesRelay else {
      return
    }
    guard exos.router == "available" else {
      exosAnswer = .silent
      return
    }
    let observedGeneration = generation
    let observedBoot = startedAt
    let probe: Task<ExosProbe.Result, Never>
    if let exosProbe {
      probe = exosProbe
    } else {
      let driver = self.driver
      let timeout = exosProbeTimeout
      probe = Task {
        await ExosProbe.run(
          open: { try await driver.openStream(port: ExosRelay.port) }, timeout: timeout)
      }
      exosProbe = probe
    }
    let answer = await probe.value
    if exosProbe == probe { exosProbe = nil }
    guard state == .ready, generation == observedGeneration, startedAt == observedBoot else {
      return
    }
    exosAnswer = answer
    if answer == .ready { exosWasReady = true }
  }

  private func exosStatus() -> ExosStatus {
    guard state == .ready, let guestHealth else {
      return state == .starting
        ? ExosStatus(state: .starting, detail: "The runtime is starting.")
        : ExosStatus(state: .unavailable, detail: "The runtime is not ready.")
    }
    guard guestHealth.exos?.servesRelay == true else {
      return ExosStatus(
        state: .incompatible,
        detail: "This appliance does not relay to exOS. \(Self.upgradeRemedy).")
    }
    let problems = guestHealth.exos?.problems ?? []
    switch exosAnswer {
    case .ready:
      // exOS runs, so only a provider can still be off.
      let providers = problems.filter { !$0.stopsExos }
      return ExosStatus(
        state: .ready, detail: nil, problems: providers.isEmpty ? nil : providers)
    case .incompatible:
      return ExosStatus(
        state: .incompatible,
        detail:
          "exOS does not serve \(ExosProbe.routerProtocol), which this Macus requires. \(Self.upgradeRemedy)."
      )
    case .silent, nil:
      if let problem = problems.first(where: \.stopsExos) {
        return ExosStatus(state: .unavailable, detail: problem.detail, problems: problems)
      }
      let sinceBoot = startedAt.map { Date().timeIntervalSince($0) } ?? 0
      let providers = problems.isEmpty ? nil : problems
      return !exosWasReady && sinceBoot < Double(exosStartLimit.components.seconds)
        ? ExosStatus(
          state: .starting, detail: "exOS has not answered since the runtime started.",
          problems: providers)
        : ExosStatus(state: .unavailable, detail: "exOS does not answer.", problems: providers)
    }
  }

  private func openClientStream(port: UInt32, unavailable: String) async throws -> GuestStream {
    guard state == .ready else { throw RuntimeError(.unavailable, unavailable) }
    guard !clientsClosed else { throw Self.closedToClients }
    let openedGeneration = generation
    let stream = try await driver.openStream(port: port)
    guard !clientsClosed else {
      stream.socket.shutdown()
      await stream.release()
      throw Self.closedToClients
    }
    // A request can outlive the VM generation while its vsock connect is pending.
    if port != FlowRelayProtocol.port, state != .ready || generation != openedGeneration {
      stream.socket.shutdown()
      await stream.release()
      throw RuntimeError(.unavailable, unavailable)
    }
    nextClientStream += 1
    let id = nextClientStream
    clientStreams[id] = stream.socket
    return GuestStream(socket: stream.socket) {
      await self.endClientStream(id)
      await stream.release()
    }
  }

  static let closedToClients = RuntimeError(
    .unavailable, "Incus is closed to clients while the runtime appliance is upgraded")

  private func endClientStream(_ id: Int) { clientStreams[id] = nil }

  /// Refuses new client streams and ends the open ones, then waits briefly for their relays
  /// to finish.
  private func closeClientAccess() async {
    clientsClosed = true
    for socket in clientStreams.values { socket.shutdown() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !clientStreams.isEmpty, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(20))
    }
  }

  /// Guest bridges are installed once at first boot, so an older appliance keeps serving
  /// unframed bytes on the relay port and cannot be changed in place.
  static let legacyGuestReason =
    "The appliance guest bridge predates the flow-controlled Incus relay this Macus requires."
  static let upgradeRemedy = "Run macus runtime upgrade to replace the appliance root"
  static let legacyGuestBridge =
    "\(legacyGuestReason) \(upgradeRemedy); runtime data was not deleted."

  /// Why a guest that answered health cannot be served, or nil when it can.
  static func incompatibility(_ health: GuestHealth) -> String? {
    guard health.servesFlowRelay else { return legacyGuestReason }
    if let contract = health.guestContract, contract < GuestContract.minimum {
      return
        "The appliance guest reports contract \(contract), below the contract \(GuestContract.minimum) this Macus requires."
    }
    return nil
  }

  static func recordedIncompatible(contract: Int) -> String {
    "This runtime's appliance guest was recorded with contract \(contract), below the contract \(GuestContract.minimum) this Macus requires, so it was not booted. \(upgradeRemedy); runtime data was kept."
  }

  /// What to do after a failed boot that left the guest as it was. An upgrade that rolled back
  /// has already stopped the guest and restored the previous root, so it drops this advice.
  static let bootFailureRecovery =
    "Disks and Incus data were kept. Inspect serial.log, then run macus runtime stop --force and macus start."

  static func withoutBootFailureRecovery(_ detail: String) -> String {
    detail.replacingOccurrences(of: " \(bootFailureRecovery)", with: "")
  }

  static func guestFailure(_ observation: GuestObservation, hostRestarted: Bool) -> RuntimeError {
    let code = observation.code ?? "unknown"
    let recovery = bootFailureRecovery
    guard code == GuestObservation.incusCrashed else {
      return RuntimeError(
        .unavailable, "The guest reported a boot failure (code \(code)). \(recovery)")
    }
    let tried = hostRestarted ? " One automatic guest restart was already tried." : ""
    return RuntimeError(
      .unavailable,
      "Incus crashed during guest boot and the guest's bounded restarts were exhausted (code incus_crashed).\(tried) The incusd log tail is in serial.log. \(recovery)"
    )
  }

  static func stalled(phase: String?, after limit: Duration) -> RuntimeError {
    RuntimeError(
      .timeout,
      "The guest stopped making progress after the \(phase ?? "unknown") stage: no Incus health and no serial output for \(limit.components.seconds) s. \(bootFailureRecovery)"
    )
  }

  private func beginMutation(stopping: Bool = false) throws {
    // Removal and SIGTERM both need a graceful stop while new work is excluded.
    if !stopping { try ServiceRemovalLock.checkMutation(directory: store.paths.directory) }
    if let recoveryError { throw RuntimeError(.conflict, recoveryError) }
    guard !mutationActive else {
      throw RuntimeError(.conflict, "A runtime mutation is already in progress")
    }
    generation &+= 1
    mutationActive = true
  }
  private func boot(remainingSeconds: Int?, operationGeneration: UInt64) async throws
    -> RuntimeStatus
  {
    let task = Task {
      try await self.startLocked(
        remainingSeconds: remainingSeconds, operationGeneration: operationGeneration)
    }
    startingTask = task
    defer { startingTask = nil }
    return try await task.value
  }
  private func startLocked(remainingSeconds: Int?, operationGeneration: UInt64) async throws
    -> RuntimeStatus
  {
    let value = try config()
    // This operation owns the mutation gate, so refresh() intentionally cannot run here.
    if state == .ready {
      if await driver.isRunning() {
        let live = try? await driver.health()
        if let live, live.protocolVersion == 1, live.servesFlowRelay {
          try Task.checkCancellation()
          // As in refresh(): a field such as the Incus package can appear after first ready.
          if live != guestHealth { recordReady(live) }
          guestHealth = live
          return snapshot()
        }
        state = .failed
        guestHealth = nil
        lastError =
          live?.protocolVersion == 1
          ? Self.legacyGuestBridge : "Guest health unavailable; stop/start to recover"
      } else {
        state = .failed
        guestHealth = nil
        startedAt = nil
        lastError = "Guest exited unexpectedly"
      }
    }
    guard !(await driver.isRunning()) else {
      throw RuntimeError(.conflict, "VM is running but unhealthy; stop before recovery")
    }
    // Decided from the record before anything boots; an unknown contract boots and is probed.
    if let contract = recordedGuest()?.guestContract, contract < GuestContract.minimum {
      let message = Self.recordedIncompatible(contract: contract)
      lastError = message
      throw RuntimeError(.conflict, message)
    }
    guard (await driver.capabilities()).supported else {
      throw RuntimeError(.unavailable, "Apple virtualization is unavailable on this host")
    }
    let limit =
      remainingSeconds.map { min($0, value.readinessTimeoutSeconds) }
      ?? value.readinessTimeoutSeconds
    let deadline = ContinuousClock.now.advanced(by: .seconds(limit))
    do {
      let health = try await bootGuest(
        value, deadline: deadline, operationGeneration: operationGeneration)
      if let reason = Self.incompatibility(health) {
        // Recorded first, so the next start refuses before booting this guest again.
        recordReady(health)
        throw try await stopIncompatibleGuest(
          value, reason: reason, operationGeneration: operationGeneration)
      }
      guestHealth = health
      state = .ready
      bootPhase = "ready"
      logger.info("Incus ready: \(health.incusVersion, privacy: .public)")
      recordReady(health)
      return snapshot()
    } catch {
      state = .failed
      lastError = error.localizedDescription
      guestHealth = nil
      throw error
    }
  }

  /// Boots the configured disks and waits for the guest to answer health, through the expected
  /// kernel restart and the one Incus crash recovery. It does not decide readiness: start and
  /// upgrade each judge the health it returns.
  private func bootGuest(
    _ value: RuntimeConfiguration, deadline: ContinuousClock.Instant, operationGeneration: UInt64
  ) async throws -> GuestHealth {
    state = .starting
    lastError = nil
    guestHealth = nil
    bootPhase = "booting"
    bootExpectedReboot = false
    bootStartedAt = .now
    logger.info("Starting outer Linux VM")
    do {
      var restarted = false
      var sawReboot = false
      var recoveredIncus = false
      var offset = try GuestObservation.Parser.endOffset(store.paths.serialLog)
      var attemptOffset = offset
      var progress = BootProgressGuard(limit: stallLimit, size: offset)
      try Task.checkCancellation()
      try await driver.start(configuration: value, paths: store.paths)
      startedAt = Date()
      while true {
        guard ContinuousClock.now < deadline else {
          throw RuntimeError(
            .timeout, "Incus readiness timed out; inspect serial.log, then stop/start to recover")
        }
        try Task.checkCancellation()
        guard generation == operationGeneration, state == .starting else {
          throw CancellationError()
        }
        let read = try GuestObservation.Parser.read(url: store.paths.serialLog, from: offset)
        offset = read.offset
        if let phase = read.observations.last?.stage { bootPhase = phase }
        if read.observations.contains(where: { $0.expectsKernelReboot }) {
          sawReboot = true
          bootExpectedReboot = true
        }
        if let failure = read.observations.first(where: \.failed) {
          guard failure.code == GuestObservation.incusCrashed, !recoveredIncus else {
            throw Self.guestFailure(failure, hostRestarted: recoveredIncus)
          }
          // One host restart per start operation; a fresh boot recovered this
          // transient crash in manual retries.
          recoveredIncus = true
          try await shutDownForIncusRecovery(
            value, deadline: deadline, operationGeneration: operationGeneration)
          sawReboot = false
          attemptOffset = try GuestObservation.Parser.endOffset(store.paths.serialLog)
          offset = attemptOffset
          progress = BootProgressGuard(limit: stallLimit, size: offset)
          try await driver.start(configuration: value, paths: store.paths)
          startedAt = Date()
          continue
        }
        if !(await driver.isRunning()) {
          // VZ can report the guest stopped before the serial file receives the
          // marker emitted immediately before poweroff. Drain only this attempt.
          let drainDeadline = min(deadline, ContinuousClock.now.advanced(by: .seconds(15)))
          var drainedFailure: GuestObservation?
          while !sawReboot && drainedFailure == nil && ContinuousClock.now < drainDeadline {
            try Task.checkCancellation()
            guard generation == operationGeneration, state == .starting else {
              throw CancellationError()
            }
            guard ContinuousClock.now < deadline else { break }
            let end = try GuestObservation.Parser.endOffset(store.paths.serialLog)
            if offset < attemptOffset { offset = attemptOffset }
            if offset >= end {
              try await Task.sleep(for: .milliseconds(50))
              continue
            }
            let again = try GuestObservation.Parser.read(url: store.paths.serialLog, from: offset)
            if again.offset <= offset {
              try await Task.sleep(for: .milliseconds(50))
              continue
            }
            offset = again.offset
            if again.observations.contains(where: \.expectsKernelReboot) {
              sawReboot = true
              bootExpectedReboot = true
            }
            if let phase = again.observations.last?.stage { bootPhase = phase }
            drainedFailure = again.observations.first(where: \.failed)
          }
          if !sawReboot, let drainedFailure {
            throw Self.guestFailure(drainedFailure, hostRestarted: recoveredIncus)
          }
          if sawReboot && !restarted {
            try RebootAllowanceStore.consume(paths: store.paths)
            try Task.checkCancellation()
            guard generation == operationGeneration, state == .starting else {
              throw CancellationError()
            }
            guard ContinuousClock.now < deadline else {
              throw RuntimeError(
                .timeout, "Incus readiness timed out before the expected kernel restart")
            }
            restarted = true
            sawReboot = false
            bootPhase = "expected_reboot"
            attemptOffset = try GuestObservation.Parser.endOffset(store.paths.serialLog)
            offset = attemptOffset
            try await driver.start(configuration: value, paths: store.paths)
            startedAt = Date()
            continue
          }
          if sawReboot && restarted {
            throw RuntimeError(
              .unavailable,
              "The guest requested another kernel restart after the fresh-bootstrap allowance was consumed. The runtime was not deleted."
            )
          }
          throw RuntimeError(
            .unavailable, "Guest exited before Incus became ready; inspect serial.log")
        }
        if let health = try? await driver.health(), health.protocolVersion == 1 {
          try Task.checkCancellation()
          guard generation == operationGeneration else { throw CancellationError() }
          return health
        }
        progress.observe(
          read.observations, size: try GuestObservation.Parser.endOffset(store.paths.serialLog))
        if progress.stalled() { throw Self.stalled(phase: bootPhase, after: stallLimit) }
        try await Task.sleep(for: .milliseconds(500))
      }
    }
  }
  /// Shuts the guest down for the single host restart after `incus_crashed`:
  /// graceful first so OpenRC exports storage, forced only after a bounded wait.
  private func shutDownForIncusRecovery(
    _ value: RuntimeConfiguration, deadline: ContinuousClock.Instant, operationGeneration: UInt64
  ) async throws {
    bootPhase = "incus_recovery"
    logger.notice("Guest reported incus_crashed; restarting the guest once")
    let graceful = min(
      deadline, ContinuousClock.now.advanced(by: .seconds(min(value.shutdownTimeoutSeconds, 60))))
    var requested = true
    do { try await driver.requestStop() } catch { requested = false }
    while requested, await driver.isRunning(), ContinuousClock.now < graceful {
      try Task.checkCancellation()
      guard generation == operationGeneration, state == .starting else {
        throw CancellationError()
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    try Task.checkCancellation()
    guard generation == operationGeneration, state == .starting else { throw CancellationError() }
    if await driver.isRunning() {
      logger.notice("Graceful guest shutdown did not finish; forcing stop for Incus recovery")
      try await driver.forceStop()
    }
    try Task.checkCancellation()
    guard generation == operationGeneration, state == .starting else { throw CancellationError() }
    guard ContinuousClock.now < deadline else {
      throw RuntimeError(
        .timeout,
        "Incus readiness timed out while restarting the guest after an Incus crash. Disks and Incus data were kept."
      )
    }
  }

  private func stopLocked(force: Bool) async throws -> RuntimeStatus {
    let value = try config()
    guestHealth = nil
    if !(await driver.isRunning()) {
      state = .stopped
      startedAt = nil
      return snapshot()
    }
    state = .stopping
    do {
      if force {
        try await driver.forceStop()
      } else {
        try await driver.requestStop()
        let deadline = ContinuousClock.now.advanced(by: .seconds(value.shutdownTimeoutSeconds))
        while await driver.isRunning() {
          guard ContinuousClock.now < deadline else {
            throw RuntimeError(
              .timeout, "Graceful shutdown timed out; explicitly force stop if required")
          }
          try await Task.sleep(for: .milliseconds(100))
        }
      }
      state = .stopped
      startedAt = nil
      lastError = nil
      return snapshot()
    } catch {
      state = .failed
      lastError = error.localizedDescription
      throw error
    }
  }
  private func refresh() async {
    guard state == .ready, !mutationActive else { return }
    let observedGeneration = generation
    let running = await driver.isRunning()
    // A cancelled caller, such as the events refresh when its last reader leaves, observed
    // nothing: a health check that ends in cancellation does not fail the runtime.
    guard state == .ready, !mutationActive, generation == observedGeneration,
      !Task.isCancelled
    else { return }
    if !running {
      state = .failed
      lastError = "Guest exited unexpectedly"
      guestHealth = nil
      startedAt = nil
    } else {
      let live = try? await driver.health()
      guard state == .ready, !mutationActive, generation == observedGeneration,
        !Task.isCancelled
      else { return }
      if let live, live.protocolVersion == 1, live.servesFlowRelay {
        // A guest can report a field later than its first ready, such as its Incus package.
        if live != guestHealth { recordReady(live) }
        guestHealth = live
      } else {
        state = .failed
        guestHealth = nil
        lastError =
          live?.protocolVersion == 1
          ? Self.legacyGuestBridge : "Guest health unavailable; stop/start to recover"
      }
    }
  }
  private func snapshot() -> RuntimeStatus {
    RuntimeStatus(
      state: state, incusSocket: store.paths.incusSocket.path,
      exosSocket: store.paths.exosSocket.path, lastError: lastError,
      uptimeSeconds: startedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0,
      upgradeAvailable: upgradeAvailable(), exos: exosStatus())
  }

  /// A corrupt or unreadable record is treated as unknown: start then boots and probes.
  private func recordedGuest() -> GuestRecord? {
    do {
      return try GuestRecordStore.loadGuest(paths: store.paths)
    } catch {
      logger.error("Guest record is unreadable: \(error.localizedDescription, privacy: .public)")
      return nil
    }
  }

  /// Whether the state's recorded guest differs from the installed package's appliance or
  /// payload. Nil when nothing was recorded yet. A guest that predates identity reporting
  /// has no payload revision and is always older than this one.
  private func upgradeAvailable() -> Bool? {
    guard configuration != nil, let record = recordedGuest() else { return nil }
    return record.payloadRevision != payloadRevision || record.applianceId != catalog.id
  }

  /// Writes the daemon-owned guest and storage identity records for a guest that answered
  /// health. Failures are logged and never fail readiness: the post-boot probe still guards
  /// an unknown or stale record.
  private func recordReady(_ health: GuestHealth) {
    do {
      try writeReadyRecords(health)
    } catch {
      logger.error("Cannot record guest identity: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// The guest and storage identity records for a guest that answered health.
  private func writeReadyRecords(_ health: GuestHealth) throws {
    let paths = store.paths
    do {
      let previous = recordedGuest()
      let journalCatalog = (try? BootstrapStore.loadJournal(paths.directory))?.catalogID
      let record = GuestRecordStore.observe(
        health, previous: previous,
        catalogPackage: GuestRecordStore.catalogPackage(
          catalogID: health.applianceId ?? journalCatalog, catalog: catalog),
        macusPackage: macusPackage)
      if record != previous { try GuestRecordStore.saveGuest(record, paths: paths) }
      if case .conflict(let recorded, let reported) = try GuestRecordStore.recordStorage(
        health, paths: paths)
      {
        logger.error(
          "Guest reports pool \(reported, privacy: .public), but this state records pool \(recorded, privacy: .public); the record was kept"
        )
      }
    }
  }

  /// Stops a booted guest this host cannot serve: graceful only, within the shutdown timeout.
  /// It is never forced, so a guest that does not stop is reported as still running.
  private func stopIncompatibleGuest(
    _ value: RuntimeConfiguration, reason: String, operationGeneration: UInt64
  ) async throws -> RuntimeError {
    bootPhase = "incompatible_guest"
    logger.notice("Guest is incompatible with this host; requesting a graceful stop")
    let deadline = ContinuousClock.now.advanced(by: .seconds(value.shutdownTimeoutSeconds))
    var requested = true
    do { try await driver.requestStop() } catch { requested = false }
    while requested, await driver.isRunning(), ContinuousClock.now < deadline {
      try Task.checkCancellation()
      guard generation == operationGeneration, state == .starting else {
        throw CancellationError()
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard !(await driver.isRunning()) else {
      return RuntimeError(
        .unavailable,
        "\(reason) The guest did not stop gracefully within \(value.shutdownTimeoutSeconds) s and is still running. Run macus runtime stop --force, then macus runtime upgrade. Runtime data was kept."
      )
    }
    startedAt = nil
    return RuntimeError(
      .unavailable,
      "\(reason) The guest was stopped gracefully. \(Self.upgradeRemedy); runtime data was kept.")
  }
}
