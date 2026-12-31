import CryptoKit
import Foundation
import Testing

@testable import Macus

private let baseline = Data(#"{"revision":1}"#.utf8)
private func digest(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
private func answer(_ body: String, status: Int = 200) -> Data {
  httpMessage(status: "HTTP/1.1 \(status) Fixture", headers: [], body: Data(body.utf8))
}

/// None of these says that the appliance has the baseline that was sent.
@Test(arguments: [
  "", "[]", "{}", #"{"state":"installed"}"#,
  #"{"state":"installed","sha256":null,"report":null}"#,
  #"{"state":"installed","sha256":"DIGEST"}"#,
  #"{"state":"installed","sha256":"DIGEST","report":"active"}"#,
  #"{"state":"installed","sha256":"OTHER","report":null}"#,
  #"{"state":"missing","sha256":null,"report":null}"#,
  #"{"state":"stored","sha256":"DIGEST","report":null}"#,
  #"{"state":"unsupported","sha256":"DIGEST","report":null}"#,
  #"{"state":"installed","sha256":"DIGEST","report":null"#,
])
func unclearAnswerNeverCountsAsADelivery(text: String) async throws {
  let text = text.replacingOccurrences(of: "DIGEST", with: digest(baseline))
    .replacingOccurrences(of: "OTHER", with: digest(Data()))
  let (host, guest) = try socketPair()
  try guest.write(answer(text))
  guest.shutdownWrite()
  let refused = await #expect(throws: RuntimeError.self) {
    try await ExosPolicyDelivery.send(baseline, on: GuestStream(socket: host) {})
  }
  #expect(refused?.code == .unavailable)
  #expect(refused?.message == "The appliance gave no valid answer about the baseline for exOS")
}

@Test func answersThatTheHelperGivesAreRead() throws {
  let installed = #"{"state":"installed","sha256":"\#(digest(baseline))","report":{"a":1.50}}"#
  let policy = try #require(GuestExosPolicy(Data(installed.utf8), sent: baseline))
  #expect(policy.state == .installed && policy.body == Data(installed.utf8))
  #expect(GuestExosPolicy(Data(installed.utf8), sent: nil) == policy)
  let missing = Data(#"{"state":"missing","sha256":null,"report":null}"#.utf8)
  #expect(GuestExosPolicy(missing, sent: nil)?.state == .missing)
  #expect(GuestExosPolicy(GuestExosPolicy.unsupported.body, sent: baseline) == .unsupported)
  for digest in [String(digest(baseline).dropLast()), digest(baseline).uppercased(), "none"] {
    let text = #"{"state":"installed","sha256":"\#(digest)","report":null}"#
    #expect(GuestExosPolicy(Data(text.utf8), sent: nil) == nil)
    let absent = text.replacingOccurrences(of: "installed", with: "missing")
    #expect(GuestExosPolicy(Data(absent.utf8), sent: nil) == nil)
  }
}

/// `UpgradeVM` whose helper has no baseline and holds its answer to a question until told.
private actor HeldVM: VirtualMachineDriver {
  let machine = UpgradeVM()
  /// What the helper got on each connection to its port.
  private(set) var requests: [String] = []
  private var guests: [SocketDescriptor] = []
  private var asked: (@Sendable () async -> Void)?
  func capabilities() async -> HostCapabilities { await machine.capabilities() }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    try await machine.start(configuration: configuration, paths: paths)
  }
  func requestStop() async throws { try await machine.requestStop() }
  func forceStop() async throws { try await machine.forceStop() }
  func isRunning() async -> Bool {
    let asked = asked
    self.asked = nil
    await asked?()
    return await machine.isRunning()
  }
  func whenAskedOnce(_ action: @escaping @Sendable () async -> Void) { asked = action }
  func health() async throws -> GuestHealth { try await machine.health() }
  func openStream(port: UInt32) async throws -> GuestStream {
    guard port == ExosSeedDelivery.port else { throw RuntimeError(.unavailable, "No stream") }
    let (host, guest) = try socketPair()
    Task {
      let request = (try? await SocketIO.run { try guest.read() }) ?? Data()
      self.received(String(decoding: request, as: UTF8.self), on: guest)
    }
    return GuestStream(socket: host) {}
  }
  private func received(_ request: String, on guest: SocketDescriptor) {
    requests.append(request)
    guests.append(guest)
  }
  /// Answers the latest request, or closes its connection without an answer.
  func reply(_ body: String?) throws {
    let guest = guests.removeLast()
    if let body { try guest.write(answer(body)) }
    guest.shutdown()
  }
  func waitForRequests(_ count: Int) async throws {
    while requests.count < count { try await Task.sleep(for: .milliseconds(5)) }
  }
}

private let nothing = #"{"state":"missing","sha256":null,"report":null}"#

private func heldRuntime(_ fixture: UpgradeFixture) async throws -> (
  service: RuntimeService, driver: HeldVM
) {
  try fixture.record()
  let driver = HeldVM()
  var health = upgradeHealth(payload: oldRevision, appliance: "alpine-3.24.2-lts-1")
  health.exos = GuestExos(
    relayVersion: FlowRelayProtocol.version, router: "unavailable",
    seed: GuestExosSeed(state: "absent"))
  await driver.machine.set(health)
  let service = try RuntimeService(
    driver: driver, store: StateStore(paths: fixture.paths), stallLimit: .seconds(300),
    catalog: fixture.entry, payloadRevision: fixture.targetPayload, macusPackage: "test",
    volume: TestVolume())
  #expect(try await service.start().state == .ready)
  return (service, driver)
}

/// The baseline may be there then. The server has to ask, and the daemon does not try again.
@Test func deliveryWithoutAnAnswerIsAnErrorAndIsNotRepeated() async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  let (service, driver) = try await heldRuntime(fixture)
  let delivery = Task { try await service.deliverExosPolicy(baseline) }
  try await driver.waitForRequests(1)
  try await driver.reply(nothing)
  try await driver.waitForRequests(2)
  try await driver.reply(nil)
  let failed = await #expect(throws: RuntimeError.self) { try await delivery.value }
  #expect(failed?.code == .unavailable)
  let requests = await driver.requests
  #expect(requests.map { String($0.prefix(12)) } == ["GET /policy ", "PUT /policy "])
  #expect(await service.status().state == .ready)
}

/// Every connection checks this for itself, because the question and the delivery are two.
@Test func resetThatStartsBetweenTheQuestionAndTheDeliveryStopsTheDelivery() async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  let (service, driver) = try await heldRuntime(fixture)
  let delivery = Task { try await service.deliverExosPolicy(baseline) }
  try await driver.waitForRequests(1)
  // The reset has begun and asks whether the VM runs. The helper answers only now.
  await driver.whenAskedOnce {
    try? await driver.reply(nothing)
    _ = await delivery.result
  }
  let reset = await #expect(throws: RuntimeError.self) { try await service.delete(confirm: true) }
  #expect(reset?.code == .conflict)
  let refused = await #expect(throws: RuntimeError.self) { try await delivery.value }
  #expect(refused?.message == "The runtime is not ready")
  #expect(await driver.requests.count == 1)
}
