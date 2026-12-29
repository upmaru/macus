import Foundation
import Testing

@testable import Macus

/// `UpgradeVM` that sends a list each time the daemon asks it to stop, to boot or whether it
/// runs, which is while an operation is under way.
private actor AccessVM: VirtualMachineDriver {
  let machine = UpgradeVM()
  private var attempt: (@Sendable (String) async -> Void)?
  private(set) var opened: [UInt32] = []
  func during(_ attempt: (@Sendable (String) async -> Void)?) { self.attempt = attempt }
  func capabilities() async -> HostCapabilities { await machine.capabilities() }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    try await machine.start(configuration: configuration, paths: paths)
    await attempt?("start")
  }
  func requestStop() async throws {
    await attempt?("stop")
    try await machine.requestStop()
  }
  func forceStop() async throws { try await machine.forceStop() }
  func isRunning() async -> Bool {
    await attempt?("running")
    return await machine.isRunning()
  }
  func openStream(port: UInt32) async throws -> GuestStream {
    opened.append(port)
    throw RuntimeError(.unavailable, "No stream in fake")
  }
  func health() async throws -> GuestHealth { try await machine.health() }
}

/// What the daemon said to each list, and in what moment.
private actor Attempts {
  private(set) var moments: [String] = []
  private(set) var answers: Set<String> = []
  func send(to service: RuntimeService, _ moment: String) async {
    moments.append(moment)
    do {
      _ = try await service.deliverIncusAccess(Data("v1.a.b".utf8))
      answers.insert("taken")
    } catch { answers.insert(error.localizedDescription) }
  }
  func take() -> (moments: [String], answers: Set<String>) {
    defer { (moments, answers) = ([], []) }
    return (moments, answers)
  }
}

private final class AttemptedService: @unchecked Sendable { var value: RuntimeService? }

private func accessHealth(_ payload: String, _ appliance: String) -> GuestHealth {
  var health = upgradeHealth(payload: payload, appliance: appliance)
  health.exos = GuestExos(
    relayVersion: FlowRelayProtocol.version, router: "unavailable",
    incusAccess: GuestIncusAccess(state: "waiting"))
  return health
}

/// A list that arrived in one of these moments could reach a root that is not committed yet.
@Test func noListIsSentWhileAnUpgradeARollbackOrAResetRuns() async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  try fixture.record()
  let driver = AccessVM()
  await driver.machine.set(accessHealth(oldRevision, "alpine-3.24.2-lts-1"))
  let attempts = Attempts()
  let box = AttemptedService()
  let service = try RuntimeService(
    driver: driver, store: StateStore(paths: fixture.paths), stallLimit: .seconds(300),
    catalog: fixture.entry, payloadRevision: fixture.targetPayload, macusPackage: "test",
    volume: TestVolume(),
    inventory: FakeInventory(onRead: {
      if let service = box.value { await attempts.send(to: service, "inventory") }
    }))
  let refused: Set = ["The runtime is not ready"]
  await attempts.send(to: service, "stopped")
  #expect(await attempts.take().answers == refused)
  #expect(try await service.start().state == .ready)
  // Between operations it goes to the guest.
  await attempts.send(to: service, "ready")
  #expect(await attempts.take().answers == ["No stream in fake"])
  #expect(await driver.opened == [ExosSeedDelivery.port])

  box.value = service
  await driver.during { await attempts.send(to: service, $0) }
  let id = try await fixture.stage(fixture.plan())
  await driver.machine.setAfterBoot(accessHealth(fixture.targetPayload, fixture.entry.id))
  let backup = try await service.upgrade(stagingID: id).backupId
  let upgrade = await attempts.take()
  // The names are read on the old root and on the new one, which is not committed then.
  #expect(upgrade.moments.filter { $0 == "inventory" }.count == 2)
  #expect(Set(upgrade.moments) == ["inventory", "start", "stop", "running"])
  #expect(upgrade.answers == refused)

  #expect(await service.status().state == .ready)
  _ = await attempts.take()
  await #expect(throws: RuntimeError.self) { try await service.delete(confirm: true) }
  #expect(await attempts.take() == (["running"], refused))

  _ = try await service.rollback(backupID: backup, discardDataSinceUpgrade: false)
  let rollback = await attempts.take()
  #expect(rollback.moments.contains("stop") && rollback.answers == refused)

  #expect(try await service.delete(confirm: true).state == .absent)
  #expect(await attempts.take() == (["running"], refused))
}

/// The gateway publishes runtime health to every token that may look.
@Test(arguments: [
  ("ready", String?.none, "ready", String?.none), ("refused", "not_valid", "refused", "not_valid"),
  ("refused", "https://127.0.0.2:18443", "refused", nil), ("refused", "Builds", "refused", nil),
  ("project builds", nil, "unavailable", nil), ("", "", "unavailable", nil),
])
func publishedAccessIsOneWordAndItsReason(
  state: String, reason: String?, published: String, publishedReason: String?
) {
  #expect(
    GuestIncusAccess(state: state, reason: reason).published
      == ExosIncusAccess(state: published, reason: publishedReason))
}

@Test(arguments: [
  (#""incus_access":{"state":"ready","revision":3,"projects":["agents"],"later":1}"#, "ready"),
  (#""incus_access":{"state":"ready","revision":"three"}"#, "unavailable"),
  (#""incus_access":7"#, "unavailable"), (#""incus_access":{}"#, "unavailable"),
  (#""state":"absent""#, nil),
])
func unreadableAccessNeverHidesTheRestOfExos(field: String, state: String?) throws {
  let body =
    #"{"protocol_version":1,"incus_version":"7.0.1","api_extensions":[],"kvm":true,"exos":{"relay_version":1,"router":"available","seed":{"state":"absent"},\#(field)}}"#
  let exos = try #require(try GuestHealthProbe.decode(Data(body.utf8)).exos)
  #expect(exos.servesRelay && exos.seed?.state == "absent")
  #expect(exos.incusAccess?.state == state)
}
