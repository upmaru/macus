import Foundation
import Security
import Testing

@testable import Macus

struct DockerContextTests {
  @Test func enrollmentPresentsGeneratedClientCertificateWithoutBearer() async throws {
    let stage = try DockerCredentialStage()
    defer { stage.cleanup() }
    let credential = try await stage.generate(runner: ProcessCommandRunner(), timeout: 5)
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
  let gateway: ScriptedGateway
  let directory: URL
  let configuration: URL
  let executable: URL
  let endpointFile: URL
  let failNextUpdate: URL
  let tls: URL
  let log: URL
  let enrollment: FixtureDockerEnrollment
  let originalConfiguration = Data("{\"currentContext\":\"other\"}\n".utf8)

  init() throws {
    gateway = try ScriptedGateway { _, _, _ in mustJSON(200, publicStatus(state: "ready")) }
    directory = gateway.directory
    configuration = directory.appendingPathComponent("docker-conf", isDirectory: true)
    executable = directory.appendingPathComponent("fixture-docker")
    endpointFile = directory.appendingPathComponent("context-endpoint")
    failNextUpdate = directory.appendingPathComponent("fail-next-update")
    log = directory.appendingPathComponent("docker.log")
    tls = configuration.appendingPathComponent(
      "contexts/tls/\(GatewayDocument.sha256Hex("macus"))", isDirectory: true)
    enrollment = FixtureDockerEnrollment(gateway: gateway)
    try FileManager.default.createDirectory(at: configuration, withIntermediateDirectories: true)
    try originalConfiguration.write(to: configuration.appendingPathComponent("config.json"))
    try Data().write(to: log)
    try Self.script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
  }

  func setup(setDefault: Bool = false) async throws -> DockerContextResult {
    let tools = DockerClientTools(
      runner: ProcessCommandRunner(),
      environment: [
        "PATH": "/usr/bin:/bin",
        "DOCKER_CONTEXT": "foreign",
        "DOCKER_HOST": "tcp://far-away:2376",
        "DOCKER_CONFIG": configuration.path,
        "FIXTURE_ENDPOINT": endpointFile.path,
        "FIXTURE_FAIL_NEXT_UPDATE": failNextUpdate.path,
        "FIXTURE_TLS": tls.path,
        "FIXTURE_LOG": log.path,
      ], homeDirectory: directory)
    return try await DockerContextClient(tools: tools, enrollment: enrollment).setup(
      name: "macus", executable: executable.path, setDefault: setDefault,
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
    case "$1/$2" in
      context/ls)
        if [ -f "$FIXTURE_ENDPOINT" ]; then printf '%s\\n' macus; fi ;;
      context/inspect)
        endpoint=$(cat "$FIXTURE_ENDPOINT")
        printf '{"Name":"macus","Endpoints":{"docker":{"Host":"%s","SkipTLSVerify":false}},"Storage":{"TLSPath":"%s"}}\\n' "$endpoint" "$FIXTURE_TLS" ;;
      context/create|context/update)
        [ "$3" = "--docker" ]; [ "$5" = "macus" ]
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
      --context/macus)
        [ "$3" = version ]; [ -s "$FIXTURE_TLS/docker/key.pem" ]
        printf '%s\\n' '1.57' ;;
      *) exit 7 ;;
    esac
    """
}

private actor FixtureDockerEnrollment: DockerEnrollmentTransport {
  var enrollments = 0
  let gateway: ScriptedGateway

  init(gateway: ScriptedGateway) { self.gateway = gateway }

  func certificate(_ endpoint: GatewayEndpoint, timeout: Int) -> Data {
    let base64 = gateway.identity.certificate.base64EncodedString(
      options: [.lineLength64Characters, .endLineWithLineFeed])
    return Data(("-----BEGIN CERTIFICATE-----\n" + base64 + "\n-----END CERTIFICATE-----\n").utf8)
  }

  func enroll(_ endpoint: GatewayEndpoint, token: String, credential: URLCredential, timeout: Int)
    throws
  {
    let identity = try #require(credential.identity)
    var cert: SecCertificate?
    #expect(SecIdentityCopyCertificate(identity, &cert) == errSecSuccess)
    let fingerprint = HTTPSGatewayClient.fingerprint(try #require(cert))
    let tokenData = try #require(Data(base64Encoded: token))
    #expect(jsonString(try jsonObject(tokenData)["fingerprint"]) == endpoint.fingerprint)
    let issued = try TrustTokenStore(stateDirectory: gateway.directory).list()
    #expect(issued.last?.scope == .docker)
    let payload = Data(
      "{\"schema_version\":1,\"certificates\":[{\"fingerprint\":\"\(fingerprint)\"}]}".utf8)
    try GatewayDocument.writeExclusive(
      payload,
      to: gateway.directory.appendingPathComponent("server/trusted-docker-certificates.json"))
    enrollments += 1
  }
}
