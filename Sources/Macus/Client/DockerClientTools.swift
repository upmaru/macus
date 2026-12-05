import Darwin
import Foundation

enum DockerPlugin: String, CaseIterable, Sendable {
  case compose
  case buildx

  var formula: String { "docker-\(rawValue)" }

  var qualifiedVersion: String {
    switch self {
    case .compose: "5.8.0"
    case .buildx: "0.39.1"
    }
  }

  var versionArguments: [String] {
    switch self {
    case .compose: ["compose", "version", "--short"]
    case .buildx: ["buildx", "version"]
    }
  }
}

struct DockerToolVersion: Sendable, Equatable {
  let available: Bool
  let version: String?
}

struct DockerToolchain: Sendable, Equatable {
  let executable: String
  let installed: Bool
  let cliVersion: DockerToolVersion
  let plugins: [DockerPlugin: DockerToolVersion]
}

/// Discovers the standard Docker CLI with the same PATH and Homebrew policy as Incus.
/// The Docker executable itself reports plugin availability, including caller-configured plugins.
struct DockerClientTools: Sendable {
  static let qualifiedCLIVersion = "29.10.0"

  let runner: any LocalCommandRunner
  let environment: [String: String]
  let homeDirectory: URL
  var deadline: ContinuousClock.Instant? = nil

  var configurationDirectory: URL {
    if let path = environment["DOCKER_CONFIG"], !path.isEmpty {
      return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }
    return homeDirectory.appendingPathComponent(".docker", isDirectory: true)
  }

  func discover(override: String?) throws -> String? {
    if let override {
      guard isAbsoluteExecutablePath(override),
        FileManager.default.isExecutableFile(atPath: override)
      else {
        throw RuntimeError(.invalidConfiguration, "--docker-cli must be an executable file")
      }
      return override
    }
    return executable(named: "docker", path: environment["PATH"] ?? "")
  }

  func prepare(override: String?, timeout: Int) async throws -> DockerToolchain {
    let resolved = try await resolve(override: override, timeout: timeout)
    let cliVersion = try await version(resolved.path, arguments: ["--version"], timeout: timeout)
    var plugins: [DockerPlugin: DockerToolVersion] = [:]
    for plugin in DockerPlugin.allCases {
      let observed = try await version(
        resolved.path, arguments: plugin.versionArguments, timeout: timeout)
      if !observed.available, let brew = resolved.brew,
        try await link(plugin, brew: brew, timeout: timeout)
      {
        plugins[plugin] = try await version(
          resolved.path, arguments: plugin.versionArguments, timeout: timeout)
      } else {
        plugins[plugin] = observed
      }
    }
    return DockerToolchain(
      executable: resolved.path, installed: resolved.installed, cliVersion: cliVersion,
      plugins: plugins)
  }

  /// Used by status and doctor. This reads versions without installing or linking anything.
  func observe(override: String?, timeout: Int) async throws -> DockerToolchain? {
    let path: String
    if let executable = try discover(override: override) {
      path = executable
    } else if let brew = brewExecutable(environment: environment),
      let executable = try await brewBinary("docker", brew: brew, timeout: timeout)
    {
      path = executable
    } else {
      return nil
    }
    let cliVersion = try await version(path, arguments: ["--version"], timeout: timeout)
    var plugins: [DockerPlugin: DockerToolVersion] = [:]
    for plugin in DockerPlugin.allCases {
      plugins[plugin] = try await version(
        path, arguments: plugin.versionArguments, timeout: timeout)
    }
    return DockerToolchain(
      executable: path, installed: false, cliVersion: cliVersion, plugins: plugins)
  }

  private func resolve(override: String?, timeout: Int) async throws -> (
    path: String, installed: Bool, brew: String?
  ) {
    let found = try discover(override: override)
    let brew = override == nil ? brewExecutable(environment: environment) : nil
    if let found { return (found, false, brew) }
    guard let brew else {
      throw RuntimeError(
        .unavailable,
        "Docker CLI was not found on PATH and Homebrew is not installed. Install Docker or pass --docker-cli."
      )
    }
    if let existing = try await brewBinary("docker", brew: brew, timeout: timeout) {
      return (existing, false, brew)
    }
    try await install("docker", using: brew, timeout: timeout)
    guard let path = try await brewBinary("docker", brew: brew, timeout: timeout) else {
      throw RuntimeError(
        .unavailable, "Homebrew installed docker but the executable was not found under its prefix")
    }
    return (path, true, brew)
  }

  private func link(_ plugin: DockerPlugin, brew: String, timeout: Int) async throws -> Bool {
    let directory = configurationDirectory.appendingPathComponent("cli-plugins", isDirectory: true)
    let destination = directory.appendingPathComponent(plugin.formula)
    // lstat sees dangling caller-owned links as well as regular files.
    var info = stat()
    if lstat(destination.path, &info) == 0 { return false }
    guard errno == ENOENT else {
      throw RuntimeError(.io, "Cannot inspect the location for \(plugin.formula)")
    }

    var path = try await brewBinary(plugin.formula, brew: brew, timeout: timeout)
    if path == nil {
      try await install(plugin.formula, using: brew, timeout: timeout)
      path = try await brewBinary(plugin.formula, brew: brew, timeout: timeout)
    }
    guard let path else {
      throw RuntimeError(
        .unavailable,
        "Homebrew installed \(plugin.formula) but the plugin was not found under its prefix")
    }
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // symlink is exclusive. If another setup created the entry during the install, keep it.
    guard symlink(path, destination.path) != 0 else { return true }
    if errno == EEXIST { return true }
    throw RuntimeError(.io, "Cannot link \(plugin.formula) in the Docker configuration directory")
  }

  private func brewBinary(_ formula: String, brew: String, timeout: Int) async throws -> String? {
    let relativePaths =
      formula == "docker"
      ? ["bin/docker"]
      : ["lib/docker/cli-plugins/\(formula)", "bin/\(formula)"]
    for arguments in [["--prefix", formula], ["--prefix"]] {
      let result = try await run(brew, arguments, environment: environment, timeout: timeout)
      let prefix = String(decoding: result.stdout, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard result.status == 0, isAbsoluteExecutablePath(prefix) else { continue }
      let root = URL(fileURLWithPath: prefix, isDirectory: true)
      for relativePath in relativePaths {
        let candidate = root.appendingPathComponent(relativePath).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
      }
    }
    return nil
  }

  private func install(_ formula: String, using brew: String, timeout: Int) async throws {
    var installEnvironment = environment
    if installEnvironment["HOMEBREW_NO_AUTO_UPDATE"] == nil {
      installEnvironment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
    }
    let result = try await run(
      brew, ["install", formula], environment: installEnvironment, timeout: timeout)
    guard result.status == 0 else {
      let detail = String(decoding: result.stderr.prefix(500), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let message =
        detail.isEmpty
        ? "Homebrew install of \(formula) failed"
        : "Homebrew install of \(formula) failed (\(terminalSafe(detail)))"
      throw RuntimeError(.io, message)
    }
  }

  private func version(_ path: String, arguments: [String], timeout: Int) async throws
    -> DockerToolVersion
  {
    let result = try await run(path, arguments, environment: environment, timeout: timeout)
    guard result.status == 0 else { return DockerToolVersion(available: false, version: nil) }
    let output = String(decoding: result.stdout, as: UTF8.self)
    let version = output.firstMatch(of: /\bv?([0-9]+\.[0-9]+\.[0-9]+(?:[-+][[:alnum:].+-]+)?)/)
      .map { String($0.1) }
    return DockerToolVersion(available: true, version: version)
  }

  func limit(_ timeout: Int) throws -> Int {
    guard let deadline else { return timeout }
    try Task.checkCancellation()
    let remaining = ContinuousClock.now.duration(to: deadline).components.seconds
    guard remaining >= 1 else { throw RuntimeError(.timeout, "Docker setup deadline exceeded") }
    return min(timeout, Int(remaining))
  }

  private func run(
    _ executable: String, _ arguments: [String], environment: [String: String], timeout: Int
  ) async throws -> LocalCommandResult {
    try await runner.run(
      executable: executable, arguments: arguments, environment: environment,
      timeout: try limit(timeout),
      input: Data())
  }
}
