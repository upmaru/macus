import Foundation
import Testing

@testable import Macus

/// Lists that no image can have, for the manifest, draft pins and health.
nonisolated(unsafe) let malformedStateVersions: [Any] = [
  [String: Int](), ["exos": 1], ["keys": 1], ["exos": 0, "keys": 1], ["exos": -1, "keys": 1],
  ["exos": 1_000_000_000, "keys": 1], ["exos": "1", "keys": 1], ["exos": 1.5, "keys": 1],
  ["exos": 1, "keys": 1, "incus": 1], ["exos": 1, "keys": 1, "exos-seed": 1],
  ["exos": 1, "keys": 1, "exos-": 1], ["exos": 1, "keys": 1, "exos-Incus": 1],
  ["exos": 1, "keys": 1, "exos-a\n": 1],
  ["exos": 1, "keys": 1, "exos-" + String(repeating: "a", count: 27): 1], ["exos", "keys"],
  "exos=1",
]

private let first = ["exos": 1, "keys": 1, "exos-incus": 1]
/// Converts the journal and has no provider any more.
private let second = ["exos": 2, "keys": 1]
private let both = ["exos": 2, "keys": 1, "exos-incus": 1]

private func health(
  _ appliance: String = "older", payload: String = oldRevision, image: [String: Int]? = nil,
  pool: [String: Int]? = nil, guid: String = poolGuid
) -> GuestHealth {
  var health = upgradeHealth(guid: guid, payload: payload, appliance: appliance)
  health.exos = GuestExos(
    relayVersion: FlowRelayProtocol.version, router: "unavailable",
    seed: GuestExosSeed(state: "absent"), imageVersions: image, stateVersions: pool)
  return health
}

private func storageRecord(_ paths: RuntimePaths) throws -> StorageIdentityRecord {
  try #require(try GuestRecordStore.loadStorageIdentity(paths: paths))
}

@discardableResult
private func observe(_ paths: RuntimePaths, pool: [String: Int]? = nil) throws
  -> StorageIdentityRecord
{
  _ = try GuestRecordStore.recordStorage(health(pool: pool), paths: paths)
  return try storageRecord(paths)
}

private func raise(_ paths: RuntimePaths, to image: [String: Int]) throws {
  try GuestRecordStore.raiseStateVersions(to: image, health: health(image: image), paths: paths)
}

// MARK: Health and manifest

private func decodedExos(_ fields: [String: Any]) throws -> GuestExos {
  var exos: [String: Any] = ["relay_version": 1, "router": "available"]
  exos.merge(fields) { $1 }
  let body: [String: Any] = [
    "protocol_version": 1, "incus_version": "7", "api_extensions": [String](), "kvm": true,
    "exos": exos,
  ]
  return try #require(
    try GuestHealthProbe.decode(JSONSerialization.data(withJSONObject: body)).exos)
}

@Test func healthGivesBothListsOfStateVersions() throws {
  let absent = try decodedExos(["state": "absent"])
  #expect(absent.imageVersions == nil && absent.stateVersions == nil)
  let ready = try decodedExos([
    "image_versions": second, "state_versions": both, "checkpoint_key": ["state": "absent"],
  ])
  #expect(ready.imageVersions == second && ready.stateVersions == both)
  // An image with a list that nobody can use is not an image without one.
  #expect(try decodedExos(["checkpoint_key": ["state": "absent"]]).imageVersions == [:])
  for value in [["exos": 0], ["other": 1], "exos=1", NSNull()] as [Any] {
    let malformed = try decodedExos(["image_versions": value, "state_versions": value])
    #expect(malformed.imageVersions == [:] && malformed.stateVersions == nil)
    #expect(malformed.servesRelay)
  }
}

@Test func manifestCarriesTheStateVersionsOfItsCatalogEntry() async throws {
  let cache = URL(fileURLWithPath: "/private/tmp/macus-state-\(UUID().uuidString.prefix(8))")
  try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: cache) }
  let image = Data("image".utf8)
  try image.write(to: cache.appendingPathComponent("root.raw"))
  var entry = ApplianceCatalogEntry.current
  entry.rawSHA256 = GuestImageManager.digestData(image)
  // The same image again, with other versions each time: the cached manifest is not reused.
  for versions in [nil, first, second, nil] {
    entry.exosStateVersions = versions
    let url = try await SeedPreparation.prepare(
      entry: entry, cache: cache, runner: ProcessCommandRunner(), timeout: 30, environment: [:])
    let data = try Data(contentsOf: url)
    #expect(
      try JSON.decoder().decode(ApplianceManifest.self, from: data).exosStateVersions == versions)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect((object["exos_state_versions"] != nil) == (versions != nil))
    _ = try GuestImageManager.verify(manifestURL: url)
    for malformed in malformedStateVersions where versions == nil {
      var changed = object
      changed["exos_state_versions"] = malformed
      try JSONSerialization.data(withJSONObject: changed).write(to: url)
      #expect(throws: (any Error).self) { try GuestImageManager.verify(manifestURL: url) }
    }
    try data.write(to: url)
  }
}

// MARK: The record

@Test func stateVersionsOnlyRiseAndNamesStay() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let paths = fixture.paths
  // A new data disk: nothing is known to be missing.
  #expect(try observe(paths).stateVersions == nil)
  #expect(try storageRecord(paths).stateVersionsUnknown == nil && !exists(paths.newDataDisk))
  try raise(paths, to: first)
  #expect(try storageRecord(paths).stateVersions == first)
  let written = try FileIdentity.of(paths.storageIdentity)
  try raise(paths, to: first)
  #expect(try FileIdentity.of(paths.storageIdentity) == written)
  // Raised, and the provider that the new image dropped stays.
  try raise(paths, to: second)
  #expect(try storageRecord(paths).stateVersions == both)
  // An older image, and health without and with lower versions, change nothing.
  try raise(paths, to: first)
  try observe(paths)
  try observe(paths, pool: first)
  #expect(try storageRecord(paths).stateVersions == both)
  // The pool knows more.
  try observe(paths, pool: ["exos": 3, "keys": 1, "exos-other": 4])
  #expect(
    try storageRecord(paths).stateVersions
      == ["exos": 3, "keys": 1, "exos-incus": 1, "exos-other": 4])
  #expect(try storageRecord(paths).stateVersionsUnknown == nil)
}

@Test func recordOfAnEarlierMacusHasNoVersionsAndIsKnown() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  // Written before this field existed, for a runtime that had no marker either.
  try FileManager.default.removeItem(at: fixture.paths.newDataDisk)
  try PrivateFile.write(
    Data(
      #"{"backend":"zfs","layout":"zfs-v1","pool_guid":"\#(poolGuid)","schema_version":1,"source":"health"}"#
        .utf8), to: fixture.paths.storageIdentity)
  let record = try observe(fixture.paths)
  #expect(record.stateVersions == nil && record.stateVersionsUnknown == nil)
  try raise(fixture.paths, to: first)
  #expect(try storageRecord(fixture.paths).stateVersions == first)
  #expect(try storageRecord(fixture.paths).stateVersionsUnknown == nil)
}

@Test(arguments: [
  nil, "", "not json", #"{"schema_version":1}"#,
  #"{"backend":"zfs","layout":"zfs-v1","pool_guid":"1234567890","schema_version":1,"source":"health","state_versions":{"exos":0}}"#,
]) func lostOrDamagedRecordIsUnknownUntilThePoolReportsItsOwn(damaged: String?) throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let paths = fixture.paths
  try observe(paths)
  try raise(paths, to: both)
  if let damaged {
    try Data(damaged.utf8).write(to: paths.storageIdentity)
  } else {
    try FileManager.default.removeItem(at: paths.storageIdentity)
  }
  var record = try observe(paths)
  #expect(record.stateVersions == nil && record.stateVersionsUnknown == true)
  // Sending a seed does not make it known.
  try raise(paths, to: second)
  record = try observe(paths)
  #expect(record.stateVersions == second && record.stateVersionsUnknown == true)
  record = try observe(paths, pool: both)
  #expect(record.stateVersions == both && record.stateVersionsUnknown == nil)
}

@Test func damagedRecordOfANewDataDiskIsUnknownToo() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  // A record exists, so it was written, although the marker is still there.
  try Data("{".utf8).write(to: fixture.paths.storageIdentity)
  #expect(try observe(fixture.paths).stateVersionsUnknown == true)
}

@Test(arguments: [
  #""schema_version":1,"state_versions":{"exos":0}"#,
  #""schema_version":1,"state_versions":"exos""#, #""schema_version":"one""#,
]) func damagedRecordStillProtectsItsPool(damage: String) throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let paths = fixture.paths
  func damaged(_ pool: String) -> Data {
    Data(
      #"{"backend":"zfs","layout":"zfs-v1","pool_guid":"\#(pool)","source":"health",\#(damage)}"#
        .utf8)
  }
  try damaged("1").write(to: paths.storageIdentity)
  #expect(
    try GuestRecordStore.recordStorage(health(), paths: paths)
      == .conflict(recorded: "1", reported: poolGuid))
  #expect(throws: RuntimeError.self) { try raise(paths, to: first) }
  #expect(try Data(contentsOf: paths.storageIdentity) == damaged("1"))
  // The record of this pool is made new, with versions that nobody knows.
  try damaged(poolGuid).write(to: paths.storageIdentity)
  #expect(try observe(paths).stateVersionsUnknown == true)
}

@Test func recordThatMustNotBeReplacedStopsTheRaise() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let paths = fixture.paths
  // From a later Macus, or about another pool.
  for text in [
    #"{"schema_version":2,"pools":[]}"#,
    #"{"backend":"zfs","layout":"zfs-v1","pool_guid":"1","schema_version":1,"source":"health"}"#,
  ] {
    try Data(text.utf8).write(to: paths.storageIdentity)
    #expect(throws: RuntimeError.self) { try raise(paths, to: first) }
    #expect(try Data(contentsOf: paths.storageIdentity) == Data(text.utf8))
  }
  // No pool to write it for.
  try FileManager.default.removeItem(at: paths.storageIdentity)
  let ext4 = GuestHealth(
    incusVersion: "7", apiExtensions: [], kvm: true, storage: GuestStorageIdentity(backend: "ext4"))
  #expect(throws: RuntimeError.self) {
    try GuestRecordStore.raiseStateVersions(to: first, health: ext4, paths: paths)
  }
  #expect(!exists(paths.storageIdentity))
}

// MARK: Before a seed

/// A guest that writes down what the record of the Mac said when each seed arrived.
private actor SeedVM: VirtualMachineDriver {
  /// `held` keeps the request open until the Mac ends it.
  enum Answer { case installed, lost, held }
  let machine = UpgradeVM()
  let paths: RuntimePaths
  var answer = Answer.installed
  /// The versions on disk when the seed port was opened, once for each seed.
  var recorded: [[String: Int]?] = []
  var seeds: [Data] = []
  init(_ paths: RuntimePaths) { self.paths = paths }
  func set(answer: Answer) { self.answer = answer }
  func capabilities() async -> HostCapabilities { await machine.capabilities() }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    try await machine.start(configuration: configuration, paths: paths)
  }
  func requestStop() async throws { try await machine.requestStop() }
  func forceStop() async throws { try await machine.forceStop() }
  func isRunning() async -> Bool { await machine.isRunning() }
  func health() async throws -> GuestHealth { try await machine.health() }
  func openStream(port: UInt32) async throws -> GuestStream {
    guard port == ExosSeedDelivery.port else { throw RuntimeError(.unavailable, "No such port") }
    recorded.append(try GuestRecordStore.loadStorageIdentity(paths: paths)?.stateVersions)
    let (host, guest) = try socketPair()
    let answer = self.answer
    Thread.detachNewThread {
      var received = Data()
      while received.range(of: seed) == nil, let chunk = try? guest.read(), !chunk.isEmpty {
        received.append(chunk)
      }
      if received.range(of: seed) != nil {
        let done = DispatchSemaphore(value: 0)
        Task {
          await self.arrived(seed)
          done.signal()
        }
        done.wait()
      }
      if answer == .installed {
        try? guest.write(httpMessage(headers: [], body: Data(#"{"state":"installed"}"#.utf8)))
      }
      if answer == .held { while let chunk = try? guest.read(), !chunk.isEmpty {} }
      guest.shutdown()
    }
    return GuestStream(socket: host) {}
  }
  private func arrived(_ seed: Data) { seeds.append(seed) }
}

private let seed = Data("made-for-this-test".utf8)

/// A state with `first` on its data disk, and an entry whose image has `second`.
private struct SeedFixture {
  let base: UpgradeFixture
  let driver: SeedVM
  var entry: ApplianceCatalogEntry
  var paths: RuntimePaths { base.paths }

  init(recorded: [String: Int]? = first) async throws {
    base = try UpgradeFixture()
    try base.record()
    if let recorded { try raise(base.paths, to: recorded) }
    driver = SeedVM(base.paths)
    entry = base.entry
    entry.exosStateVersions = second
    await driver.machine.set(target(image: second))
  }
  func target(image: [String: Int]?, pool: [String: Int]? = nil) -> GuestHealth {
    health(entry.id, payload: base.targetPayload, image: image, pool: pool)
  }
  func service(inventory: FakeInventory = FakeInventory(), hook: UpgradeHook? = nil) throws
    -> RuntimeService
  {
    try RuntimeService(
      driver: driver, store: StateStore(paths: paths), stallLimit: .seconds(300), catalog: entry,
      payloadRevision: base.targetPayload, macusPackage: "test", volume: TestVolume(),
      upgradeHook: hook, inventory: inventory)
  }
  func started() async throws -> RuntimeService {
    let service = try service()
    #expect(try await service.start().state == .ready)
    return service
  }
  /// Nothing was sent, and the record is as it was.
  func expectNoSeed(_ versions: [String: Int]? = first) async throws {
    #expect(await driver.recorded.isEmpty)
    #expect(await driver.seeds.isEmpty)
    #expect(try storageRecord(paths).stateVersions == versions)
  }
  /// The manifest that the running root was made from.
  func writeManifest(id: String, _ versions: [String: Int]?) throws {
    var manifest = ApplianceManifest(
      schemaVersion: 1, id: id, architecture: "arm64", rootDisk: "root.raw", sha256: "",
      vsockProtocol: 1)
    manifest.exosStateVersions = versions
    try JSON.encoder().encode(manifest).write(
      to: URL(fileURLWithPath: base.base.configuration.applianceManifestPath))
  }
  func clean() { base.clean() }
}

@Test func recordIsRaisedBeforeTheSeedIsSent() async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  let service = try await fixture.started()
  // Being ready is not enough to raise it.
  #expect(try storageRecord(fixture.paths).stateVersions == first)
  #expect(try await service.deliverExosSeed(seed).state == "installed")
  #expect(await fixture.driver.recorded == [both])
  #expect(await fixture.driver.seeds == [seed])
  // Later health has the record of the pool, which another Mac state could have raised.
  await fixture.driver.machine.set(
    fixture.target(image: second, pool: ["exos": 2, "keys": 1, "exos-incus": 5]))
  _ = await service.status()
  #expect(
    try storageRecord(fixture.paths).stateVersions == ["exos": 2, "keys": 1, "exos-incus": 5])
}

@Test func imageWithoutStateLeavesTheRecordAsItIs() async throws {
  var fixture = try await SeedFixture()
  defer { fixture.clean() }
  fixture.entry.exosStateVersions = nil
  await fixture.driver.machine.set(fixture.target(image: nil))
  let service = try await fixture.started()
  #expect(try await service.deliverExosSeed(seed).state == "installed")
  #expect(await fixture.driver.recorded == [first])
  #expect(try storageRecord(fixture.paths).stateVersions == first)
}

@Test func recordThatCannotBeWrittenKeepsTheSeedOnTheMac() async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  let service = try await fixture.started()
  let runtime = fixture.paths.runtimeDirectory.path
  #expect(chmod(runtime, 0o500) == 0)
  let refused = await #expect(throws: RuntimeError.self) {
    try await service.deliverExosSeed(seed)
  }
  #expect(chmod(runtime, 0o700) == 0)
  #expect(refused?.message.contains("could not be recorded on this Mac") == true)
  #expect(refused?.message.contains("/") == false)
  try await fixture.expectNoSeed()
  // The runtime is as ready as before, and the next try succeeds.
  #expect(await service.status().state == .ready)
  #expect(try await service.deliverExosSeed(seed).state == "installed")
  #expect(await fixture.driver.recorded == [both])
}

@Test(arguments: [nil, [:], first, ["exos": 3, "keys": 1], ["exos": 2, "keys": 1, "exos-new": 1]])
func imageThatDiffersFromItsCatalogEntryGetsNoSeed(image: [String: Int]?) async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  await fixture.driver.machine.set(fixture.target(image: image))
  let service = try await fixture.started()
  let refused = await #expect(throws: RuntimeError.self) {
    try await service.deliverExosSeed(seed)
  }
  #expect(refused?.message.contains("catalog entry") == true)
  try await fixture.expectNoSeed()
  #expect(await service.status().state == .ready)
}

/// After an update of Macus the running root is older than the installed catalog entry.
@Test func olderRootIsComparedWithTheManifestItWasMadeFrom() async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  await fixture.driver.machine.set(health(image: first))
  let service = try await fixture.started()
  // No manifest, that of another image, and one with other versions.
  await #expect(throws: RuntimeError.self) { try await service.deliverExosSeed(seed) }
  for (id, versions) in [("other", first), ("older", second), ("older", nil)] {
    try fixture.writeManifest(id: id, versions)
    await #expect(throws: RuntimeError.self) { try await service.deliverExosSeed(seed) }
  }
  try await fixture.expectNoSeed()
  try fixture.writeManifest(id: "older", first)
  #expect(try await service.deliverExosSeed(seed).state == "installed")
  #expect(await fixture.driver.recorded == [first])
}

@Test func lostRecordIsUnknownOnDiskBeforeTheSeedIsSent() async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  let service = try await fixture.started()
  try FileManager.default.removeItem(at: fixture.paths.storageIdentity)
  #expect(try await service.deliverExosSeed(seed).state == "installed")
  #expect(await fixture.driver.recorded == [second])
  #expect(try storageRecord(fixture.paths).stateVersionsUnknown == true)
  await fixture.driver.machine.set(fixture.target(image: second, pool: both))
  _ = await service.status()
  #expect(try storageRecord(fixture.paths).stateVersions == both)
  #expect(try storageRecord(fixture.paths).stateVersionsUnknown == nil)
}

private final class ServiceBox: @unchecked Sendable {
  var service: RuntimeService?
  var refused = false
}

/// The upgrade has read the record by then, and the old root still runs.
@Test func noSeedIsSentWhileAnotherOperationRuns() async throws {
  let fixture = try await SeedFixture(recorded: nil)
  defer { fixture.clean() }
  try fixture.writeManifest(id: "older", first)
  await fixture.driver.machine.set(health(image: first))
  let box = ServiceBox()
  let inventory = FakeInventory(onRead: {
    guard let service = box.service, !box.refused else { return }
    do { _ = try await service.deliverExosSeed(seed) } catch { box.refused = true }
  })
  let service = try fixture.service(inventory: inventory)
  _ = try await service.start()
  let id = try await stage(fixture)
  await fixture.driver.machine.setAfterBoot(fixture.target(image: second))
  box.service = service
  _ = try await service.upgrade(stagingID: id)
  #expect(box.refused)
  try await fixture.expectNoSeed(nil)
}

/// A seed that is on its way when an upgrade starts goes to the old root, whose versions are
/// recorded by then. So the upgrade reads what this seed can lead to.
@Test func upgradeThatStartsDuringADeliveryReadsTheRaisedRecord() async throws {
  let fixture = try await SeedFixture(recorded: nil)
  defer { fixture.clean() }
  try fixture.writeManifest(id: "older", first)
  await fixture.driver.machine.set(health(image: first))
  await fixture.driver.set(answer: .held)
  let paths = fixture.paths
  let read = LockedRecord()
  let inventory = FakeInventory(onRead: {
    read.set(try? GuestRecordStore.loadStorageIdentity(paths: paths))
  })
  let service = try fixture.service(inventory: inventory)
  _ = try await service.start()
  #expect(try storageRecord(paths).stateVersions == nil)
  let delivery = Task { try await service.deliverExosSeed(seed) }
  while await fixture.driver.seeds.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
  let id = try await stage(fixture)
  await fixture.driver.machine.setAfterBoot(fixture.target(image: second))
  _ = try await service.upgrade(stagingID: id)
  #expect(read.first?.stateVersions == first)
  // The upgrade ended the request, and the new root got nothing of it.
  await #expect(throws: (any Error).self) { try await delivery.value }
  #expect(await fixture.driver.recorded == [first])
  #expect(try storageRecord(paths).stateVersions == first)
}

/// The first record that an operation saw.
private final class LockedRecord: @unchecked Sendable {
  private let lock = NSLock()
  private var value: StorageIdentityRecord?
  var first: StorageIdentityRecord? { lock.withLock { value } }
  func set(_ record: StorageIdentityRecord?) { lock.withLock { value = value ?? record } }
}

@Test func upgradeNeedsTheStateVersionsOfItsCatalogEntryInTheManifest() async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  await fixture.driver.machine.set(health(image: nil))
  let service = try await fixture.started()
  let id = try await stage(fixture)
  let url = fixture.paths.applianceCache(fixture.entry.id).appendingPathComponent("manifest.json")
  var manifest = try JSON.decoder().decode(ApplianceManifest.self, from: Data(contentsOf: url))
  #expect(manifest.exosStateVersions == second)
  manifest.exosStateVersions = first
  try JSON.encoder().encode(manifest).write(to: url)
  let refused = await #expect(throws: RuntimeError.self) {
    try await service.upgrade(stagingID: id)
  }
  #expect(refused?.message.contains("manifest") == true)
  #expect(await service.status().state == .ready)
}

private func stage(_ fixture: SeedFixture) async throws -> String {
  let plan = try UpgradePlanner.plan(
    paths: fixture.paths, catalog: fixture.entry, payloadRevision: fixture.base.targetPayload,
    volume: TestVolume())
  return try await UpgradeStaging.stage(
    plan: plan, cache: fixture.paths.applianceCache(fixture.entry.id), entry: fixture.entry,
    paths: fixture.paths, runner: ProcessCommandRunner(), timeout: 30, environment: [:])
}

/// Where the daemon stops after an upgrade to an image that converts the state.
private enum StopPoint: CaseIterable { case committed, recorded, sent, answered }

@Test(arguments: StopPoint.allCases)
private func daemonThatStopsAroundTheSeedNeverLeavesTheRecordTooLow(point: StopPoint) async throws {
  let fixture = try await SeedFixture()
  defer { fixture.clean() }
  await fixture.driver.machine.set(health(image: nil))
  let service = try fixture.service(hook: { label in
    if point == .recorded, label == "state_versions_recorded" { throw UpgradeInterruption() }
  })
  _ = try await service.start()
  let id = try await stage(fixture)
  await fixture.driver.machine.setAfterBoot(fixture.target(image: second))
  _ = try await service.upgrade(stagingID: id)
  // The commit alone changes nothing: exOS has not started.
  try await fixture.expectNoSeed()
  switch point {
  case .committed: break
  case .recorded:
    await #expect(throws: UpgradeInterruption.self) { try await service.deliverExosSeed(seed) }
    #expect(await fixture.driver.seeds.isEmpty)
  case .sent:
    await fixture.driver.set(answer: .lost)
    await #expect(throws: RuntimeError.self) { try await service.deliverExosSeed(seed) }
    #expect(await fixture.driver.seeds == [seed])
  case .answered: _ = try await service.deliverExosSeed(seed)
  }
  // The daemon and its VM are gone before any health with the record of the pool.
  await fixture.driver.machine.setRunning(false)
  let expected = point == .committed ? first : both
  let again = try fixture.service()
  #expect(try storageRecord(fixture.paths).stateVersions == expected)
  _ = try await again.start()
  #expect(try storageRecord(fixture.paths).stateVersions == expected)
  await fixture.driver.set(answer: .installed)
  _ = try await again.deliverExosSeed(seed)
  #expect(await fixture.driver.recorded.allSatisfy { $0 == both })
  #expect(try storageRecord(fixture.paths).stateVersions == both)
}

// MARK: Life of the data disk

@Test func newRuntimeHasAMarkerUntilItsPoolIsRecorded() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let paths = fixture.paths
  try FileManager.default.removeItem(at: paths.runtimeDirectory)
  try FileManager.default.removeItem(at: paths.config)
  let image = Data("appliance".utf8)
  try image.write(to: paths.directory.appendingPathComponent("image.raw"))
  let manifest = ApplianceManifest(
    schemaVersion: 1, id: "older", architecture: "arm64", rootDisk: "image.raw",
    sha256: GuestImageManager.digestData(image), vsockProtocol: 1)
  try JSON.encoder().encode(manifest).write(
    to: URL(fileURLWithPath: fixture.configuration.applianceManifestPath))
  let store = StateStore(paths: paths)
  try GuestImageManager.create(configuration: fixture.configuration, store: store)
  #expect(exists(paths.newDataDisk))
  #expect(try observe(paths).stateVersionsUnknown == nil)
  #expect(!exists(paths.newDataDisk))
  // A reset removes the record with the disk.
  try raise(paths, to: first)
  try store.delete()
  #expect(!exists(paths.storageIdentity))
}
