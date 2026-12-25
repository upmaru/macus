import CryptoKit
import Foundation
import Security
import Testing

@testable import Macus

struct DockerContextTests {
  @Test func enrollmentPresentsGeneratedClientCertificateWithoutBearer() async throws {
    try await expectEnrollment(with: P384.Signing.PrivateKey())
  }

  /// One P-384 key in 256 starts with a zero byte. macOS's openssl writes such a key one byte
  /// short, which SecPKCS12Import accepts while returning no identity.
  @Test func enrollmentPresentsCertificateForKeyWithLeadingZeroByte() async throws {
    let scalar = Data([0]) + Data(repeating: 0x5a, count: 47)
    try await expectEnrollment(with: P384.Signing.PrivateKey(rawRepresentation: scalar))
  }

  private func expectEnrollment(with key: P384.Signing.PrivateKey) async throws {
    let stage = try DockerCredentialStage()
    defer { stage.cleanup() }
    let credential = try await stage.generate(key: key, runner: ProcessCommandRunner()) { 5 }
    let savedKey = try #require(try GatewayEndpoint.readPrivate(stage.key))
    #expect(
      try P384.Signing.PrivateKey(pemRepresentation: String(decoding: savedKey, as: UTF8.self))
        .rawRepresentation == key.rawRepresentation)
    let gateway = try ScriptedGateway(clientFingerprint: credential.fingerprint) { _, _, _ in
      mustJSON(200, [:])
    }
    defer { gateway.stop() }

    let endpoint = try GatewayEndpoint.discover(stateDirectory: gateway.directory)
    try await HTTPSGatewayClient().enroll(
      endpoint, token: "fixture-bound-token", credential: credential.identity, timeout: 5)

    let request = try #require(gateway.requests().first)
    #expect(request.method == "POST")
    #expect(request.path == "/1.0/certificates")
    #expect(request.headers["authorization"] == nil)
    #expect(try jsonObject(request.body)["trust_token"] as? String == "fixture-bound-token")
  }

  @Test func certificateGenerationChecksTimeBeforeSigning() async throws {
    let stage = try DockerCredentialStage()
    defer { stage.cleanup() }
    do {
      _ = try await stage.generate(runner: ProcessCommandRunner()) {
        throw RuntimeError(.timeout, "Fixture deadline")
      }
      Issue.record("Expected expired deadline before signing the certificate")
    } catch let error as RuntimeError {
      #expect(error.code == .timeout)
    }
    #expect(try GatewayEndpoint.readPrivate(stage.certificate) == nil)
  }

  @Test func certificateGenerationReportsTheSigningStatus() async throws {
    let stage = try DockerCredentialStage()
    defer { stage.cleanup() }
    do {
      _ = try await stage.generate(runner: FailingSigner()) { 5 }
      Issue.record("Expected a signing failure")
    } catch let error as RuntimeError {
      #expect(error.code == .io)
      #expect(error.message.hasSuffix("openssl exited with status 7"))
      #expect(!error.message.contains("private detail"))
    }
  }

  @Test func cliSetsUpDockerThenReportsStatusAndDoctor() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    fixture.gateway.responder = { method, path, _ in
      let forwarding: [String: Any] = [
        "state": "ready",
        "nested_publications": "guest_only",
        "listeners": [
          ["port": 55432, "status": "conflict", "reason": "port_in_use", "upstream_failures": 2]
        ],
        "unsupported": [
          [
            "port": 5353, "protocol": "udp", "engine_address": "0.0.0.0", "container_port": 53,
            "container_id": "test",
          ]
        ],
      ]
      switch (method, path) {
      case ("GET", "/runtime/status"):
        return mustJSON(200, publicStatus(state: "ready"))
      case ("GET", "/runtime/capabilities"):
        return mustJSON(200, ["supported": true])
      case ("GET", "/runtime/health"):
        return mustJSON(200, ["protocol_version": 1])
      case ("POST", "/docker/engine"):
        return mustJSON(
          200, ["minimum": "1.24", "maximum": "1.57", "outdated": false, "forwarding": forwarding])
      case ("GET", "/docker/engine"):
        return mustJSON(
          200,
          [
            "engine": [
              "state": "ready", "minimum": "1.24", "maximum": "1.57", "outdated": true,
            ],
            "forwarding": forwarding,
          ])
      default:
        return mustJSON(404, [:])
      }
    }
    let setup = StartCapture()
    #expect(
      await fixture.cli(
        ["--json", "docker", "setup", "--forward-ports", "--docker-cli", fixture.executable.path],
        setup) == 0)
    let setupReport = try jsonObject(Data(setup.output.utf8))
    #expect(setupReport["enabled"] as? Bool == true)
    #expect(setupReport["negotiated_api"] as? String == "1.57")
    #expect(
      fixture.gateway.requests().prefix(2).map(\.path) == ["/runtime/status", "/docker/engine"])

    let posting = try #require(fixture.gateway.requests().first { $0.method == "POST" })
    #expect(try jsonObject(posting.body)["forward_ports"] as? Bool == true)
    let setupForwarding = try #require(setupReport["forwarding"] as? [String: Any])
    #expect(setupForwarding["state"] as? String == "ready")
    #expect(setupForwarding["nested_publications"] as? String == "guest_only")

    // The actual owner route persists this after ensuring the engine.
    try fixture.enableDocker()
    let status = StartCapture()
    #expect(
      await fixture.cli(
        ["--json", "docker", "status", "--docker-cli", fixture.executable.path], status) == 0)
    let statusReport = try jsonObject(Data(status.output.utf8))
    let engine = try #require(statusReport["engine"] as? [String: Any])
    #expect(engine["outdated"] as? Bool == true)
    #expect(engine["minimum"] as? String == "1.24")
    let portStatus = try #require(statusReport["forwarding"] as? [String: Any])
    #expect(portStatus["nested_publications"] as? String == "guest_only")
    let listeners = try #require(portStatus["listeners"] as? [[String: Any]])
    #expect(listeners.first?["upstream_failures"] as? Int == 2)
    #expect(statusReport["context_reachable"] as? Bool == true)
    #expect(statusReport["endpoint"] as? String == "tcp://127.0.0.1:\(fixture.gateway.port)")

    let doctor = StartCapture()
    #expect(await fixture.cli(["doctor"], doctor) == 0)
    #expect(doctor.output.contains("DOCKER_HOST"))
    #expect(doctor.output.contains("DOCKER_CONTEXT"))
    #expect(doctor.output.contains("1.57"))
    #expect(doctor.output.contains("127.0.0.1:55432"))
    #expect(doctor.output.contains("conflict (port in use), upstream failures: 2"))
    #expect(doctor.output.contains("0.0.0.0:5353/udp"))
    #expect(fixture.gateway.requests().filter { $0.method == "POST" }.count == 1)
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }

  @Test func forwardingCanBeDisabledWithoutSettingUpDockerAgain() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    try fixture.enableDocker()
    fixture.gateway.responder = { method, path, _ in
      guard method == "POST", path == "/docker/engine" else { return mustJSON(503, [:]) }
      let forwarding: [String: Any] = ["state": "disabled", "listeners": [], "unsupported": []]
      return mustJSON(200, ["forwarding": forwarding])
    }

    let capture = StartCapture()
    #expect(await fixture.cli(["--json", "docker", "setup", "--no-forward-ports"], capture) == 0)
    let report = try jsonObject(Data(capture.output.utf8))
    let forwarding = try #require(report["forwarding"] as? [String: Any])
    #expect(forwarding["state"] as? String == "disabled")
    let requests = fixture.gateway.requests()
    #expect(requests.map(\.path) == ["/docker/engine"])
    #expect(requests.map(\.method) == ["POST"])
    let posting = try #require(requests.first)
    #expect(try jsonObject(posting.body)["forward_ports"] as? Bool == false)
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
    #expect(try fixture.commandLog().isEmpty)
  }

  @Test func forwardingFlagsRejectConflictingOrUnrelatedCommands() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }

    for arguments in [
      ["docker", "setup", "--forward-ports", "--no-forward-ports"],
      ["docker", "setup", "--no-forward-ports", "--docker-set-default"],
      ["docker", "status", "--forward-ports"],
      ["start", "--docker", "--forward-ports"],
    ] {
      let capture = StartCapture()
      #expect(await fixture.cli(arguments, capture) == 2)
    }
    #expect(fixture.gateway.requests().isEmpty)
  }

  @Test func cliAcceptsDockerContextNamesWithPlusSigns() async throws {
    let fixture = try DockerContextFixture(name: "team+macus")
    defer { fixture.remove() }
    fixture.gateway.responder = { _, path, _ in
      if path == "/runtime/status" { return mustJSON(200, publicStatus(state: "ready")) }
      return mustJSON(200, ["minimum": "1.24", "maximum": "1.57", "outdated": false])
    }
    let capture = StartCapture()
    let command = [
      "--json", "docker", "setup", "--docker-cli", fixture.executable.path,
      "--docker-context", fixture.name,
    ]

    #expect(await fixture.cli(command, capture) == 0, "\(capture.error)")
    #expect(await fixture.enrollment.enrollments == 1)
    #expect(try jsonObject(Data(capture.output.utf8))["context"] as? String == fixture.name)
    #expect(
      try fixture.commandLog().contains(
        "--context team+macus version --format {{.Server.APIVersion}}"))
  }

  @Test func startWithDockerConnectsIncusBeforeVerifyingTheDockerContext() async throws {
    let pair = try PairFixture()
    defer { pair.remove() }
    let docker = try DockerContextFixture()
    defer { docker.remove() }
    let enrollment = FixtureDockerEnrollment(
      directory: pair.state, certificatePEM: FixtureCertificate.server.pem)
    _ = try pair.openRuntime()
    pair.launch.register(pair.runtimeJob(loaded: true))
    pair.launch.register(pair.serverJob(loaded: true))
    pair.probe.serving = true
    pair.probe.dockerEngineResponse = LocalHTTPResponse(
      status: 200, body: Data(#"{"minimum":"1.24","maximum":"1.57","outdated":false}"#.utf8))
    pair.environment = docker.environment
    let capture = StartCapture()
    let arguments = [
      "--json", "--progress", "none", "--timeout", successDeadline, "--incus", pair.tools.incus,
      "start", "--docker", "--docker-cli", docker.executable.path,
    ]

    #expect(
      await pair.run(arguments, capture: capture) {
        $0.dockerEnrollment = enrollment
      } == 0, "\(capture.error)")
    let result = try jsonObject(Data(capture.output.utf8))
    let report = try #require(result["docker"] as? [String: Any])
    #expect(result["ready"] as? Bool == true)
    #expect(try pair.tools.remoteAddresses()["macus"] != nil)
    #expect(report["negotiated_api"] as? String == "1.57")
    #expect(pair.probe.requests.last?.path == "/docker/engine")
    #expect(await enrollment.enrollments == 1)
  }

  @Test func stoppedRuntimeAndSSLGatewayLeaveDockerConfigurationUntouched() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    fixture.gateway.responder = { _, _, _ in mustJSON(200, publicStatus(state: "stopped")) }
    let stopped = StartCapture()
    #expect(await fixture.cli(["docker", "setup"], stopped) == 1)
    #expect(stopped.error.contains("stopped"))
    #expect(fixture.gateway.requests().map(\.path) == ["/runtime/status"])

    fixture.gateway.responder = { _, path, _ in
      if path == "/runtime/status" { return mustJSON(200, publicStatus(state: "ready")) }
      return mustJSON(
        503,
        [
          "error": "unavailable",
          "message":
            "Docker is served only when the gateway transport is teals (server/gateway.json).",
        ])
    }
    let ssl = StartCapture()
    #expect(await fixture.cli(["docker", "setup"], ssl) == 1)
    #expect(ssl.error.contains("teals"))
    #expect(
      fixture.gateway.requests().dropFirst().map(\.path) == ["/runtime/status", "/docker/engine"])
    #expect(try fixture.commandLog().isEmpty)
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }

  @Test func doctorReportsDisabledDockerWithoutInvokingTheCLI() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    fixture.gateway.responder = { _, path, _ in
      switch path {
      case "/runtime/status": return mustJSON(200, publicStatus(state: "ready"))
      case "/runtime/capabilities": return mustJSON(200, ["supported": true])
      case "/runtime/health": return mustJSON(200, ["protocol_version": 1])
      default: return mustJSON(404, [:])
      }
    }
    let capture = StartCapture()
    #expect(await fixture.cli(["--json", "doctor"], capture) == 0)
    let object = try jsonObject(Data(capture.output.utf8))
    let docker = try #require(object["docker"] as? [String: Any])
    let engine = try #require(docker["engine"] as? [String: Any])
    #expect(docker["enabled"] as? Bool == false)
    #expect(engine["state"] as? String == "not_set_up")
    #expect(try fixture.commandLog().isEmpty)
  }

  @Test func createsAndReusesContextThroughCommands() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }

    let created = try await fixture.setup()
    let reused = try await fixture.setup(setDefault: true)

    #expect(!created.reused)
    #expect(reused.reused)
    #expect(reused.serverVersion == "1.57")
    #expect(await fixture.enrollment.enrollments == 1)
    let commands = try fixture.commandLog()
    #expect(commands.filter { $0.hasPrefix("context create ") }.count == 1)
    #expect(commands.filter { $0.hasPrefix("context use ") } == ["context use macus"])
    #expect(
      try fixture.stagedDirectories(in: commands).allSatisfy {
        !FileManager.default.fileExists(atPath: $0)
      })
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }

  @Test func refusesConflictingEndpointBeforeEnrollmentOrMutation() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    let foreign = "tcp://127.0.0.1:12345"
    try foreign.write(to: fixture.endpointFile, atomically: true, encoding: .utf8)

    do {
      _ = try await fixture.setup()
      Issue.record("Expected a Docker context conflict")
    } catch let error as RuntimeError {
      #expect(error.code == .conflict)
      #expect(error.message.contains("--docker-context"))
    }
    #expect(await fixture.enrollment.enrollments == 0)
    #expect(
      try fixture.commandLog() == [
        "context ls --format {{.Name}}", "context inspect --format {{json .}} macus",
      ])
    #expect(try fixture.savedEndpoint() == foreign)
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }

  @Test func replacesUnenrolledCertificateAtSameEndpoint() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }

    _ = try await fixture.setup()
    let first = try fixture.savedCertificate()
    try fixture.removeTrust()
    let updated = try await fixture.setup()

    #expect(!updated.reused)
    #expect(await fixture.enrollment.enrollments == 2)
    #expect(try fixture.savedCertificate() != first)
    #expect(try fixture.commandLog().filter { $0.hasPrefix("context update ") }.count == 1)
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }

  @Test func restoresExistingContextIfNewCredentialsFailVerification() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    _ = try await fixture.setup()
    let previous = try fixture.savedCertificate()
    try fixture.removeTrust()
    try Data().write(to: fixture.failNextVersion)

    await #expect(throws: RuntimeError.self) { try await fixture.setup(setDefault: true) }

    #expect(try fixture.savedCertificate() == previous)
    let commands = try fixture.commandLog()
    #expect(commands.filter { $0.hasPrefix("context update ") }.count == 2)
    #expect(!commands.contains("context use macus"))
  }

  @Test func restoresExistingContextFilesIfDockerUpdateFailsPartway() async throws {
    let fixture = try DockerContextFixture()
    defer { fixture.remove() }
    _ = try await fixture.setup()
    let old = try fixture.savedCertificate()
    try fixture.removeTrust()
    try Data().write(to: fixture.failNextUpdate)

    await #expect(throws: RuntimeError.self) { try await fixture.setup(setDefault: true) }

    #expect(try fixture.savedCertificate() == old)
    let commands = try fixture.commandLog()
    #expect(commands.filter { $0.hasPrefix("context update ") }.count == 2)
    #expect(!commands.contains("context use macus"))
    #expect(
      try fixture.stagedDirectories(in: commands).allSatisfy {
        !FileManager.default.fileExists(atPath: $0)
      })
    #expect(try fixture.contextConfiguration() == fixture.originalConfiguration)
  }
}

private struct DockerContextFixture {
  let name: String
  let gateway: ScriptedGateway
  let directory: URL
  let configuration: URL
  let executable: URL
  let endpointFile: URL
  let failNextUpdate: URL
  let failNextVersion: URL
  let tls: URL
  let log: URL
  let enrollment: FixtureDockerEnrollment
  let originalConfiguration = Data("{\"currentContext\":\"other\"}\n".utf8)

  init(name: String = "macus") throws {
    self.name = name
    gateway = try ScriptedGateway { _, _, _ in mustJSON(200, publicStatus(state: "ready")) }
    directory = gateway.directory
    configuration = directory.appendingPathComponent("docker-conf", isDirectory: true)
    executable = directory.appendingPathComponent("docker")
    endpointFile = directory.appendingPathComponent("context-endpoint")
    failNextUpdate = directory.appendingPathComponent("fail-next-update")
    failNextVersion = directory.appendingPathComponent("fail-next-version")
    log = directory.appendingPathComponent("docker.log")
    tls = configuration.appendingPathComponent(
      "contexts/tls/\(GatewayDocument.sha256Hex(name))", isDirectory: true)
    let base64 = gateway.identity.certificate.base64EncodedString(
      options: [.lineLength64Characters, .endLineWithLineFeed])
    enrollment = FixtureDockerEnrollment(
      directory: directory,
      certificatePEM: "-----BEGIN CERTIFICATE-----\n" + base64 + "\n-----END CERTIFICATE-----\n")
    try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true)
    try originalConfiguration.write(to: configuration.appendingPathComponent("config.json"))
    try Data().write(to: log)
    try Self.script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
  }

  var environment: [String: String] {
    [
      "PATH": "\(directory.path):/usr/bin:/bin",
      "DOCKER_CONTEXT": "foreign",
      "DOCKER_HOST": "tcp://far-away:2376",
      "DOCKER_CONFIG": configuration.path,
      "FIXTURE_ENDPOINT": endpointFile.path,
      "FIXTURE_FAIL_NEXT_UPDATE": failNextUpdate.path,
      "FIXTURE_FAIL_NEXT_VERSION": failNextVersion.path,
      "FIXTURE_TLS": tls.path,
      "FIXTURE_LOG": log.path,
      "FIXTURE_NAME": name,
    ]
  }

  func cli(_ arguments: [String], _ capture: StartCapture) async -> Int32 {
    await MacusCLI.run(
      arguments: ["--state-dir", directory.path, "--timeout", "8"] + arguments,
      environment: environment, streams: capture.streams,
      overrides: StartupOverrides(dockerEnrollment: enrollment))
  }

  /// Records an enabled engine in the server's store, as a successful engine ensure does.
  func enableDocker() throws {
    gateway.control?.setDockerEngine([
      "enabled": true, "project": "macus-docker", "instance": "engine", "state": "ready",
    ])
  }

  func setup(setDefault: Bool = false) async throws -> DockerContextClient.SetupResult {
    let tools = DockerClientTools(
      runner: ProcessCommandRunner(), environment: environment, homeDirectory: directory)
    return try await DockerContextClient(tools: tools, enrollment: enrollment).setup(
      name: name, executable: executable.path, setDefault: setDefault,
      endpoint: GatewayEndpoint.discover(stateDirectory: directory), directory: directory,
      timeout: 8)
  }

  func commandLog() throws -> [String] {
    try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
  }

  func stagedDirectories(in commands: [String]) throws -> [String] {
    try commands.filter { $0.hasPrefix("context create ") || $0.hasPrefix("context update ") }.map {
      let match = try #require(
        $0.firstMatch(of: /ca=(\/private\/tmp\/macus-docker-[^ ,]+)\/ca\.pem/))
      return String(match.1).components(separatedBy: "/previous").first ?? String(match.1)
    }
  }

  func savedCertificate() throws -> Data {
    try Data(contentsOf: tls.appendingPathComponent("docker/cert.pem"))
  }

  func savedEndpoint() throws -> String {
    try String(contentsOf: endpointFile, encoding: .utf8)
  }

  func removeTrust() throws {
    try FileManager.default.removeItem(
      at: directory.appendingPathComponent("server/trusted-docker-certificates.json"))
  }

  func contextConfiguration() throws -> Data {
    try Data(contentsOf: configuration.appendingPathComponent("config.json"))
  }

  func remove() { gateway.stop() }

  private static let script = """
    #!/bin/sh
    set -eu
    umask 077
    [ -z "${DOCKER_HOST+x}" ] && [ -z "${DOCKER_CONTEXT+x}" ]
    printf '%s\\n' "$*" >> "$FIXTURE_LOG"
    if [ "$1" = --version ]; then printf 'Docker version 29.10.0\\n'; exit 0; fi
    case "$1/$2" in
      context/ls)
        if [ -f "$FIXTURE_ENDPOINT" ]; then printf '%s\\n' "$FIXTURE_NAME"; fi ;;
      context/inspect)
        endpoint=$(cat "$FIXTURE_ENDPOINT")
        printf '{"Name":"%s","Endpoints":{"docker":{"Host":"%s","SkipTLSVerify":false}},"Storage":{"TLSPath":"%s"}}\\n' "$FIXTURE_NAME" "$endpoint" "$FIXTURE_TLS" ;;
      context/create|context/update)
        [ "$3" = "--docker" ]; [ "$5" = "$FIXTURE_NAME" ]
        rm -rf "$FIXTURE_TLS/docker"
        if [ "$2" = "update" ] && [ -f "$FIXTURE_FAIL_NEXT_UPDATE" ]; then
          rm "$FIXTURE_FAIL_NEXT_UPDATE"
          exit 6
        fi
        mkdir -p "$FIXTURE_TLS/docker"
        oldifs=$IFS; IFS=,; set -- $4; IFS=$oldifs
        for item in "$@"; do
          field=${item%%=*}; value=${item#*=}
          case "$field" in
            host) printf '%s' "$value" > "$FIXTURE_ENDPOINT" ;;
            ca|cert|key)
              [ "$(stat -f '%Lp' "$value")" = "600" ]
              cp "$value" "$FIXTURE_TLS/docker/$field.pem"
              ;;
          esac
        done ;;
      context/use) ;;
      --context/*)
        [ "$2" = "$FIXTURE_NAME" ]
        [ "$3" = version ]; [ -s "$FIXTURE_TLS/docker/key.pem" ]
        if [ -f "$FIXTURE_FAIL_NEXT_VERSION" ]; then
          rm "$FIXTURE_FAIL_NEXT_VERSION"
          exit 8
        fi
        printf '%s\\n' '1.57' ;;
      *) exit 7 ;;
    esac
    """
}

private actor FixtureDockerEnrollment: DockerEnrollmentTransport {
  var enrollments = 0
  let directory: URL
  let certificatePEM: String

  init(directory: URL, certificatePEM: String) {
    self.directory = directory
    self.certificatePEM = certificatePEM
  }

  func certificate(_ endpoint: GatewayEndpoint, timeout: Int) -> Data {
    Data(certificatePEM.utf8)
  }

  func enroll(_ endpoint: GatewayEndpoint, token: String, credential: URLCredential, timeout: Int)
    async throws
  {
    let identity = try #require(credential.identity)
    var cert: SecCertificate?
    #expect(SecIdentityCopyCertificate(identity, &cert) == errSecSuccess)
    let fingerprint = HTTPSGatewayClient.fingerprint(try #require(cert))
    let tokenData = try #require(Data(base64Encoded: token))
    #expect(jsonString(try jsonObject(tokenData)["fingerprint"]) == endpoint.fingerprint)
    let issued = try await TrustTokenStore(stateDirectory: directory).list()
    #expect(issued.last?.scope == .docker)
    let payload = Data(
      """
      {"schema_version":1,"certificates":[{"fingerprint":"\(fingerprint)","name":"macus-docker",\
      "type":"client","certificate":"","description":"","created_at":"2026-01-01T00:00:00Z"}]}
      """.utf8)
    try GatewayDocument.writeExclusive(
      payload,
      to: directory.appendingPathComponent("server/trusted-docker-certificates.json"))
    enrollments += 1
  }
}

private struct FailingSigner: LocalCommandRunner {
  func run(
    executable: String, arguments: [String], environment: [String: String], timeout: Int
  ) async throws -> LocalCommandResult {
    LocalCommandResult(status: 7, stdout: Data(), stderr: Data("private detail".utf8))
  }
}
