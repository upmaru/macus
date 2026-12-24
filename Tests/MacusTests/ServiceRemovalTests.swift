import Darwin
import Foundation
import Testing
import os

@testable import Macus

// Startup-only fakes have no destructive operations.
extension LaunchControl {
  func registeredJob(label: String, timeout: Int) async throws -> LaunchJob? {
    try await printJob(label: label, timeout: timeout)
  }

  func bootout(label: String, timeout: Int) async throws {
    throw RuntimeError(.io, "Unexpected bootout in a startup fixture")
  }
}

private let removeServices = ["services", "remove"]

extension PairFixture {
  fileprivate func installPair(running: Bool) throws -> [URL] {
    launch.register(runtimeJob(loaded: running))
    launch.register(serverJob(loaded: running))
    return try [ServiceRole.runtime, .server].map { role in
      try LaunchAgentPlan.write(
        stateDirectory: state, home: tools.root, launchAgents: agents,
        executable: role == .runtime ? executable : launcher, role: role, revision: build.revision)
    }
  }

  fileprivate func moveApp() throws {
    let app = tools.root.appendingPathComponent("Test Macus.app")
    try FileManager.default.moveItem(at: app, to: tools.root.appendingPathComponent("Moved.app"))
  }
}

private let inspectServices = ["services", "inspect", "--json"]

@Test func servicesInspectDistinguishesInstallationsWithoutChangingThem() async throws {
  for (layout, kind) in [
    (PairFixture.Layout.bundle, "other"), (.homebrew, "homebrew"),
    (.prefix, "other"),
  ] {
    let owner = try PairFixture(layout: layout)
    defer { owner.remove() }
    let app = try PairFixture(state: owner.state, layout: .bundle)
    defer { app.remove() }
    let empty = StartCapture()
    #expect(await app.run(inspectServices, capture: empty) == 0)
    let result = try jsonObject(Data(empty.output.utf8))
    #expect(result["installation"] as? String == "none")
    #expect(result["executable"] == nil)
    #expect(result["state_directory"] as? String == app.state.path)
    #expect(!FileManager.default.fileExists(atPath: app.agents.path))

    let files = try owner.installPair(running: true)
    let before = try files.map { try Data(contentsOf: $0) }
    for (caller, expected) in [(owner, "current"), (app, kind)] {
      let capture = StartCapture()
      let status = await caller.run(inspectServices, capture: capture) {
        $0.launchControl = owner.launch
        $0.launchAgentsDirectory = owner.agents
        $0.homeDirectory = owner.tools.root
      }
      #expect(status == 0, "\(capture.error)")
      let report = try jsonObject(Data(capture.output.utf8))
      #expect(report["installation"] as? String == expected)
      #expect(report["executable"] as? String == owner.executable)
    }
    if layout == .bundle {
      try owner.moveApp()
      let stale = StartCapture()
      let status = await app.run(inspectServices, capture: stale) {
        $0.launchControl = owner.launch
        $0.launchAgentsDirectory = owner.agents
        $0.homeDirectory = owner.tools.root
      }
      #expect(status == 0, "\(stale.error)")
      let report = try jsonObject(Data(stale.output.utf8))
      #expect(report["installation"] as? String == "missing_bundle")
      #expect(report["executable"] as? String == owner.executable)
    }
    #expect(try files.map { try Data(contentsOf: $0) } == before)
    #expect(owner.launch.bootedOut.isEmpty)
    #expect(owner.launch.bootstrapped.isEmpty)
    #expect(owner.launch.kickstarted.isEmpty)
    #expect(owner.downloader.calls == 0)
  }
}

@Test func servicesInspectChecksBothRolesAndRejectsConflicts() async throws {
  let app = try PairFixture(layout: .bundle)
  defer { app.remove() }
  let other = try PairFixture(state: app.state, layout: .homebrew)
  defer { other.remove() }
  app.launch.register(other.serverJob(loaded: false))
  let serverOnly = StartCapture()
  #expect(await app.run(inspectServices, capture: serverOnly) == 0)
  let report = try jsonObject(Data(serverOnly.output.utf8))
  #expect(report["installation"] as? String == "homebrew")
  #expect(report["executable"] as? String == other.executable)
  app.launch.register(app.runtimeJob(loaded: true))
  let mixed = StartCapture()
  #expect(await app.run(inspectServices, capture: mixed) == 1)
  #expect(mixed.output.isEmpty)
  #expect(await app.run(inspectServices + ["--stale"]) == 2)
  #expect(app.launch.bootedOut.isEmpty)
}

@Test func servicesInspectReadsDefaultLabelsAndSavedRegistrationsWithoutALiveJob() async throws {
  let app = try PairFixture(layout: .bundle)
  defer { app.remove() }
  let home = app.tools.root
  let state = home.appendingPathComponent(".tama/incus-mac", isDirectory: true)
  let overrides = app.tools.overrides(
    downloader: app.downloader, launchControl: app.launch, agents: app.agents)
  func inspect(_ capture: StartCapture) async -> Int32 {
    await MacusCLI.run(
      arguments: inspectServices, environment: ["MACUS_STATE_DIR": state.path],
      streams: capture.streams, overrides: overrides)
  }
  #expect(await inspect(StartCapture()) == 0)
  #expect(app.launch.printed == ["com.upmaru.macus", "com.upmaru.macus.server"])
  #expect(!FileManager.default.fileExists(atPath: state.path))
  let saved = try LaunchAgentPlan.write(
    stateDirectory: state, home: home, launchAgents: app.agents, executable: app.launcher,
    role: .server, revision: app.build.revision)
  let capture = StartCapture()
  #expect(await inspect(capture) == 0)
  let report = try jsonObject(Data(capture.output.utf8))
  #expect(report["installation"] as? String == "other")
  #expect(report["executable"] as? String == app.executable)
  try Data("broken".utf8).write(to: saved)
  let invalid = StartCapture()
  #expect(await inspect(invalid) == 1)
  #expect(invalid.output.isEmpty)
  #expect(try Data(contentsOf: saved) == Data("broken".utf8))
}

@Test func servicesInspectRequiresProofBeforeReportingAMovedBundle() async throws {
  let owner = try PairFixture(layout: .bundle)
  defer { owner.remove() }
  let app = try PairFixture(state: owner.state, layout: .bundle)
  defer { app.remove() }
  let files = try owner.installPair(running: false)
  try FileManager.default.removeItem(atPath: owner.executable)
  // A surviving launcher is inconsistent. A missing plist cannot authorize recovery either.
  func expectConflict() async {
    let capture = StartCapture()
    let status = await app.run(inspectServices, capture: capture) {
      $0.launchControl = owner.launch
    }
    #expect(status == 1)
    #expect(capture.output.isEmpty)
  }
  await expectConflict()
  try FileManager.default.removeItem(atPath: owner.launcher)
  try FileManager.default.removeItem(at: files[0])
  await expectConflict()
  #expect(owner.launch.bootedOut.isEmpty)
}

@Test func servicesRemoveStopsBeforeUnloadingAndPreservesStateAcrossInstallations() async throws {
  for stale in [false, true] {
    let owner = try PairFixture(layout: stale ? .bundle : .homebrew)
    defer { owner.remove() }
    let files = try owner.installPair(running: true)
    let server = owner.state.appendingPathComponent("server")
    try FileManager.default.createDirectory(
      at: server, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let sentinels = [
      server.appendingPathComponent("macus.db"), server.appendingPathComponent("local-cli.token"),
      owner.tools.root.appendingPathComponent("incus.json"),
    ]
    for file in sentinels {
      try Data(file.path.utf8).write(to: file)
      chmod(file.path, 0o600)
    }
    let kept =
      sentinels
      + ["runtime/root.raw", "runtime/data.raw", "config.json"].map {
        owner.state.appendingPathComponent($0)
      }
    let next = try PairFixture(state: owner.state, layout: stale ? .homebrew : .bundle)
    defer { next.remove() }
    // Keep the same credential store across the simulated package transition.
    next.probe.serving = true
    _ = try await next.probe.prepareLocalCredential(stateDirectory: owner.state, timeout: 5)
    next.probe.serving = false
    let before = try kept.map { try Data(contentsOf: $0) }
    if stale { try owner.moveApp() }
    let socket = try ScriptedSocket(
      name: "runtime.sock", directory: owner.state, removesDirectory: false
    ) { method, path, body in
      #expect(owner.launch.bootedOut.isEmpty)
      #expect(method == "POST" && path == "/runtime/stop")
      #expect((try? jsonObject(body)["force"] as? Bool) == false)
      return mustJSON(
        200,
        statusObject(state: "stopped", incus: owner.state.appendingPathComponent("incus.sock").path)
      )
    }
    let capture = StartCapture()
    let command = removeServices + ["--json"] + (stale ? ["--stale"] : [])
    let caller = stale ? next : owner
    let code = await caller.run(command, capture: capture) { $0.launchControl = owner.launch }
    #expect(code == 0, "\(capture.error)")
    #expect(try jsonObject(Data(capture.output.utf8))["removed"] as? Bool == true)
    #expect(socket.requests().count == 1)
    #expect(owner.launch.bootedOut == [owner.serverLabel, owner.runtimeLabel])
    #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    #expect(try kept.map { try Data(contentsOf: $0) } == before)
    socket.stop()
    let start = StartCapture()
    #expect(await next.run(["start", "--without-client"], capture: start) == 0, "\(start.error)")
    #expect(next.downloader.calls == 0)
    #expect(next.launch.bootstrapped.count == 2)
    for (file, original) in zip(kept, before) {
      #expect(try Data(contentsOf: file) == original, "\(file.lastPathComponent)")
    }
  }
}

@Test func servicesRemoveRejectsOtherInstallationsAndMixedRegistrations() async throws {
  for layout in [PairFixture.Layout.bundle, .homebrew] {
    let owner = try PairFixture(layout: layout)
    defer { owner.remove() }
    let other = try PairFixture(state: owner.state)
    defer { other.remove() }
    let files = try owner.installPair(running: true)
    let socket = try owner.openRuntime()
    for flags in [[], ["--stale"]] {
      let capture = StartCapture()
      let code = await other.run(removeServices + flags, capture: capture) {
        $0.launchControl = owner.launch
      }
      #expect(code == 1)
      #expect(capture.error.contains(owner.executable))
    }
    owner.launch.register(other.serverJob(loaded: true))
    let conflict = StartCapture()
    #expect(await owner.run(removeServices, capture: conflict) == 1)
    #expect(conflict.error.contains(other.launcher))
    #expect(socket.requests().isEmpty)
    #expect(owner.launch.bootedOut.isEmpty)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }
}

@Test func servicesRemoveStaleChecksLabelsPathsStateAndPlistType() async throws {
  for change in ["label", "state", "program", "link", "missing-prefix", "live-server"] {
    let owner = try PairFixture(layout: change == "missing-prefix" ? .prefix : .bundle)
    defer { owner.remove() }
    let files = try owner.installPair(running: true)
    if change == "missing-prefix" || change == "live-server" {
      try FileManager.default.removeItem(atPath: owner.executable)
      if change == "missing-prefix" { try FileManager.default.removeItem(atPath: owner.launcher) }
    } else {
      try owner.moveApp()
      let file = files[1]
      var plist = try #require(try owner.launch.plist(at: file))
      switch change {
      case "label": plist["Label"] = "com.upmaru.macus.server"
      case "state": plist["EnvironmentVariables"] = ["MACUS_STATE_DIR": "/other"]
      case "program": plist["Program"] = "/other/bin/macus"
      default: break
      }
      try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(
        to: file)
      if change == "link" {
        let target = owner.state.appendingPathComponent("other.plist")
        try FileManager.default.moveItem(at: file, to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
      }
    }
    let socket = try owner.openRuntime()
    #expect(await owner.run(removeServices + ["--stale"]) == 1, "\(change)")
    #expect(socket.requests().isEmpty)
    #expect(owner.launch.bootedOut.isEmpty)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }
}

@Test func servicesRemoveKeepsJobsOnStopFailureOrRegistrationChange() async throws {
  for failure in ["missing", "error", "unconfirmed", "changed"] {
    let owner = try PairFixture()
    defer { owner.remove() }
    let files = try owner.installPair(running: true)
    if failure == "error" {
      var waiting = owner.runtimeJob(loaded: true)
      waiting.spawnScheduled = true
      owner.launch.register(waiting)
    }
    if failure != "missing" {
      owner.launch.responder = { _, _, _ in
        if failure == "error" {
          return mustJSON(500, errorObject(code: "io", message: "stop failed"))
        }
        if failure == "changed" {
          var replacement = owner.serverJob(loaded: true)
          replacement.executable = "/other/bin/macus"
          owner.launch.register(replacement)
        }
        return mustJSON(
          200, ["api_version": 1, "state": failure == "changed" ? "stopped" : "ready"])
      }
      _ = try owner.openRuntime()
    }
    #expect(await owner.run(removeServices) == 1, "\(failure)")
    #expect(owner.launch.bootedOut.isEmpty)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }
}

@Test @MainActor func servicesRemoveBlocksNewMutationsThroughDaemonExit() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let owner = try PairFixture(state: fixture.paths.directory)
  defer { owner.remove() }
  let files = try owner.installPair(running: true)
  let driver = FakeVM()
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))
  let server = try APIServer(service: service, paths: fixture.paths)
  defer { server.stop() }
  _ = try await service.start()
  var daemon: StateLock? = try StateLock(paths: fixture.paths)
  let removal = Task { await owner.run(removeServices + ["--timeout", "10"]) }
  let deadline = ContinuousClock.now.advanced(by: .seconds(5))
  while owner.launch.bootedOut.count < 2 && ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(owner.launch.bootedOut.count == 2)
  #expect(await service.status().state == .stopped)
  #expect(await driver.stopCount == 1)
  #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  await #expect(throws: RuntimeError.self) { try await service.start() }
  await #expect(throws: RuntimeError.self) { try await service.restart() }
  #expect(await driver.startCount == 1)
  withExtendedLifetime(daemon) {}
  daemon = nil
  #expect(await removal.value == 0)
  #expect(try await service.start().state == .ready)
}

@Test func servicesRemoveRecoversOnlyARefusedSocketWithNoDaemonAwaitingRespawn() async throws {
  let owner = try PairFixture(layout: .bundle)
  defer { owner.remove() }
  _ = try owner.installPair(running: true)
  try owner.moveApp()
  let args = removeServices + ["--stale"]
  let socket = try PrivateUNIXSocket(
    name: "runtime.sock", directory: owner.state, removesDirectory: false)
  let leftover = owner.state.appendingPathComponent("leftover.sock")
  try FileManager.default.moveItem(at: socket.url, to: leftover)
  socket.stop()
  try FileManager.default.moveItem(at: leftover, to: socket.url)
  #expect(await owner.run(args) == 1)
  var waiting = owner.runtimeJob(loaded: true)
  waiting.spawnScheduled = true
  owner.launch.register(waiting)
  do {
    let daemon = try StateLock(paths: RuntimePaths(directory: owner.state))
    defer { withExtendedLifetime(daemon) {} }
    #expect(await owner.run(args) == 1)
  }
  #expect(owner.launch.bootedOut.isEmpty)
  #expect(await owner.run(args) == 0)
  #expect(owner.launch.bootedOut == [owner.serverLabel, owner.runtimeLabel])
}

@Test func servicesRemoveWaitsForStoppingJobsToGo() async throws {
  // Each bootout returns while launchd still reports the job stopping.
  let owner = try PairFixture()
  defer { owner.remove() }
  let files = try owner.installPair(running: true)
  owner.launch.responder = { _, _, _ in mustJSON(200, ["api_version": 1, "state": "stopped"]) }
  _ = try owner.openRuntime()
  owner.launch.stoppingReads = 3
  let gone = OSAllocatedUnfairLock(initialState: [String]())
  owner.launch.onExit = { label in
    gone.withLock { $0.append(label) }
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }
  let capture = StartCapture()
  #expect(await owner.run(removeServices, capture: capture) == 0, "\(capture.error)")
  #expect(owner.launch.bootedOut == [owner.serverLabel, owner.runtimeLabel])
  #expect(gone.withLock { $0 } == [owner.serverLabel, owner.runtimeLabel])
  #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test func servicesRemoveFinishesAfterJobsAnEarlierRunLeftStopping() async throws {
  let owner = try PairFixture()
  defer { owner.remove() }
  let files = try owner.installPair(running: true)
  owner.launch.stoppingReads = 3
  owner.launch.beginStopping(owner.serverLabel)
  owner.launch.beginStopping(owner.runtimeLabel)
  // No runtime socket is open: a job that is already leaving is not asked to stop or unloaded.
  let capture = StartCapture()
  #expect(await owner.run(removeServices, capture: capture) == 0, "\(capture.error)")
  #expect(owner.launch.bootedOut.isEmpty)
  #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test func servicesRemoveRefusesChangesMadeWhileItWaitsForAStoppingJob() async throws {
  for change in ["server plist", "runtime plist", "runtime job"] {
    let owner = try PairFixture()
    defer { owner.remove() }
    let files = try owner.installPair(running: false)
    owner.launch.stoppingReads = 3
    owner.launch.beginStopping(owner.serverLabel)
    let edited = files[change == "server plist" ? 1 : 0]
    let launch = owner.launch
    let replacement = owner.runtimeJob(loaded: true)
    owner.launch.onExit = { _ in
      if change == "runtime job" {
        launch.register(replacement)
        return
      }
      // Still names this installation, so only the comparison can notice it.
      var plist = (try? launch.plist(at: edited)) ?? [:]
      plist["ThrottleInterval"] = 60
      let data = try? PropertyListSerialization.data(
        fromPropertyList: plist, format: .xml, options: 0)
      #expect((try? data?.write(to: edited)) != nil)
    }
    let capture = StartCapture()
    #expect(await owner.run(removeServices, capture: capture) == 1, "\(change)")
    #expect(capture.error.contains("changed during removal"), "\(change): \(capture.error)")
    #expect(owner.launch.bootedOut.isEmpty)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }
}

@Test func servicesRemoveKeepsPlistsWhenAStoppingJobOutlivesTheTimeout() async throws {
  let owner = try PairFixture()
  defer { owner.remove() }
  let files = try owner.installPair(running: false)
  owner.launch.stoppingReads = .max
  let capture = StartCapture()
  #expect(await owner.run(removeServices + ["--timeout", "3"], capture: capture) == 1)
  #expect(owner.launch.bootedOut == [owner.serverLabel])
  #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
}

@Test func startRefusesAJobThatIsStopping() async throws {
  for role in [ServiceRole.runtime, .server] {
    let owner = try PairFixture()
    defer { owner.remove() }
    _ = try owner.installPair(running: true)
    owner.launch.stoppingReads = .max
    owner.launch.beginStopping(role == .runtime ? owner.runtimeLabel : owner.serverLabel)
    let capture = StartCapture()
    #expect(
      await owner.run(["start", "--without-client", "--timeout", "3"], capture: capture) == 1)
    #expect(capture.error.contains("still stopping"), "\(capture.error)")
    #expect(owner.launch.bootstrapped.isEmpty && owner.launch.kickstarted.isEmpty)
  }
}

@Test func servicesRemoveRetriesAnInterruptedBootoutOfAMovedApp() async throws {
  let owner = try PairFixture(layout: .bundle)
  defer { owner.remove() }
  let files = try owner.installPair(running: false)
  try owner.moveApp()
  var waiting = owner.runtimeJob(loaded: true)
  waiting.spawnScheduled = true
  owner.launch.register(waiting)
  owner.launch.refuseBootout(owner.runtimeLabel)
  let args = removeServices + ["--stale"]
  #expect(await owner.run(args) == 1)
  #expect(owner.launch.bootedOut == [owner.serverLabel])
  #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  owner.launch.refuseBootout(nil)
  #expect(await owner.run(args) == 0)
  #expect(owner.launch.bootedOut == [owner.serverLabel, owner.runtimeLabel])
  #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test func servicesRemoveRequiresDiskEvidenceForStaleJobsOnly() async throws {
  let owner = try PairFixture(layout: .bundle)
  defer { owner.remove() }
  owner.launch.register(owner.runtimeJob(loaded: false))
  #expect(await owner.run(removeServices + ["--stale"]) == 1)
  #expect(owner.launch.bootedOut.isEmpty)
  #expect(await owner.run(removeServices) == 0)
  #expect(owner.launch.bootedOut == [owner.runtimeLabel])

  // An orphan server plist can only be stale if its own bundle helper is gone too.
  let file = try LaunchAgentPlan.write(
    stateDirectory: owner.state, home: owner.tools.root, launchAgents: owner.agents,
    executable: owner.launcher, role: .server, revision: owner.build.revision)
  try FileManager.default.removeItem(atPath: owner.launcher)
  #expect(await owner.run(removeServices + ["--stale"]) == 1)
  #expect(FileManager.default.fileExists(atPath: file.path))
  try owner.moveApp()
  #expect(await owner.run(removeServices + ["--stale"]) == 0)
  #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func servicesRemoveHandlesStoppedJobsAndDoesNothingWhenAbsent() async throws {
  let owner = try PairFixture()
  defer { owner.remove() }
  let capture = StartCapture()
  #expect(await owner.run(removeServices + ["--json"], capture: capture) == 0)
  #expect(try jsonObject(Data(capture.output.utf8))["removed"] as? Bool == false)
  #expect(
    !FileManager.default.fileExists(
      atPath: owner.state.appendingPathComponent("bootstrap.lock").path))
  let files = try owner.installPair(running: false)
  let lock = try BootstrapLock(directory: owner.state)
  #expect(await owner.run(removeServices) == 1)
  #expect(owner.launch.bootedOut.isEmpty)
  lock.release()
  #expect(await owner.run(removeServices) == 0)
  #expect(await owner.run(removeServices + ["--stale"]) == 0)
  #expect(owner.launch.bootedOut == [owner.serverLabel, owner.runtimeLabel])
  #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
  for args in [
    ["start", "--stale"], removeServices + ["--force"], removeServices + ["--stale", "--stale"],
  ] {
    #expect(await owner.run(args) == 2)
  }
}
