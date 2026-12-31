import Foundation
import Testing

@testable import Macus

/// A guest whose report of exOS the test chooses, with no router behind it.
private actor ProblemVM: VirtualMachineDriver {
  private var running = false
  private var exos: GuestExos
  /// Whether the router answers that exOS is ready.
  private var answers = false
  init(_ exos: GuestExos) { self.exos = exos }
  func report(_ exos: GuestExos, answers: Bool) {
    self.exos = exos
    self.answers = answers
  }
  func capabilities() async -> HostCapabilities {
    HostCapabilities(supported: true, nestedVirtualization: true)
  }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    running = true
  }
  func requestStop() async throws { running = false }
  func forceStop() async throws { running = false }
  func isRunning() async -> Bool { running }
  func openStream(port: UInt32) async throws -> GuestStream {
    guard answers, port == ExosRelay.port else { throw RuntimeError(.unavailable, "no router") }
    let (host, guest) = try socketPair()
    let (router, relayed) = try socketPair()
    for socket in [host, guest, relayed] { try socket.setNonblocking() }
    // Both ends of the relay speak the same frames.
    let relay = Task { await FlowControlledRelay.relay(client: relayed, guest: guest) }
    let body = #"{"protocol":"exos-router/1"}"#
    try router.write(
      httpMessage(
        status: "HTTP/1.1 200 OK", headers: ["Content-Length: \(body.utf8.count)"],
        body: Data(body.utf8)))
    router.shutdownWrite()
    return GuestStream(socket: host) {
      router.shutdown()
      relay.cancel()
      await relay.value
    }
  }
  func health() async throws -> GuestHealth {
    GuestHealth(incusVersion: "test", apiExtensions: [], kvm: true, exos: exos)
  }
}

/// A report as the guest helper sends it.
private func report(_ fields: [String: Any], router: String = "unavailable") throws -> GuestExos {
  var exos: [String: Any] = [
    "relay_version": 1, "router": router, "image_versions": ["exos": 1, "keys": 1],
    "checkpoint_key": ["state": "absent"],
  ]
  exos.merge(fields) { $1 }
  let body: [String: Any] = [
    "protocol_version": 1, "incus_version": "7", "api_extensions": [String](), "kvm": true,
    "exos": exos,
  ]
  return try #require(
    try GuestHealthProbe.decode(JSONSerialization.data(withJSONObject: body)).exos)
}

private func status(_ exos: GuestExos) async throws -> RuntimeStatus {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try RuntimeService(
    driver: ProblemVM(exos), store: StateStore(paths: fixture.paths))
  return try await service.start()
}

/// The words of each reason that say what the owner can do.
private let remedies: [(ExosRefusal, String)] = [
  (.unsupportedStorage, "Only a new runtime gets a ZFS disk"), (.noSpace, "data_disk_gib"),
  (.stateMissing, "macus runtime backups"), (.stateUnsafe, "macus runtime backups"),
  (.stateNewer, "Update Macus, then run macus runtime upgrade"),
  (.rootStatePresent, "macus runtime upgrade"), (.mountFailed, "macus runtime restart"),
  (.otherHost, "Bring back the data disk of this Mac"),
]

@Test func everyRefusalOfTheGuestHasItsOwnTextWithARemedy() async throws {
  // The words of the guest helper and those of this list are the same.
  let helper = try String(
    contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Integration/guest/bridge.py"), encoding: .utf8)
  let list = try #require(helper.firstMatch(of: /EXOS_REFUSALS = \{([^}]*)\}/)).1
  let words = Set(list.matches(of: /'([a-z_]+)'/).map { String($0.1) })
  #expect(words == Set(remedies.map(\.0.rawValue)))
  #expect(remedies.count + 2 == ExosRefusal.allCases.count)

  var texts: Set<String> = []
  for (reason, remedy) in remedies {
    let runtime = try await status(report(["state": "refused", "reason": reason.rawValue]))
    // It never changes the runtime itself.
    #expect(runtime.state == .ready && runtime.lastError == nil)
    let exos = try #require(runtime.exos)
    let problem = try #require(exos.problems?.first)
    #expect(exos.problems?.count == 1 && exos.state == .unavailable)
    #expect(problem.name == "exos" && problem.reason == reason.rawValue)
    #expect(problem.detail.hasPrefix("exOS stays off: ") && problem.detail.contains(remedy))
    #expect(exos.detail == problem.detail)
    texts.insert(problem.detail)
  }
  #expect(texts.count == remedies.count)
}

@Test func restoringABackupSaysWhatItCosts() {
  for reason in [ExosRefusal.stateMissing, .stateUnsafe, .checkpointKeyDamaged] {
    #expect(reason.text(for: "exos").contains("returns all your data to the time of the copy"))
  }
}

@Test func damagedKeyIsNamedWithoutAnyKey() async throws {
  let exos = try #require(
    try await status(
      report([
        "state": "ready", "checkpoint_key": ["state": "damaged", "public_key": "PUBLICKEYBYTES"],
      ])
    ).exos)
  #expect(exos.state == .unavailable)
  #expect(exos.problems?.map(\.name) == ["keys"])
  #expect(exos.problems?.map(\.reason) == ["checkpoint_key_damaged"])
  #expect(exos.detail?.contains("signing key on the data disk is damaged") == true)
  let text = String(decoding: try JSON.encoder().encode(exos), as: UTF8.self)
  #expect(!text.contains("PUBLICKEYBYTES"))
}

@Test func refusedProviderIsNamedWhileExosRuns() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let refused = try report(
    [
      "state": "ready", "checkpoint_key": ["state": "present", "public_key": "PUBLICKEYBYTES"],
      "refused_providers": ["exos-incus": "no_space", "exos-files": "mount_failed"],
    ], router: "available")
  let driver = ProblemVM(refused)
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))
  // Not ready yet: that is a start, not the fault of a provider.
  #expect(try await service.start().exos?.state == .starting)
  await driver.report(refused, answers: true)
  let exos = try #require(await service.status().exos)
  #expect(exos.state == .ready && exos.detail == nil)
  let problems = try #require(exos.problems)
  #expect(problems.map(\.name) == ["exos-files", "exos-incus"])
  #expect(problems[1].detail.hasPrefix("The exOS provider exos-incus stays off: "))
  // The guest does not try a single provider again by itself.
  for problem in problems {
    #expect(problem.detail.contains("macus runtime restart"))
    #expect(!problem.detail.contains("every minute"))
  }
}

@Test func problemThatPassesLeavesTheStatus() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = ProblemVM(try report(["state": "refused", "reason": "no_space"]))
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))
  let refused = try #require(try await service.start().exos)
  #expect(refused.state == .unavailable && refused.detail?.contains("every minute") == true)
  await driver.report(try report(["state": "ready"], router: "available"), answers: true)
  #expect(await service.status().exos == ExosStatus(state: .ready, detail: nil))
  // A router that answers is right, even if the report of the helper is older.
  await driver.report(
    try report(["state": "refused", "reason": "no_space"], router: "available"), answers: true)
  #expect(await service.status().exos == ExosStatus(state: .ready, detail: nil))
}

@Test func unknownOrMalformedReportsPassNothingOn() async throws {
  let newer = try report(["state": "refused", "reason": "ESCAPE\u{1B}[2J /private/path"])
  #expect(newer.problems.map(\.reason) == ["other"])
  let text = String(decoding: try JSON.encoder().encode(newer.problems), as: UTF8.self)
  #expect(!text.contains("ESCAPE") && !text.contains("/private"))
  #expect(try report(["state": "refused", "reason": 7]).problems.map(\.reason) == ["other"])

  let names = ["exos", "keys", "exos-seed", "../exos", "exos-Incus", "incus"]
  let providers = Dictionary(uniqueKeysWithValues: names.map { ($0, "no_space") })
  for fields in [
    ["state": "ready", "refused_providers": providers],
    ["state": "ready", "refused_providers": "exos-incus"],
    ["state": 7, "checkpoint_key": "damaged"], ["state": "absent"], [:],
  ] as [[String: Any]] {
    let exos = try report(fields)
    #expect(exos.problems.isEmpty && exos.servesRelay)
  }
}

// MARK: Status and doctor

private func output(_ command: [String], exos: ExosStatus?) async throws -> String {
  let server = try ScriptedGateway { _, path, _ in
    var status = publicStatus(state: "ready")
    if let exos, let body = try? JSON.encoder().encode(exos) {
      status["exos"] = try? JSONSerialization.jsonObject(with: body)
    }
    if path == "/runtime/status" { return mustJSON(200, status) }
    if path == "/runtime/capabilities" {
      return mustJSON(200, ["supported": true, "nested_virtualization": true])
    }
    return mustJSON(
      200,
      ["protocol_version": 1, "incus_version": "7", "kvm": true, "api_extensions": [String]()])
  }
  defer { server.stop() }
  let capture = StartCapture()
  let directory = server.directory.path
  // exOS never decides whether the runtime is healthy.
  #expect(
    await MacusCLI.run(
      arguments: ["--state-dir", directory] + command, streams: capture.streams) == 0)
  // Two servers differ in their directory and port only.
  return capture.output.replacingOccurrences(of: directory, with: "STATE")
    .replacing(/127\.0\.0\.1:[0-9]+/, with: "SERVER")
}

@Test(arguments: [["runtime", "status"], ["doctor"]])
func statusAndDoctorShowEachProblem(command: [String]) async throws {
  let problems =
    try report(["state": "refused", "reason": "state_missing"]).problems
    + report(["state": "ready", "refused_providers": ["exos-incus": "no_space"]]).problems
  let value = ExosStatus(state: .unavailable, detail: "not shown twice", problems: problems)
  let shown = try await output(command, exos: value)
  for problem in problems { #expect(shown.contains("  exOS: \(problem.detail)\n")) }
  #expect(!shown.contains("not shown twice"))
  if command == ["doctor"] { #expect(shown.contains("Macus is healthy")) }

  let json = try await output(["--json"] + command, exos: value)
  for problem in problems { #expect(json.contains(problem.reason)) }

  // An appliance without this state shows what it showed before.
  let plain = try await output(command, exos: nil)
  let without = ExosStatus(state: .incompatible, detail: "This appliance does not relay to exOS.")
  #expect(try await output(command, exos: without) == plain)
  #expect(!plain.contains("exOS"))
}

@Test func noTextNamesAKeyOrAPathOfTheMac() {
  for reason in ExosRefusal.allCases {
    for name in ["exos", "keys", "exos-incus"] {
      let text = reason.text(for: name)
      #expect(!text.contains("/") && !text.contains("..") && text.hasSuffix("."))
    }
  }
}
