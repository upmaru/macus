import CryptoKit
import Darwin
import Foundation
import Security

protocol DockerEnrollmentTransport: Sendable {
  func certificate(_ endpoint: GatewayEndpoint, timeout: Int) async throws -> Data
  func enroll(
    _ endpoint: GatewayEndpoint, token: String, credential: URLCredential, timeout: Int
  ) async throws
}

extension DockerContextClient {
  struct SetupResult: Sendable, Equatable {
    let name: String
    let endpoint: String
    let reused: Bool
    let serverVersion: String
  }
}

struct DockerContextClient: Sendable {
  static let defaultName = "macus"
  let tools: DockerClientTools
  let enrollment: any DockerEnrollmentTransport

  func setup(
    name: String, executable: String, setDefault: Bool, endpoint: GatewayEndpoint,
    directory: URL, timeout: Int
  ) async throws -> SetupResult {
    try Self.validateName(name)
    let lock = try lockConfiguration()
    defer { close(lock) }
    let address = try Self.address(endpoint.url)
    let existing = try await inspect(name, executable: executable, timeout: timeout)
    if let existing, Self.normalize(existing.host) != address {
      throw RuntimeError(
        .conflict, "Docker context \(name) points at a different endpoint. Choose --docker-context."
      )
    }
    let trust = GatewayTrust(stateDirectory: directory, scope: .docker)
    let reused =
      try existing.map {
        try canReuse($0, trust: trust, gateway: endpoint)
      } ?? false
    let serverVersion: String
    if reused {
      serverVersion = try await verifyAndSelect(
        name, executable: executable, setDefault: setDefault, timeout: timeout)
    } else {
      serverVersion = try await configure(
        name, executable: executable, address: address, endpoint: endpoint,
        trustTokens: TrustTokenStore(stateDirectory: directory), existing: existing,
        setDefault: setDefault, timeout: timeout)
    }
    return SetupResult(
      name: name, endpoint: address, reused: reused, serverVersion: serverVersion)
  }

  func verify(_ name: String, executable: String, timeout: Int) async throws -> String {
    let response = try await command(
      executable, ["--context", name, "version", "--format", "{{.Server.APIVersion}}"],
      timeout: timeout, failure: "Docker context \(name) could not reach the engine")
    let version = String(decoding: response.stdout, as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard version.wholeMatch(of: /[0-9]+\.[0-9]+/) != nil else {
      throw RuntimeError(.io, "Docker context \(name) did not report a server API version")
    }
    return version
  }

  private func verifyAndSelect(
    _ name: String, executable: String, setDefault: Bool, timeout: Int
  ) async throws -> String {
    let serverVersion = try await verify(name, executable: executable, timeout: timeout)
    if setDefault {
      _ = try await command(
        executable, ["context", "use", name], timeout: timeout,
        failure: "Docker could not select context (name)")
    }
    return serverVersion
  }

  private func configure(
    _ name: String, executable: String, address: String, endpoint: GatewayEndpoint,
    trustTokens: TrustTokenStore, existing: Context?, setDefault: Bool, timeout: Int
  ) async throws -> String {
    let stage = try DockerCredentialStage()
    defer { stage.cleanup() }
    let previous = try existing.map { try backup($0, in: stage) }
    try GatewayDocument.writeExclusive(
      try await enrollment.certificate(endpoint, timeout: tools.limit(timeout)), to: stage.ca)
    let credential = try await stage.generate(runner: tools.runner) { try tools.limit(timeout) }
    let issued = try await trustTokens.issueBound(
      name: "docker-context", addresses: [String(address.dropFirst("tcp://".count))],
      serverFingerprint: endpoint.fingerprint, clientFingerprint: credential.fingerprint,
      expiresAt: Date().addingTimeInterval(TimeInterval(IncusClientService.enrollmentLifetime)),
      scope: .docker)
    do {
      try await enrollment.enroll(
        endpoint, token: issued.token, credential: credential.identity,
        timeout: tools.limit(timeout))
    } catch {
      _ = try? await trustTokens.revoke(id: issued.summary.id)
      throw error
    }

    let arguments = endpointFlags(
      address: address, skipVerification: false,
      files: ["ca": stage.ca, "cert": stage.certificate, "key": stage.key])
    let action = existing == nil ? "create" : "update"
    do {
      _ = try await command(
        executable, ["context", action, "--docker", arguments, name], timeout: timeout,
        failure: "Docker could not \(action) context \(name)")
      return try await verifyAndSelect(
        name, executable: executable, setDefault: setDefault, timeout: timeout)
    } catch {
      // Docker rewrites metadata and TLS files separately. Keep the previous endpoint
      // and credentials when the update or verification fails.
      if let existing, let previous {
        let restored = endpointFlags(
          address: existing.host, skipVerification: existing.skipVerification, files: previous)
        let options = ["context", "update", "--docker", restored, name]
        var recoveryTools = tools
        recoveryTools.deadline = nil
        let recoveryClient = DockerContextClient(tools: recoveryTools, enrollment: enrollment)
        let recovery = Task.detached {
          try await recoveryClient.command(
            executable, options, timeout: min(timeout, 10),
            failure: "Docker could not restore context \(name)")
        }
        do {
          _ = try await recovery.value
        } catch {
          let recovered = try stage.retainPrevious()
          throw RuntimeError(
            .io,
            "Docker context \(name) could not be restored after its update failed. Previous TLS files are in \(recovered.path)."
          )
        }
      }
      throw error
    }
  }

  struct Context: Sendable {
    let host: String
    let skipVerification: Bool
    let tlsDirectory: URL?
  }

  func inspect(_ name: String, executable: String, timeout: Int) async throws -> Context? {
    try Self.validateName(name)
    let listing = try await command(
      executable, ["context", "ls", "--format", "{{.Name}}"], timeout: timeout,
      failure: "Docker could not list its contexts")
    guard
      String(decoding: listing.stdout, as: UTF8.self).split(whereSeparator: \.isNewline)
        .contains(Substring(name))
    else { return nil }

    let result = try await command(
      executable, ["context", "inspect", "--format", "{{json .}}", name],
      timeout: timeout, failure: "Docker could not inspect context \(name)")
    let object = try jsonObject(result.stdout)
    guard object["Name"] as? String == name,
      let endpoints = object["Endpoints"] as? [String: Any],
      let docker = endpoints["docker"] as? [String: Any],
      let host = docker["Host"] as? String,
      let skipVerification = docker["SkipTLSVerify"] as? Bool
    else { throw RuntimeError(.io, "Docker context \(name) has an invalid endpoint description") }
    let storage = object["Storage"] as? [String: Any]
    let tlsPath = storage?["TLSPath"] as? String
    let expected = tools.configurationDirectory.appendingPathComponent(
      "contexts/tls/\(GatewayDocument.sha256Hex(data: Data(name.utf8)))", isDirectory: true)
    let actual = tlsPath.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    guard actual?.path == expected.standardizedFileURL.path else {
      throw RuntimeError(.invalidConfiguration, "Docker context \(name) has an unexpected TLS path")
    }
    return Context(host: host, skipVerification: skipVerification, tlsDirectory: expected)
  }

  private func canReuse(
    _ context: Context, trust: GatewayTrust, gateway: GatewayEndpoint
  ) throws -> Bool {
    guard !context.skipVerification, context.tlsDirectory != nil,
      let ca = try read(context, "ca"),
      pemCertificateFingerprint(String(decoding: ca, as: UTF8.self)) == gateway.fingerprint,
      let cert = try read(context, "cert"), try read(context, "key") != nil,
      let fingerprint = pemCertificateFingerprint(String(decoding: cert, as: UTF8.self))
    else { return false }
    return try trust.trusts(fingerprint)
  }

  private func backup(_ context: Context, in stage: DockerCredentialStage) throws
    -> [String: URL]
  {
    try FileManager.default.createDirectory(
      at: stage.previous, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    var files: [String: URL] = [:]
    for field in ["ca", "cert", "key"] {
      guard let data = try read(context, field) else { continue }
      let destination = stage.previous.appendingPathComponent("\(field).pem")
      try GatewayDocument.writeExclusive(data, to: destination)
      files[field] = destination
    }
    return files
  }

  private func read(_ context: Context, _ field: String) throws -> Data? {
    guard let path = context.tlsDirectory?.appendingPathComponent("docker/\(field).pem") else {
      return nil
    }
    // Docker writes endpoint TLS files as 0600. Treat a missing file as missing material.
    return try GatewayEndpoint.readPrivate(path)
  }

  private func endpointFlags(address: String, skipVerification: Bool, files: [String: URL])
    -> String
  {
    let material = files.keys.sorted().compactMap { name in files[name].map { "\(name)=\($0.path)" }
    }
    return (["host=\(address)", "skip-tls-verify=\(skipVerification)"] + material)
      .joined(separator: ",")
  }

  private func lockConfiguration() throws -> Int32 {
    let directory = tools.configurationDirectory
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw RuntimeError(.io, "Cannot open the Docker configuration directory")
    }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw RuntimeError(
        .conflict, "Another setup is using the same Docker configuration directory")
    }
    return descriptor
  }

  private func command(
    _ executable: String, _ args: [String], timeout: Int, failure: String
  ) async throws -> LocalCommandResult {
    var environment = tools.environment
    for name in [
      "DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH",
      "DOCKER_API_VERSION",
    ] {
      environment.removeValue(forKey: name)
    }
    let result = try await tools.runner.run(
      executable: executable, arguments: args, environment: environment,
      timeout: try tools.limit(timeout),
      input: Data())
    guard result.status == 0 else {
      let detail = String(decoding: result.stderr.prefix(500), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let message = detail.isEmpty ? failure : "\(failure) (\(terminalSafe(detail)))"
      throw RuntimeError(.unavailable, message)
    }
    return result
  }

  static func validateName(_ name: String) throws {
    guard name != "default",
      name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.+-]+/) != nil
    else {
      throw RuntimeError(.invalidRequest, "--docker-context requires a valid named Docker context")
    }
  }

  static func address(_ url: URL) throws -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw RuntimeError(.invalidConfiguration, "The Macus gateway has no Docker TCP address")
    }
    components.scheme = "tcp"
    components.port = components.port ?? 443
    guard let url = components.url, let endpoint = normalize(url.absoluteString) else {
      throw RuntimeError(.invalidConfiguration, "The Macus gateway has no Docker TCP address")
    }
    return endpoint
  }

  static func normalize(_ input: String) -> String? {
    guard var parts = URLComponents(string: input), parts.scheme == "tcp", let host = parts.host,
      !host.isEmpty, let port = parts.port, (1...65_535).contains(port), parts.user == nil,
      parts.password == nil, parts.fragment == nil, parts.query == nil,
      parts.path.isEmpty || parts.path == "/"
    else { return nil }
    parts.host = host.lowercased()
    parts.path = ""
    return parts.url?.absoluteString
  }
}
