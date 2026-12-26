import Foundation
import Testing
import os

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

/// `incus`, `docker` and `brew` in a directory for PATH. Each records that it ran.
private func recordingTools(_ pair: PairFixture) throws -> (path: String, log: URL) {
  let bin = pair.tools.root.appendingPathComponent("bin")
  try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
  try FileManager.default.copyItem(
    atPath: pair.tools.incus, toPath: bin.appendingPathComponent("incus").path)
  for name in ["docker", "brew"] {
    let tool = bin.appendingPathComponent(name)
    try Data("#!/bin/sh\necho \"\(name) $*\" >> \"$MACUS_FIXTURE_LOG\"\n".utf8).write(to: tool)
    chmod(tool.path, 0o755)
  }
  return (bin.path + ":/usr/bin:/bin", pair.tools.root.appendingPathComponent("commands.log"))
}

/// The arguments of Macus.app, which never depend on PATH: for its plan, and for its start at
/// setup and after an update.
private let appPlan = ["start", "--plan", "--json", "--without-client"]
private func appStart(_ pair: PairFixture) -> [String] {
  let file = pair.state.appendingPathComponent("setup/progress.jsonl").path
  return ["start", "--without-client", "--progress", "json", "--progress-file", file]
}

@Test func withoutClientPlansAndStartsTheSameWithAndWithoutIncusOnThePath() async throws {
  var plans: [NSDictionary] = []
  var stages: [[String]] = []
  for onPath in [false, true] {
    let pair = try PairFixture(layout: .bundle)
    defer { pair.remove() }
    // The plan reads the whole configuration.
    try JSON.encoder().encode(RuntimeConfiguration(applianceManifestPath: "/tmp/manifest.json"))
      .write(to: pair.state.appendingPathComponent("config.json"))
    let tools = try recordingTools(pair)
    let docker = pair.tools.root.appendingPathComponent("docker-config")
    pair.environment = [
      "PATH": onPath ? tools.path : "/usr/bin:/bin", "MACUS_FIXTURE_LOG": tools.log.path,
      "DOCKER_CONFIG": docker.path,
    ]
    let incus = pair.tools.root.appendingPathComponent("incus.json")
    let before = try Data(contentsOf: incus)

    let planned = StartCapture()
    try #require(await pair.run(appPlan, capture: planned) == 0, "\(planned.error)")
    var plan = try jsonObject(Data(planned.output.utf8))
    #expect(plan.removeValue(forKey: "state_directory") as? String == pair.state.path)
    plans.append(plan as NSDictionary)

    let started = StartCapture()
    try #require(await pair.run(appStart(pair), capture: started) == 0, "\(started.error)")
    let record = pair.state.appendingPathComponent("setup/progress.jsonl")
    stages.append(
      try String(contentsOf: record, encoding: .utf8).split(separator: "\n").compactMap { line in
        let event = try jsonObject(Data(line.utf8))
        guard let stage = event["stage"] as? String, let state = event["state"] as? String,
          state != "active"
        else { return nil }
        return "\(stage) \(state)"
      })

    // Neither command ran one of the tools or wrote their configuration.
    #expect(!FileManager.default.fileExists(atPath: tools.log.path))
    #expect(!FileManager.default.fileExists(atPath: pair.tools.environment["INCUS_CONF"]!))
    #expect(!FileManager.default.fileExists(atPath: docker.path))
    #expect(try Data(contentsOf: incus) == before)

    // The recording works: the command line's default does use the client on PATH.
    if onPath {
      #expect(await pair.run(["start", "--progress", "none"]) == 0)
      #expect(try String(contentsOf: tools.log, encoding: .utf8).contains("remote"))
      #expect(try pair.tools.remoteAddresses()["macus"] != nil)
    }
  }
  #expect(plans[0] == plans[1])
  #expect(stages[0] == stages[1])
  #expect(stages[0].last == "client_setup skipped")
}

@Test func withoutClientKeepsEarlierClientConfigurationWhenThePathChanges() async throws {
  for (connected, onPathLater) in [(true, false), (true, true), (false, true)] {
    let setup = try PairFixture(layout: .bundle)
    defer { setup.remove() }
    let tools = try recordingTools(setup)
    let configuration = setup.tools.root.appendingPathComponent("docker-config")
    let context = configuration.appendingPathComponent("contexts/meta/macus/meta.json")
    try FileManager.default.createDirectory(
      at: context.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"Name":"macus"}"#.utf8).write(to: context)
    setup.environment = [
      "PATH": connected ? tools.path : "/usr/bin:/bin", "MACUS_FIXTURE_LOG": tools.log.path,
      "DOCKER_CONFIG": configuration.path,
    ]
    // The old app's runtime, which ends without taking the state with it.
    let running = OSAllocatedUnfairLock<ScriptedSocket?>(initialState: nil)
    let state = setup.state
    setup.launch.runtimeActivation = {
      let socket = try ScriptedSocket(
        name: "runtime.sock", directory: state, removesDirectory: false
      ) { method, path, _ in
        path == "/runtime/stop"
          ? mustJSON(200, statusObject(state: "stopped", incus: ""))
          : readyRuntime(method: method, path: path, directory: state)
      }
      running.withLock { $0 = socket }
    }
    let first = StartCapture()
    let arguments = connected ? ["start", "--progress", "none"] : appStart(setup)
    try #require(await setup.run(arguments, capture: first) == 0, "\(first.error)")
    #expect(try (setup.tools.remoteAddresses()["macus"] != nil) == connected)
    // An update removes both services before it replaces the app.
    setup.launch.register(setup.runtimeJob(loaded: true))
    setup.launch.register(setup.serverJob(loaded: true))
    let removed = StartCapture()
    try #require(
      await setup.run(["services", "remove"], capture: removed) == 0, "\(removed.error)")
    running.withLock { $0 }?.stop()
    setup.probe.controlSocket = false
    for socket in ["runtime.sock", "server/control.sock"] {
      try? FileManager.default.removeItem(at: state.appendingPathComponent(socket))
    }
    try? FileManager.default.removeItem(at: tools.log)

    /// Everything the two clients keep.
    func clients() throws -> [String: Data] {
      let root = setup.tools.root
      var found = ["incus.json": try Data(contentsOf: root.appendingPathComponent("incus.json"))]
      for directory in ["conf", "docker-config"] {
        let below = root.appendingPathComponent(directory)
        for path in FileManager.default.subpaths(atPath: below.path) ?? [] {
          found["\(directory)/\(path)"] =
            (try? Data(contentsOf: below.appendingPathComponent(path))) ?? Data("directory".utf8)
        }
      }
      return found
    }
    let before = try clients()
    #expect(before.keys.contains { $0.hasPrefix("conf/servercerts/") } == connected)

    // The new app starts the same state, with Docker set up earlier.
    let updated = try PairFixture(state: setup.state, layout: .bundle)
    defer { updated.remove() }
    let revision = String(repeating: "cd", count: 20)
    updated.build = BuildIdentity(version: "0.1.0", revision: revision)
    try updated.writeManifest(revision: revision)
    updated.environment = setup.tools.environment.merging(setup.environment) { $1 }
    updated.environment["PATH"] = onPathLater ? tools.path : "/usr/bin:/bin"
    updated.probe.serving = true
    _ = try await updated.probe.prepareLocalCredential(stateDirectory: setup.state, timeout: 5)
    updated.probe.serving = false
    updated.probe.control?.setDockerEngine(["enabled": true, "state": "ready"])

    let restart = StartCapture()
    let status = await updated.run(appStart(updated), capture: restart)
    try #require(status == 0, "\(restart.error)")
    #expect(updated.launch.bootstrapped.count == 2)
    #expect(try clients() == before)
    #expect(!FileManager.default.fileExists(atPath: tools.log.path))
    #expect(!updated.probe.requests.contains { $0.path == "/docker/engine" })
  }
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
