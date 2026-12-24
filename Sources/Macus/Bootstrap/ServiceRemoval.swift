import Darwin
import Foundation

/// Service ownership spans launchd and the persistent plists. Neither one alone can
/// authorize changing the other, and both roles share their labels across installations.
struct ServiceRemoval {
  let directory: URL
  let dependencies: StartupCoordinator.Dependencies
  let stale: Bool
  let budget: StartupBudget

  private struct Registration: Equatable {
    let label: String
    let plist: URL
    let data: Data?
    var registeredHelper: String?
    var job: LaunchJob?

    var present: Bool { data != nil || job != nil }

    /// The same registration later, when only a job that was already stopping may have changed.
    func settled(as later: Registration) -> Bool {
      var expected = self
      if job?.stopping == true { expected.job = later.job }
      return expected == later
    }
  }

  private struct Pair: Equatable {
    var runtime: Registration
    var server: Registration

    var present: Bool { runtime.present || server.present }
    var stopping: Bool { [runtime.job, server.job].contains { $0?.stopping == true } }

    func settled(as later: Pair) -> Bool {
      runtime.settled(as: later.runtime) && server.settled(as: later.server)
    }
  }

  /// Read both registrations without taking a lock, preparing state or contacting a service.
  /// A snapshot never authorizes removal. That operation validates the pair again under lock.
  func installation() async throws -> (kind: String, executable: String?) {
    try BootstrapStore.validateState(directory)
    let runtime = try await registration(.runtime, inspecting: true)
    let server = try await registration(
      .server, runtime: runtime.registeredHelper, inspecting: true)
    guard let helper = runtime.registeredHelper ?? server.registeredHelper else {
      return ("none", nil)
    }
    if helper.hasSuffix(".app/Contents/Helpers/macus") {
      var info = stat()
      if lstat(helper, &info) != 0 {
        // Stale removal needs a saved plist for each role and no surviving launcher.
        guard errno == ENOENT, !runtime.present || runtime.data != nil,
          !server.present
            || (server.data != nil && missing(ServerRelease.launcher(forServiceExecutable: helper)))
        else {
          throw RuntimeError(.conflict, "Cannot verify the registered application.")
        }
        return ("missing_bundle", helper)
      }
    }
    if helper == dependencies.executablePath() { return ("current", helper) }
    let components = helper.split(separator: "/")
    if helper.hasSuffix("/opt/macus/bin/macus")
      || (components.count >= 5
        && components.suffix(5).prefix(2).elementsEqual(["Cellar", "macus"])
        && helper.hasSuffix("/bin/macus"))
    {
      return ("homebrew", helper)
    }
    return ("other", helper)
  }

  func run() async throws -> Bool {
    try BootstrapStore.validateState(directory)
    let found = try await inspect()
    guard found.present else { return false }

    // Never prepare a new state or create a lock for an empty or foreign installation.
    let lock = try BootstrapLock(directory: directory)
    defer { lock.release() }
    let removal = try ServiceRemovalLock.acquire(directory: directory, exclusive: true)
    defer { close(removal) }
    // A job that was already stopping, such as after an interrupted removal, is expected to go.
    var expected = try await settled()
    guard found.settled(as: expected) else { throw changed }
    if let runtime = expected.runtime.job, runtime.loaded {
      try await stop(runtime)
    }

    // Keep both files until both jobs are gone. A retry after a partial bootout can
    // still verify the installation from disk, including a moved app's helper.
    if expected.server.job != nil {
      try await verify(expected)
      try await dependencies.launchControl.bootout(
        label: expected.server.label, timeout: remaining())
      expected.server.job = nil
    }
    if let runtime = expected.runtime.job {
      try await verify(expected)
      try await dependencies.launchControl.bootout(
        label: expected.runtime.label, timeout: remaining())
      expected.runtime.job = nil
      // bootout can return before SIGTERM handling and daemon teardown finish.
      while runtime.loaded, try StateLock.daemonPresent(directory: directory) {
        _ = try remaining()
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    try await verify(expected)
    for entry in [expected.server, expected.runtime] where entry.data != nil {
      guard try plistData(entry.plist) == entry.data else { throw changed }
      guard unlink(entry.plist.path) == 0 else {
        throw RuntimeError(.io, "Cannot remove the service plist for \(entry.label)")
      }
    }
    return true
  }

  private func remaining() throws -> Int {
    try Task.checkCancellation()
    return try budget.remainingSeconds(at: dependencies.now())
  }

  private var changed: RuntimeError {
    RuntimeError(
      .conflict, "The Macus service registration changed during removal. Check the jobs and retry.")
  }

  private func verify(_ expected: Pair) async throws {
    guard try await settled() == expected else { throw changed }
  }

  /// Reads both registrations once neither job is stopping. bootout can return while launchd
  /// still has the job, and only its absence shows that it is gone.
  private func settled() async throws -> Pair {
    while true {
      let pair = try await inspect()
      guard pair.stopping else { return pair }
      _ = try remaining()
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  private func stop(_ runtime: LaunchJob) async throws {
    // The gateway may no longer be usable after a move. A missing socket for a
    // running daemon is a failure, never permission to force the VM down.
    let socket = RuntimePaths(directory: directory).controlSocket
    var info = stat()
    if runtime.spawnScheduled, lstat(socket.path, &info) != 0, errno == ENOENT,
      try !StateLock.daemonPresent(directory: directory)
    {
      return
    }
    guard
      let response = try await dependencies.transport.requestIfListening(
        socket: socket, method: "POST", path: "/runtime/stop",
        body: Data(#"{"force":false}"#.utf8), timeout: remaining())
    else {
      // A crashed daemon can leave a private socket inode while launchd waits to respawn.
      guard runtime.spawnScheduled, try !StateLock.daemonPresent(directory: directory) else {
        throw RuntimeError(
          .unavailable, "The runtime refused the graceful stop connection. Services kept.")
      }
      return
    }
    guard response.status == 200 else {
      throw responseFailure(status: response.status, body: response.body)
    }
    let status = try jsonObject(response.body)
    guard status["api_version"] as? Int == 1, status["state"] as? String == "stopped" else {
      throw RuntimeError(.conflict, "The runtime did not confirm graceful shutdown. Services kept.")
    }
  }

  private func inspect() async throws -> Pair {
    let runtime = try await registration(.runtime)
    let server = try await registration(.server, runtime: runtime.registeredHelper)
    return Pair(runtime: runtime, server: server)
  }

  private func registration(
    _ role: ServiceRole, runtime: String? = nil, inspecting: Bool = false
  ) async throws -> Registration {
    let home = dependencies.homeDirectory
    let label = LaunchAgentPlan.label(stateDirectory: directory, home: home, role: role)
    let plist = LaunchAgentPlan.plistURL(
      stateDirectory: directory, home: home, launchAgents: dependencies.launchAgentsDirectory,
      role: role)
    let job = try await dependencies.launchControl.registeredJob(label: label, timeout: remaining())
    let data = try plistData(plist)
    var entry = Registration(label: label, plist: plist, data: data, job: job)
    guard entry.present else { return entry }

    let object = try data.map {
      try PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] ?? [:]
    }
    let arguments = object?["ProgramArguments"] as? [String]
    let path = arguments?.first ?? job?.programArguments.first ?? ""
    func refuse(_ executable: String) -> RuntimeError {
      if inspecting {
        return RuntimeError(.conflict, "Cannot verify the installation registered for \(label).")
      }
      return RuntimeError(
        .conflict,
        "Refusing to remove \(label) registered for \(terminalSafe(executable)). Check the installation and state."
      )
    }

    let helper: String
    if inspecting {
      // Infer one candidate from argv, then apply the same checks as removal to
      // every available source. A server-only registration can survive a partial install.
      guard isAbsoluteExecutablePath(path), path.hasSuffix("/macus"),
        !path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().contains(where: {
          $0.isEmpty || $0 == "." || $0 == ".."
        })
      else { throw refuse(path) }
      if role == .runtime {
        helper = path
      } else if let runtime {
        helper = runtime
      } else if path.hasSuffix(".app/Contents/Resources/macus-server/bin/macus") {
        helper = String(path.dropLast("Resources/macus-server/bin/macus".count)) + "Helpers/macus"
      } else if path.hasSuffix("/libexec/macus/bin/macus") {
        helper = String(path.dropLast("libexec/macus/bin/macus".count)) + "bin/macus"
      } else {
        throw refuse(path)
      }
      entry.registeredHelper = helper
    } else if stale {
      // A moved bundle leaves its original plist even if launchd has stopped retrying.
      guard let file = arguments?.first, isAbsoluteExecutablePath(file),
        !file.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
        missing(file)
      else { throw refuse(path) }
      if role == .runtime {
        helper = file
      } else if let runtime {
        helper = runtime
      } else {
        // An interrupted installation can leave just the server. Its corresponding
        // helper must also be absent before treating that bundle as stale.
        let suffix = "Resources/macus-server/bin/macus"
        guard file.hasSuffix(suffix) else { throw refuse(file) }
        helper = String(file.dropLast(suffix.count)) + "Helpers/macus"
        guard missing(helper) else { throw refuse(helper) }
      }
      guard helper.hasSuffix(".app/Contents/Helpers/macus") else { throw refuse(file) }
      entry.registeredHelper = helper
    } else {
      helper = dependencies.executablePath()
    }
    let expected = role == .runtime ? helper : ServerRelease.launcher(forServiceExecutable: helper)
    let argv = LaunchAgentPlan.arguments(
      executable: expected, stateDirectory: directory, role: role)
    let variables = object?["EnvironmentVariables"] as? [String: String]
    let environment = LaunchAgentPlan.environment(
      stateDirectory: directory, role: role, revision: variables?["MACUS_EXPECTED_REVISION"])
    if let object {
      guard object["Label"] as? String == label, object["Program"] == nil, arguments == argv,
        variables == environment, variables != nil || object["EnvironmentVariables"] == nil
      else { throw refuse(object["Program"] as? String ?? path) }
    }
    if let job {
      guard job.label == label,
        ServiceExecutable.matches(reported: job.executable, expected: expected),
        job.programArguments == argv,
        LaunchAgentPlan.environmentMatches(job.environment, expected: environment)
      else { throw refuse(job.executable) }
    }
    return entry
  }

  private func missing(_ path: String) -> Bool {
    // A dangling symlink, permission error or non-directory ancestor is not absence.
    var info = stat()
    return lstat(path, &info) != 0 && errno == ENOENT
  }

  private func plistData(_ url: URL) throws -> Data? {
    var info = stat()
    let parent = url.deletingLastPathComponent()
    for item in [parent, url] {
      guard lstat(item.path, &info) == 0 else {
        if errno == ENOENT { return nil }
        throw RuntimeError(.io, "Cannot inspect the Macus service plist")
      }
      guard info.st_uid == getuid(), info.st_mode & S_IFMT == (item == parent ? S_IFDIR : S_IFREG)
      else {
        throw RuntimeError(
          .invalidConfiguration, "Refusing an unsafe Macus service plist or directory")
      }
    }
    return try Data(contentsOf: url)
  }
}
