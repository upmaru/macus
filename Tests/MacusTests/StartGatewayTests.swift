import Foundation
import Testing

@testable import Macus

// `macus start` drives creation, boot, progress and live health through the public gateway
// (`FakeServerProbe` relays `/runtime/*` to the scripted private runtime the way the server does).

@Test func stoppedRuntimeBootsThroughTheGatewayWithItsRemainingBudget() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let script = BootScript(state: pair.state)
  pair.launch.responder = script.respond
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
  #expect(object?["ready"] as? Bool == true)
  #expect(object?["capabilities"] != nil)

  let requests = pair.probe.requests
  #expect(requests.allSatisfy { $0.path.hasPrefix("/runtime/") })
  let starts = requests.filter { $0.method == "POST" }
  #expect(starts.map(\.path) == ["/runtime/start"])
  let budget = try JSONSerialization.jsonObject(with: Data(starts[0].body.utf8)) as? [String: Int]
  #expect(budget?.keys.sorted() == ["remaining_seconds"])
  // What is left of the start deadline, never a fresh one.
  #expect((1...Int(successDeadline)!).contains(budget?["remaining_seconds"] ?? 0))
  // Live readiness is the guest's health and capabilities, read through the gateway.
  let reads = requests.filter { $0.method == "GET" }.map(\.path)
  #expect(reads.contains("/runtime/health") && reads.contains("/runtime/capabilities"))
  // The private runtime received exactly the one relayed boot.
  #expect(daemon.requests().filter { $0.method != "GET" }.map(\.path) == ["/runtime/start"])
}

@Test func failedDockerStageKeepsIncusReadyAndFirstFailureDoesNotOptIn() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.dockerEngineResponse = LocalHTTPResponse(
    status: 503,
    body: Data(
      #"{"error":"unavailable","message":"No measured Docker engine image is pinned in this release."}"#
        .utf8
    ))
  let arguments = [
    "--progress", "none", "--timeout", successDeadline, "--incus", pair.tools.incus, "start",
  ]
  let failed = StartCapture()
  #expect(await pair.run(arguments + ["--docker"], capture: failed) == 1)
  #expect(failed.error.contains("No measured Docker engine image"))
  #expect(failed.error.contains("Incus remote macus remain ready"))
  #expect(try pair.tools.remoteAddresses()["macus"] != nil)
  #expect(pair.probe.requests.filter { $0.path == "/docker/engine" }.count == 1)

  #expect(await pair.run(arguments) == 0)
  #expect(pair.probe.requests.filter { $0.path == "/docker/engine" }.count == 1)

  // Simulate the owner route having persisted a previous successful engine ensure.
  pair.probe.control?.setDockerEngine(["enabled": true, "state": "ready"])
  #expect(await pair.run(arguments) == 1)
  #expect(pair.probe.requests.filter { $0.path == "/docker/engine" }.count == 2)
  #expect(try pair.tools.remoteAddresses()["macus"] != nil)
}

@Test func startReportsTheDockerCLISetupStepWhenTheEngineIsReady() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.dockerEngineResponse = LocalHTTPResponse(
    status: 200, body: Data(#"{"minimum":"1.24","maximum":"1.57","outdated":false}"#.utf8))
  let missing = pair.state.appendingPathComponent("absent-docker").path
  let capture = StartCapture()
  let arguments = [
    "--progress", "none", "--timeout", successDeadline, "--incus", pair.tools.incus,
    "start", "--docker", "--docker-cli", missing,
  ]

  #expect(await pair.run(arguments, capture: capture) == 1)
  #expect(capture.error.contains("Prepare Docker CLI"))
  #expect(capture.error.contains("Incus remote macus remain ready"))
  #expect(try pair.tools.remoteAddresses()["macus"] != nil)
}

@Test func lostGatewayDuringBootIsNotRetriedAndReadinessIsObservedThroughIt() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  // Swift accepts the boot and keeps working through the expected kernel restart while the
  // connection to the server is lost.
  let script = BootScript(state: pair.state, startingReads: 6)
  pair.launch.responder = script.respond
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.drop("POST", "/runtime/start", .afterDispatch)
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
  #expect(object?["ready"] as? Bool == true)

  let requests = pair.probe.requests
  #expect(requests.filter { $0.method == "POST" }.count == 1)
  #expect(requests.contains { $0.path == "/runtime/progress" })
  #expect(requests.filter { $0.path == "/runtime/status" }.count > 6)
  #expect(daemon.requests().filter { $0.method != "GET" }.map(\.path) == ["/runtime/start"])
  #expect(script.reads >= 6)
}

@Test func lostGatewayDuringBootStillReportsAnAvailableUpgrade() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let script = BootScript(state: pair.state, startingReads: 3, upgradeAvailable: true)
  pair.launch.responder = script.respond
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.drop("POST", "/runtime/start", .afterDispatch)
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
  #expect(object?["ready"] as? Bool == true)
  // Read from the ready status the recovery observed, as a completed start request reports it.
  #expect(object?["upgrade_available"] as? Bool == true)
}

@Test func startLostBeforeDispatchIsReportedWithoutRetryOrMutation() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let script = BootScript(state: pair.state)
  pair.launch.responder = script.respond
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.drop("POST", "/runtime/start", .beforeDispatch)
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 1)
  #expect(capture.error.contains("runtime is now stopped"))
  #expect(capture.error.contains("not sent again"))
  #expect(pair.probe.requests.filter { $0.method == "POST" }.count == 1)
  #expect(!daemon.requests().contains { $0.method != "GET" })
  #expect(
    try Data(contentsOf: pair.state.appendingPathComponent("runtime/data.raw"))
      == Data("data".utf8))
}

@Test func stoppedServerJobIsRecoveredAloneWhileTheReadyVMKeepsRunning() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  // Swift owns a ready guest under launchd; only the server job is stopped.
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: false))
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 0, "\(capture.error)")
  let object = try JSONSerialization.jsonObject(with: Data(capture.output.utf8)) as? [String: Any]
  #expect(object?["ready"] as? Bool == true)
  #expect(object?["service_ownership"] as? String == "launchd")
  #expect(pair.launch.kickstarted == [pair.serverLabel])
  #expect(pair.launch.bootstrapped.isEmpty)
  // Public connectivity was rechecked; nothing started, stopped or recreated the guest.
  #expect(pair.probe.requests.contains { $0.path == "/runtime/status" })
  #expect(pair.probe.requests.allSatisfy { $0.method == "GET" })
  #expect(daemon.requests().allSatisfy { $0.method == "GET" })
}

@Test func interruptDuringGatewayBootReportsTheObservedGuestWithoutStoppingIt() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  let script = BootScript(state: pair.state, startingReads: 1_000)
  pair.launch.responder = script.respond
  let daemon = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  pair.probe.drop("POST", "/runtime/start", .interruptAfterDispatch)
  let capture = StartCapture()
  #expect(await pair.start(capture: capture) == 130)
  #expect(capture.output.isEmpty)
  #expect(capture.error.contains("interrupted"))
  // The observed state comes from the gateway; the guest is left booting.
  #expect(capture.error.contains("Observed runtime state is starting"))
  #expect(capture.error.contains("not force-stopped"))
  #expect(daemon.requests().filter { $0.method != "GET" }.map(\.path) == ["/runtime/start"])
}

/// A private runtime that is stopped until it receives a boot, then reports `starting` (with
/// the expected kernel restart in its progress) for `startingReads` status reads before `ready`.
final class BootScript: @unchecked Sendable {
  private let lock = NSLock()
  private let state: URL
  private var phase = "stopped"
  private var remaining: Int
  private var count = 0
  private let upgradeAvailable: Bool?

  init(state: URL, startingReads: Int = 0, upgradeAvailable: Bool? = nil) {
    self.state = state
    remaining = startingReads
    self.upgradeAvailable = upgradeAvailable
  }

  /// A status object, with the runtime's `upgrade_available` once it is ready.
  private func status(_ state: String, _ incus: String) -> [String: Any] {
    var object = statusObject(state: state, incus: incus)
    if state == "ready", let upgradeAvailable { object["upgrade_available"] = upgradeAvailable }
    return object
  }

  /// Status reads answered while starting.
  var reads: Int { lock.withLock { count } }

  var respond: @Sendable (String, String, Data) -> Data {
    { [self] method, path, body in answer(method, path, body) }
  }

  private func answer(_ method: String, _ path: String, _ body: Data) -> Data {
    let incus = state.appendingPathComponent("incus.sock").path
    switch (method, path) {
    case ("POST", "/runtime/start"):
      let state: String = lock.withLock {
        phase = remaining > 0 ? "starting" : "ready"
        return phase
      }
      return mustJSON(200, status(state, incus))
    case ("GET", "/runtime/status"):
      let state: String = lock.withLock {
        if phase == "starting" {
          count += 1
          remaining -= 1
          if remaining <= 0 { phase = "ready" }
          return "starting"
        }
        return phase
      }
      return mustJSON(200, status(state, incus))
    case ("GET", "/runtime/progress"):
      let state = lock.withLock { phase }
      if state == "starting" {
        return mustJSON(
          200,
          [
            "api_version": 1, "ready": false, "state": "starting", "phase": "kernel_transition",
            "expected_reboot": true,
          ])
      }
      return mustJSON(200, ["api_version": 1, "ready": state == "ready", "state": state])
    case ("POST", _):
      return mustJSON(500, ["error": ["code": "io", "message": "unexpected mutation"]])
    default:
      return readyRuntime(method: method, path: path, directory: state)
    }
  }
}

@Test func startOnAnOlderForegroundServerReadsItsDockerFile() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.probe.serving = true
  let arguments = [
    "--progress", "none", "--timeout", successDeadline, "--incus", pair.tools.incus, "start",
  ]
  // An earlier start enrolled the remote and prepared the local credential.
  #expect(await pair.run(arguments) == 0)
  // Now a server from before the store serves the state outside launchd: no control socket.
  pair.probe.controlSocket = false
  #expect(pair.probe.control == nil)

  // No docker.json: Docker was never enabled, and start succeeds.
  let plain = StartCapture()
  #expect(await pair.run(arguments, capture: plain) == 0, "\(plain.error)")
  #expect(pair.probe.requests.filter { $0.path == "/docker/engine" }.isEmpty)

  // The older server's own record enables Docker: start ensures the engine as before.
  let record = pair.state.appendingPathComponent("server/docker.json")
  try Data(#"{"schema_version":1,"enabled":true}"#.utf8).write(to: record)
  chmod(record.path, 0o600)
  pair.probe.dockerEngineResponse = LocalHTTPResponse(
    status: 503, body: Data(#"{"error":"unavailable","message":"engine fixture"}"#.utf8))
  let enabled = StartCapture()
  #expect(await pair.run(arguments, capture: enabled) == 1)
  #expect(enabled.error.contains("engine fixture"), "\(enabled.error)")
  // Runtime-only startup must not repeat Docker setup or clear its saved preference.
  let original = try Data(contentsOf: record)
  let skipped = StartCapture()
  #expect(await pair.run(["start", "--without-client"], capture: skipped) == 0, "\(skipped.error)")
  #expect(try Data(contentsOf: record) == original)
  #expect(pair.probe.requests.filter { $0.path == "/docker/engine" }.count == 1)
}

@Test func localCredentialPreparationKeepsToTheStartDeadline() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  let capture = StartCapture()
  let arguments = ["--progress", "none", "--timeout", "20", "--incus", pair.tools.incus, "start"]
  #expect(await pair.run(arguments, capture: capture) == 0, "\(capture.error)")
  let timeouts = pair.probe.preparationTimeouts
  #expect(!timeouts.isEmpty)
  // What is left of the 20-second start deadline, never the control client's own 30 seconds.
  #expect(timeouts.allSatisfy { (1...20).contains($0) }, "\(timeouts)")
}
