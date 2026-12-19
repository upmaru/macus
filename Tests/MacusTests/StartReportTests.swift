import Foundation
import Testing

@testable import Macus

// `macus start` reports both services and the public endpoint, keeps its JSON, progress and
// error contracts, and says truthfully what a failed or interrupted start left in place: only the
// established service pair.

/// The keys a successful `start --json` has always had here (`path_guidance` because the fixture
/// client is not on PATH).
private let establishedKeys: Set<String> = [
  "capabilities", "connected", "incus", "installed", "next_commands", "path_guidance", "ready",
  "remote", "service_label", "service_ownership", "state_directory",
]

private func publishedURL(_ pair: PairFixture) throws -> String {
  let data = try Data(contentsOf: pair.state.appendingPathComponent("server/endpoint.json"))
  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
  return try #require(object?["url"] as? String)
}

private func errorObject(_ text: String) throws -> [String: Any] {
  let object = try #require(
    try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
  #expect(Set(object.keys) == ["error"])
  let error = try #require(object["error"] as? [String: Any])
  #expect(Set(error.keys) == ["code", "message"])
  return error
}

// Exercise the CLI's real error encoder without inspecting or unloading a host job.
private struct FailedInspection: LaunchControl {
  let failure: RuntimeError

  func printJob(label: String, timeout: Int) async throws -> LaunchJob? { throw failure }
  func bootstrap(plist: URL, timeout: Int) async throws { throw failure }
  func kickstart(label: String, timeout: Int) async throws { throw failure }
  func plist(at url: URL) throws -> [String: Any]? { throw failure }
}

@Test func bundledHelperErrorEnvelopesMatchDesktopDecoder() async throws {
  let pair = try PairFixture(layout: .bundle)
  defer { pair.remove() }
  let cases: [(RuntimeError.Code, String)] = [
    (.conflict, "conflict"), (.invalidConfiguration, "invalid_configuration"),
    (.notFound, "not_found"), (.unavailable, "unavailable"), (.timeout, "timeout"),
    (.io, "io"), (.invalidRequest, "invalid_request"),
  ]
  for (code, expected) in cases {
    let capture = StartCapture()
    let status = await pair.run(["services", "remove", "--json"], capture: capture) {
      $0.launchControl = FailedInspection(failure: RuntimeError(code, "fixture"))
    }
    #expect(status == 1)
    #expect(capture.output.isEmpty)
    let error = try errorObject(capture.error)
    #expect(error["code"] as? String == expected)
    #expect(error["message"] as? String == "fixture")
  }

  // A usage error shares the invalid_request code but exits with 2.
  let usage = StartCapture()
  let invalid = ["start", "--without-client", "--without-client", "--json"]
  #expect(await pair.run(invalid, capture: usage) == 2)
  #expect(usage.output.isEmpty)
  let error = try errorObject(usage.error)
  #expect(error["code"] as? String == "invalid_request")
  #expect(error["message"] is String)
}

private struct UnexpectedClientCommand: LocalCommandRunner {
  func run(
    executable: String, arguments: [String], environment: [String: String], timeout: Int
  ) async throws -> LocalCommandResult {
    Issue.record("Unexpected client command: \(executable)")
    throw RuntimeError(.io, "No client commands expected")
  }
}

@Test func startWithoutClientPublishesGatewayWithoutInstallingOrConfiguringTools() async throws {
  let pair = try PairFixture(layout: .bundle)
  defer { pair.remove() }
  let config = pair.tools.root.appendingPathComponent("unused-incus")
  pair.environment = [
    "PATH": "/usr/bin:/bin", "MACUS_BREW_FALLBACK": "0", "INCUS_CONF": config.path,
  ]
  let capture = StartCapture()
  let status = await pair.run(
    ["start", "--without-client", "--json", "--progress", "plain"], capture: capture
  ) { $0.runner = UnexpectedClientCommand() }
  try #require(status == 0, "\(capture.error)")
  let object = try jsonObject(Data(capture.output.utf8))
  #expect(object["ready"] as? Bool == true)
  #expect(object["connected"] as? Bool == false)
  #expect(object["installed"] as? Bool == false)
  #expect(object["client_setup"] as? String == "skipped")
  #expect(object["remote"] == nil && object["incus"] == nil)
  #expect((object["server_endpoint"] as? [String: String])?["url"] == (try publishedURL(pair)))
  #expect(
    object["next_commands"] as? [String] == [
      MacusCLI.command(stateDirectory: pair.state, ["client", "setup"])
    ])
  #expect(capture.error.contains("Skipped client setup"))
  #expect(capture.error.contains("9/9 stages resolved"))
  #expect(!capture.error.contains("Client connected"))
  #expect(!FileManager.default.fileExists(atPath: config.path))
}

@Test func withoutClientSkipsAvailableToolsAndReportsHowToConnectLater() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let brew = pair.tools.root.appendingPathComponent("brew")
  try FileManager.default.copyItem(atPath: pair.tools.incus, toPath: brew.path)
  pair.environment["PATH"] = pair.tools.root.path + ":/usr/bin:/bin"
  let capture = StartCapture()
  let status = await pair.run(
    ["start", "--without-client", "--progress", "none"], capture: capture
  ) {
    $0.runner = UnexpectedClientCommand()
  }
  try #require(status == 0, "\(capture.error)")
  #expect(capture.output.contains("Macus is ready"))
  #expect(capture.output.contains("No Incus remote was configured"))
  #expect(capture.output.contains("client setup"))
  #expect(!capture.output.contains("Reused existing client"))
  #expect(capture.error.isEmpty)
}

@Test func withoutClientStillRequiresLiveHealth() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  pair.probe.drop("GET", "/runtime/health", .beforeDispatch)
  let capture = StartCapture()
  let status = await pair.run(
    ["start", "--without-client", "--json", "--progress", "plain"], capture: capture)
  #expect(status == 1)
  #expect(capture.output.isEmpty)
  #expect(capture.error.contains("unavailable"))
  #expect(!capture.error.contains("9/9 stages resolved"))
}

@Test func withoutClientRejectsAmbiguousOrUnrelatedOptions() async throws {
  for arguments in [
    ["client", "setup"], ["runtime", "start"], ["start", "--without-client"],
    ["start", "--remote", "other"], ["start", "--incus", "/bin/false"],
    ["start", "--set-default"], ["start", "--docker"], ["start", "--docker-cli", "/bin/false"],
  ] {
    let capture = StartCapture()
    let code = await MacusCLI.run(
      arguments: arguments + ["--without-client"], environment: [:], streams: capture.streams)
    #expect(
      code == 2 && capture.error.contains("--without-client"), "\(arguments): \(capture.error)")
  }
}

@Test func startReportsBothServicesAndTheEndpointWithoutChangingItsContract() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  // Neither job exists: start bootstraps the pair.
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try #require(
    try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any])
  #expect(
    Set(object.keys)
      == establishedKeys.union(["server_endpoint", "server_label", "server_ownership"]))
  // The established fields keep their meaning: the Swift runtime service.
  #expect(object["service_ownership"] as? String == "launchd")
  #expect(object["service_label"] as? String == pair.runtimeLabel)
  #expect(object["ready"] as? Bool == true && object["connected"] as? Bool == true)
  #expect(object["server_ownership"] as? String == "launchd")
  #expect(object["server_label"] as? String == pair.serverLabel)
  let endpoint = try #require(object["server_endpoint"] as? [String: String])
  #expect(
    endpoint == [
      "url": try publishedURL(pair),
      "certificate_fingerprint": FixtureCertificate.server.fingerprint,
    ])
  #expect(capture.error.isEmpty)

  // The human report adds a Server section after the unchanged Service section.
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  let human = StartCapture()
  #expect(await pair.start(capture: human, json: false) == 0, "\(human.error)")
  let report = human.output
  let service = try #require(report.range(of: "\nService\n"))
  let server = try #require(report.range(of: "\nServer\n"))
  #expect(service.upperBound <= server.lowerBound)
  #expect(report[service.upperBound..<server.lowerBound].contains("Label: \(pair.runtimeLabel)"))
  let serverSection = report[server.upperBound...]
  #expect(serverSection.contains("Ownership: Launchd"))
  #expect(serverSection.contains("Label: \(pair.serverLabel)"))
  #expect(serverSection.contains("Endpoint: \(try publishedURL(pair))"))
  #expect(
    pair.launch.bootstrapped.map(\.lastPathComponent).sorted()
      == ["\(pair.runtimeLabel).plist", "\(pair.serverLabel).plist"].sorted())
}

@Test func aForegroundServerIsReportedWithoutALabel() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  // A server already serves this state outside launchd.
  pair.probe.serving = true
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try #require(
    try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any])
  #expect(object["server_ownership"] as? String == "foreground")
  #expect(object["server_label"] == nil)
  #expect((object["server_endpoint"] as? [String: String])?["url"] == (try publishedURL(pair)))
  #expect(pair.launch.bootstrapped.isEmpty && pair.launch.kickstarted.isEmpty)
}

@Test func clientFailureAfterReadinessIsAFailureThatNamesWhatStartLeft() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: false))
  pair.environment["MACUS_FIXTURE_LIST_FAIL"] = "1"
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 1)
  // Partial success is not a result: nothing on stdout, the usual error shape on stderr.
  #expect(capture.output.isEmpty)
  let error = try errorObject(capture.error)
  #expect(error["code"] as? String == "io")
  let message = try #require(error["message"] as? String)
  #expect(message.contains("Client setup failed after the runtime became ready"))
  #expect(message.contains("Start left both services in place"))
  #expect(message.contains("launchd job \(pair.runtimeLabel)"))
  #expect(message.contains("launchd job \(pair.serverLabel) at \(try publishedURL(pair))"))
  // Only the server job was recovered; the ready guest was not touched.
  #expect(pair.launch.kickstarted == [pair.serverLabel])
  #expect(pair.launch.bootstrapped.isEmpty)
  #expect(daemon.requests().allSatisfy { $0.method == "GET" })
}

@Test func failedStartProgressMarksOnlyTheFailedStage() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.environment["MACUS_FIXTURE_LIST_FAIL"] = "1"
  let capture = StartCapture()
  #expect(await pair.start(capture: capture, json: false, progress: "plain") == 1)
  let lines = capture.error.split(separator: "\n").map(String.init)
  let failed = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("⨯") }
  #expect(failed.count == 1, "\(lines)")
  #expect(failed.first?.contains("Connecting client failed") == true, "\(lines)")
  // The progress row carries the stage's own failure; the final message adds the partial state.
  #expect(failed.first?.contains("Start left both services") == false)
  #expect(capture.error.contains("Start left both services in place"))
  #expect(!capture.error.contains("Macus is ready"))
}

@Test func interruptAfterTheyAreEstablishedLeavesOnlyTheServicePair() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  // Neither job exists and the runtime is stopped: start bootstraps the pair, then boots.
  let script = BootScript(state: pair.state, startingReads: 1_000)
  pair.launch.responder = script.respond
  pair.probe.drop("POST", "/runtime/start", .interruptAfterDispatch)
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 130)
  #expect(capture.output.isEmpty)
  let error = try errorObject(capture.error)
  #expect(error["code"] as? String == "interrupted")
  let message = try #require(error["message"] as? String)
  #expect(message.contains("Observed runtime state is starting"))
  #expect(message.contains("not force-stopped"))
  #expect(message.contains("Start left both services in place"))
  #expect(message.contains(pair.runtimeLabel) && message.contains(pair.serverLabel))
  // Exactly the established pair was activated, once each, and nothing was started afterwards.
  #expect(
    pair.launch.bootstrapped.map(\.lastPathComponent)
      == ["\(pair.runtimeLabel).plist", "\(pair.serverLabel).plist"])
  #expect(pair.launch.kickstarted.isEmpty)
  #expect(
    try FileManager.default.contentsOfDirectory(
      atPath: pair.state.appendingPathComponent("launchd").path
    ).filter { $0.hasSuffix(".plist") }.sorted()
      == ["\(pair.runtimeLabel).plist", "\(pair.serverLabel).plist"].sorted())
}

@Test func failuresBeforeTheServicesServeClaimNothingAboutThem() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  // The installed release is incomplete, so the server job cannot be created.
  try FileManager.default.removeItem(at: pair.release.appendingPathComponent("erts-15.2"))
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 1)
  let message = try #require(try errorObject(capture.error)["message"] as? String)
  #expect(!message.contains("Start left both services"))
  #expect(pair.launch.bootstrapped.isEmpty)
}
