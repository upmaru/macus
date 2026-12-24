import CryptoKit
import Darwin
import Foundation

struct LaunchJob: Sendable, Equatable {
  var label: String
  /// True when launchctl reports the job running or starting. A registered stopped job is false.
  var loaded: Bool
  /// KeepAlive can be waiting to retry a missing executable with no daemon to stop.
  var spawnScheduled = false
  /// launchd has told the job to exit but it has not gone yet. It is still loaded.
  var stopping = false
  var executable: String
  var programArguments: [String]
  /// The job's own `environment` block (its plist's EnvironmentVariables plus launchd's additions).
  var environment: [String: String] = [:]
}

/// The two per-state jobs: the entitled Swift daemon and the Elixir server release.
enum ServiceRole: Sendable, Equatable {
  case runtime
  case server
}

protocol LaunchControl: Sendable {
  func printJob(label: String, timeout: Int) async throws -> LaunchJob?
  /// Removal needs positive evidence of absence before deleting a plist.
  func registeredJob(label: String, timeout: Int) async throws -> LaunchJob?
  func bootout(label: String, timeout: Int) async throws
  func bootstrap(plist: URL, timeout: Int) async throws
  func kickstart(label: String, timeout: Int) async throws
  func plist(at url: URL) throws -> [String: Any]?
}

extension LaunchJob {
  enum Parser {
    /// Reads authoritative identity from `launchctl print` text. A chunk boundary or disk plist is not a source.
    static func parse(text: String, label: String) throws -> LaunchJob {
      let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(
        String.init)
      let arguments = try argumentBlocks(lines, label: label)
      let states = lines.compactMap { stateValue($0, indentation: arguments.indentation) }
      guard states.count == 1, let state = states.first else {
        throw ambiguous(label)
      }
      let loaded: Bool
      var stopping = false
      switch state {
      case "not running":
        loaded = false
      case "running", "spawn scheduled", "starting", "xpcproxy":
        loaded = true
      case "SIGTERMed", "SIGKILLed":
        // Told to exit (bootout, or a restart). It stays registered until its process is gone.
        loaded = true
        stopping = true
      default:
        throw ambiguous(label)
      }
      let programPrefix = arguments.indentation + "program = "
      let programs = lines.filter { $0.hasPrefix(programPrefix) }.map {
        String($0.dropFirst(programPrefix.count))
      }
      guard programs.count == 1, let executable = programs.first,
        isAbsoluteExecutablePath(executable)
      else { throw ambiguous(label) }
      return LaunchJob(
        label: label, loaded: loaded, spawnScheduled: state == "spawn scheduled",
        stopping: stopping, executable: executable, programArguments: arguments.values,
        environment: try environment(lines, indentation: arguments.indentation, label: label))
    }

    /// Reads the job's `environment = {` block (not the inherited or default environment). Values
    /// keep their literal whitespace; only launchctl's indentation is removed.
    private static func environment(_ lines: [String], indentation: String, label: String) throws
      -> [String: String]
    {
      let opening = indentation + "environment = {"
      let starts = lines.indices.filter { lines[$0] == opening }
      guard starts.count <= 1 else { throw ambiguous(label) }
      guard let start = starts.first else { return [:] }
      let entryIndentation = indentation + "\t"
      var values: [String: String] = [:]
      var index = start + 1
      while index < lines.count {
        let line = lines[index]
        if line == indentation + "}" { return values }
        guard line.hasPrefix(entryIndentation),
          let separator = line.range(
            of: " => ",
            range: line.index(line.startIndex, offsetBy: entryIndentation.count)..<line.endIndex)
        else { throw ambiguous(label) }
        let key = String(
          line[line.index(line.startIndex, offsetBy: entryIndentation.count)..<separator.lowerBound]
        )
        guard !key.isEmpty, values[key] == nil else { throw ambiguous(label) }
        values[key] = String(line[separator.upperBound...])
        index += 1
      }
      throw ambiguous(label)
    }

    private static func stateValue(_ line: String, indentation: String) -> String? {
      let prefix = indentation + "state = "
      guard line.hasPrefix(prefix) else { return nil }
      let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
      return value.isEmpty ? nil : value
    }

    private static func argumentBlocks(_ lines: [String], label: String) throws -> (
      values: [String], indentation: String
    ) {
      var blocks: [(values: [String], indentation: String)] = []
      var index = 0
      while index < lines.count {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        guard trimmed == "arguments = {" else {
          index += 1
          continue
        }
        let blockIndentation = String(lines[index].prefix { $0 == "\t" || $0 == " " })
        let argumentIndentation = blockIndentation + "\t"
        var arguments: [String] = []
        var closed = false
        index += 1
        while index < lines.count {
          let line = lines[index]
          if line == blockIndentation + "}" {
            closed = true
            break
          }
          guard line.hasPrefix(argumentIndentation) else { throw ambiguous(label) }
          // Remove only launchctl's indentation; whitespace in argv is significant.
          let argument = String(line.dropFirst(argumentIndentation.count))
          guard !argument.isEmpty else { throw ambiguous(label) }
          arguments.append(argument)
          index += 1
        }
        guard closed, !arguments.isEmpty else { throw ambiguous(label) }
        blocks.append((arguments, blockIndentation))
        index += 1
      }
      guard blocks.count == 1, let arguments = blocks.first else { throw ambiguous(label) }
      return arguments
    }

    private static func ambiguous(_ label: String) -> RuntimeError {
      RuntimeError(
        .invalidConfiguration,
        "launchctl did not report an unambiguous executable and state for \(label). macus start will not start or replace that service."
      )
    }
  }
}

struct ProcessLaunchControl: LaunchControl {
  var runner: any LocalCommandRunner
  var environment: [String: String]
  var uid: uid_t
  /// `/bin/launchctl`, or an isolated `MACUS_FIXTURE_LAUNCHCTL` stand-in given the same arguments.
  var executable = "/bin/launchctl"

  func printJob(label: String, timeout: Int) async throws -> LaunchJob? {
    try await lookup(label: label, timeout: timeout, strict: false)
  }

  func registeredJob(label: String, timeout: Int) async throws -> LaunchJob? {
    try await lookup(label: label, timeout: timeout, strict: true)
  }

  private func lookup(label: String, timeout: Int, strict: Bool) async throws -> LaunchJob? {
    let result = try await runner.run(
      executable: executable, arguments: ["print", "gui/\(uid)/\(label)"],
      environment: environment, timeout: timeout)
    guard result.status == 0 else {
      // Only a missing service in an existing GUI domain proves absence.
      if !strict
        || (result.status == 113
          && String(decoding: result.stderr, as: UTF8.self).contains("Could not find service"))
      {
        return nil
      }
      throw RuntimeError(.io, "Cannot verify launchd registration for \(label)")
    }
    let text = String(decoding: result.stdout, as: UTF8.self)
    return try LaunchJob.Parser.parse(text: text, label: label)
  }

  func bootout(label: String, timeout: Int) async throws {
    let result = try await runner.run(
      executable: executable, arguments: ["bootout", "gui/\(uid)/\(label)"],
      environment: environment, timeout: timeout)
    guard result.status == 0 else {
      throw RuntimeError(
        .io, "Cannot unload \(label). Its plist was kept. Retry macus services remove.")
    }
  }

  func kickstart(label: String, timeout: Int) async throws {
    let result = try await runner.run(
      executable: executable, arguments: ["kickstart", "gui/\(uid)/\(label)"],
      environment: environment, timeout: timeout)
    guard result.status == 0 else {
      let detail = terminalSafe(
        String(decoding: result.stderr, as: UTF8.self).prefix(500).description)
      throw RuntimeError(
        .io, "launchctl kickstart failed\(detail.isEmpty ? "" : ": \(detail)")")
    }
  }

  func bootstrap(plist: URL, timeout: Int) async throws {
    let result = try await runner.run(
      executable: executable, arguments: ["bootstrap", "gui/\(uid)", plist.path],
      environment: environment, timeout: timeout)
    guard result.status == 0 else {
      let detail = terminalSafe(
        String(decoding: result.stderr, as: UTF8.self).prefix(500).description)
      throw RuntimeError(.io, "launchctl bootstrap failed\(detail.isEmpty ? "" : ": \(detail)")")
    }
  }

  func plist(at url: URL) throws -> [String: Any]? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    try requireOwnedRegular(url)
    let object = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: url), options: [], format: nil)
    return object as? [String: Any]
  }
}

/// A property list another application may own in the shared LaunchAgents folder. Its owner and
/// file type say nothing about what it targets, so only its content is read here. Macus's own
/// destinations use `requireOwnedRegular` and `refuseConflictingDestination` instead.
enum SharedPlist {
  case absent
  case job([String: Any])
  /// Not usable as a property list; carries whatever bytes could be read.
  case unverified(reason: String, data: Data)

  /// Far larger than any launchd job; a symlink here may point at a file of any size.
  static let sizeLimit = 1 << 20

  static func read(_ url: URL) -> SharedPlist {
    // Follows symlinks, as launchd may; O_NONBLOCK keeps a FIFO from blocking start.
    let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      return errno == ENOENT
        ? .absent : .unverified(reason: "it cannot be read", data: Data())
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      return .unverified(reason: "it is not a regular file", data: Data())
    }
    // Bounds the read itself, so a file that grows meanwhile is covered too.
    guard let data = try? file.read(upToCount: sizeLimit + 1) ?? Data() else {
      return .unverified(reason: "it cannot be read", data: Data())
    }
    guard data.count <= sizeLimit else {
      return .unverified(reason: "it is larger than 1 MiB", data: data)
    }
    guard
      let object = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { return .unverified(reason: "it is not a valid property list", data: data) }
    return .job(object)
  }
}

enum LaunchAgentPlan {
  static let runtimeLabel = "com.upmaru.macus"
  static let serverLabel = "com.upmaru.macus.server"

  /// The default state uses the bare labels; any other state gets the same state-hash suffix on
  /// both, so an isolated pair never replaces the default user's jobs.
  static func label(stateDirectory: URL, home: URL, role: ServiceRole = .runtime) -> String {
    let base = role == .runtime ? runtimeLabel : serverLabel
    if isDefault(stateDirectory, home: home) { return base }
    let digest = SHA256.hash(data: Data(stateDirectory.standardizedFileURL.path.utf8))
    let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    return "\(base).\(hex)"
  }

  /// A label in the Macus namespace (either job, any state).
  static func isMacusLabel(_ label: String) -> Bool {
    label == runtimeLabel || label.hasPrefix(runtimeLabel + ".")
  }

  static func isDefault(_ directory: URL, home: URL) -> Bool {
    directory.standardizedFileURL.path
      == home.appendingPathComponent(".tama/incus-mac").standardizedFileURL.path
  }

  static func plistURL(
    stateDirectory: URL, home: URL, launchAgents: URL, role: ServiceRole = .runtime
  ) -> URL {
    let label = label(stateDirectory: stateDirectory, home: home, role: role)
    if isDefault(stateDirectory, home: home) {
      return launchAgents.appendingPathComponent("\(label).plist")
    }
    return stateDirectory.appendingPathComponent("launchd", isDirectory: true)
      .appendingPathComponent("\(label).plist")
  }

  /// The Swift job names its state in argv. The release's `bin/macus start` takes no arguments,
  /// so the server job names its state, and asks to serve, in its environment.
  static func arguments(
    executable: String, stateDirectory: URL, role: ServiceRole = .runtime
  ) -> [String] {
    switch role {
    case .runtime: [executable, "serve", "--state-dir", stateDirectory.standardizedFileURL.path]
    case .server: [executable, "start"]
    }
  }

  /// The EnvironmentVariables the job's plist carries; nil for the Swift job, which has none.
  /// The server also receives the Swift executable's source revision, which its own build must
  /// equal before it serves.
  static func environment(stateDirectory: URL, role: ServiceRole, revision: String? = nil)
    -> [String: String]?
  {
    switch role {
    case .runtime: return nil
    case .server:
      var variables = [
        "MACUS_STATE_DIR": stateDirectory.standardizedFileURL.path, "MACUS_SERVE": "1",
        "RELEASE_DISTRIBUTION": "none",
      ]
      if let revision { variables["MACUS_EXPECTED_REVISION"] = revision }
      return variables
    }
  }

  static func write(
    stateDirectory: URL, home: URL, launchAgents: URL, executable: String,
    role: ServiceRole = .runtime, revision: String? = nil
  ) throws -> URL {
    let label = label(stateDirectory: stateDirectory, home: home, role: role)
    guard isMacusLabel(label) else {
      throw RuntimeError(.invalidConfiguration, "Refusing an unsafe service label")
    }
    let plist = plistURL(
      stateDirectory: stateDirectory, home: home, launchAgents: launchAgents, role: role)
    let expected = arguments(executable: executable, stateDirectory: stateDirectory, role: role)
    let variables = environment(stateDirectory: stateDirectory, role: role, revision: revision)
    // A conflicting registration at this exact path must survive even if an earlier scan missed it.
    if try destinationExists(plist) {
      try refuseConflictingDestination(
        plist, label: label, arguments: expected, environment: variables)
      return plist
    }
    let logs = stateDirectory.appendingPathComponent("logs", isDirectory: true)
    try FileManager.default.createDirectory(
      at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try createOwnedDirectory(plist.deletingLastPathComponent())
    // Independent logs per job; the server's shutdown never waits on the guest.
    let log = role == .runtime ? "service" : "server"
    var object: [String: Any] = [
      "Label": label,
      "ProgramArguments": expected,
      "RunAtLoad": true,
      "KeepAlive": ["SuccessfulExit": false],
      "ThrottleInterval": 10,
      "ExitTimeOut": role == .runtime ? 90 : 30,
      "ProcessType": "Background",
      "StandardOutPath": logs.appendingPathComponent("\(log).out.log").path,
      "StandardErrorPath": logs.appendingPathComponent("\(log).err.log").path,
    ]
    if let variables { object["EnvironmentVariables"] = variables }
    let data = try PropertyListSerialization.data(
      fromPropertyList: object, format: .xml, options: 0)
    let descriptor = open(
      plist.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    if descriptor < 0 {
      if errno == EEXIST || errno == ELOOP {
        try refuseConflictingDestination(
          plist, label: label, arguments: expected, environment: variables)
        return plist
      }
      throw RuntimeError(.io, "Cannot create service plist")
    }
    defer { close(descriptor) }
    var written = 0
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else {
        throw RuntimeError(.io, "Cannot write service plist")
      }
      while written < data.count {
        let result = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
        if result < 0 { throw RuntimeError(.io, "Cannot write service plist") }
        written += result
      }
    }
    guard fsync(descriptor) == 0 else { throw RuntimeError(.io, "Cannot sync service plist") }
    return plist
  }

  /// Rejects a same-label plist that names another executable or state, and any symlink or
  /// foreign destination. A byte-for-byte compatible registration is left untouched.
  static func refuseConflictingDestination(
    _ url: URL, label: String, arguments expected: [String], environment: [String: String]? = nil
  ) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw RuntimeError(.io, "Cannot inspect service plist")
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
      throw RuntimeError(
        .invalidConfiguration,
        "Refusing an unsafe service plist destination: \(url.path)")
    }
    let object =
      try PropertyListSerialization.propertyList(
        from: Data(contentsOf: url), options: [], format: nil) as? [String: Any]
    let existingLabel = object?["Label"] as? String
    let existingArguments = object?["ProgramArguments"] as? [String]
    let existingEnvironment = object?["EnvironmentVariables"]
    let sameEnvironment =
      environment == nil
      ? existingEnvironment == nil : (existingEnvironment as? [String: String]) == environment
    guard existingLabel == label, existingArguments == expected, sameEnvironment else {
      throw RuntimeError(
        .conflict,
        "Service \(label) already points at a different executable or state. macus start will not replace that plist."
      )
    }
  }

  private static func destinationExists(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) != 0 {
      guard errno == ENOENT else { throw RuntimeError(.io, "Cannot inspect service plist") }
      return false
    }
    return true
  }

  private static func createOwnedDirectory(_ url: URL) throws {
    var info = stat()
    if lstat(url.path, &info) == 0 {
      guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
        throw RuntimeError(
          .invalidConfiguration, "Refusing an unsafe service plist directory: \(url.path)")
      }
      return
    }
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  static func targets(_ arguments: [String], stateDirectory: URL) -> Bool {
    arguments.contains(stateDirectory.standardizedFileURL.path)
  }

  /// A plist targets a state through its arguments or the state variables in its environment.
  static func targets(plist object: [String: Any], stateDirectory: URL) -> Bool {
    if let arguments = object["ProgramArguments"] as? [String],
      targets(arguments, stateDirectory: stateDirectory)
    {
      return true
    }
    let variables = object["EnvironmentVariables"] as? [String: Any] ?? [:]
    let path = stateDirectory.standardizedFileURL.path
    return ["MACUS_STATE_DIR", "TIM_STATE_DIR"].contains { variables[$0] as? String == path }
  }

  /// launchctl's reported environment carries the plist's variables plus launchd's own. Every
  /// variable the job is expected to have must match, and no other state may be selected.
  static func environmentMatches(_ reported: [String: String], expected: [String: String]?)
    -> Bool
  {
    guard let expected else {
      return reported["MACUS_STATE_DIR"] == nil && reported["TIM_STATE_DIR"] == nil
    }
    return expected.allSatisfy { reported[$0.key] == $0.value } && reported["TIM_STATE_DIR"] == nil
  }
}

enum LegacyService {
  static let labels = ["com.kritama.macus", "com.kritama.tama-incus-mac"]

  static func isLegacy(_ label: String) -> Bool {
    labels.contains(label) || label.hasPrefix("com.kritama.")
  }
}
