import CryptoKit
import Darwin
import Foundation
import Security
import Testing

@testable import Macus

/// A self-signed P-256 certificate valid until 2126, standing in for the gateway certificate.
private let gatewayPEM = """
  -----BEGIN CERTIFICATE-----
  MIIBlzCCAT2gAwIBAgIUfJgy2Vl3NNQ6AHoLHshB3Biq7fcwCgYIKoZIzj0EAwIw
  IDEeMBwGA1UEAwwVbWFjdXMtZ2F0ZXdheS1maXh0dXJlMCAXDTI2MTExNzExMTkz
  OFoYDzIxMjYxMDI0MTExOTM4WjAgMR4wHAYDVQQDDBVtYWN1cy1nYXRld2F5LWZp
  eHR1cmUwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQ7i79aCK0hKNFliFUO/7WJ
  DnQJoNrMEG9omLUi9f+iCE2XF9brLHq9RuiEJWAQX47hkRs4PjRnXI9dOY3wgY9N
  o1MwUTAdBgNVHQ4EFgQUn9tujB4Tat58q5JMhltMa7WJpWYwHwYDVR0jBBgwFoAU
  n9tujB4Tat58q5JMhltMa7WJpWYwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQD
  AgNIADBFAiEAz2E7f5uglsCRoCFgT75xQNJ2XRLrrKOiy/h6mb+UBfQCIFcXSrmW
  gorELxn9Bq7hRcATsNfFyjEdyUloYutLT9ou
  -----END CERTIFICATE-----

  """
/// `openssl x509 -outform DER | shasum -a 256` of `gatewayPEM`.
private let gatewayFingerprint = "d2fef8cb2ac29c64cd990839b059f072fd00e8dba2a16c34151624e7a1738f61"

private struct TrustFixture {
  let root: URL
  let state: URL
  let outputs: URL
  let certificate: URL
  let server: ControlServerFixture
  var store: TrustTokenStore { TrustTokenStore(stateDirectory: state) }
  var gatewayDirectory: URL { state.appendingPathComponent("server", isDirectory: true) }

  init() throws {
    root = URL(fileURLWithPath: "/private/tmp/macus-trust-\(UUID().uuidString.prefix(8))")
    state = root.appendingPathComponent("state", isDirectory: true)
    outputs = root.appendingPathComponent("out", isDirectory: true)
    for directory in [root, state, outputs] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      guard chmod(directory.path, 0o700) == 0 else { throw RuntimeError(.io, "chmod failed") }
    }
    certificate = outputs.appendingPathComponent("gateway.crt")
    try Data(gatewayPEM.utf8).write(to: certificate)
    _ = chmod(certificate.path, 0o644)
    server = try ControlServerFixture(state: state)
  }

  func output(_ name: String) -> URL { outputs.appendingPathComponent(name) }
  func remove() {
    server.stop()
    try? FileManager.default.removeItem(at: root)
  }

  /// The server's records, with their verifiers.
  var records: [[String: Any]] { server.trustTokens }

  func issue(
    _ name: String = "laptop", addresses: [String] = ["macus.example.net:8443"],
    lifetime: TimeInterval = 3_600, output: String = "laptop.trust-token", now: Date = Date()
  ) async throws -> TrustTokenSummary {
    try await store.issue(
      name: name, addresses: addresses, serverCertificate: certificate,
      expiresAt: now.addingTimeInterval(lifetime), output: self.output(output), now: now)
  }
}

private func nativeToken(at url: URL) throws -> [String: Any] {
  let text = try String(contentsOf: url, encoding: .utf8)
  #expect(text.hasSuffix("\n"))
  let data = try #require(Data(base64Encoded: text.trimmingCharacters(in: .newlines)))
  return try JSONSerialization.jsonObject(with: data) as! [String: Any]
}

private func fileMode(_ url: URL) -> mode_t {
  var info = stat()
  _ = lstat(url.path, &info)
  return info.st_mode & 0o777
}

private func hex256(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Test func trustTokenIssuanceWritesTheServersNativeTokenAndSendsNoSecret() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let now = Date()
  let output = fixture.output("laptop.trust-token")

  let summary = try await fixture.issue(
    addresses: ["macus.example.net:8443", "[2001:db8::7]:8443"], lifetime: 7_200, now: now)

  // The exact shape `incus remote add NAME TOKEN` decodes (api.CertificateAddToken).
  let token = try nativeToken(at: output)
  #expect(Set(token.keys) == ["client_name", "fingerprint", "addresses", "secret", "expires_at"])
  #expect(token["client_name"] as? String == "laptop")
  #expect(token["fingerprint"] as? String == gatewayFingerprint)
  #expect(token["addresses"] as? [String] == ["macus.example.net:8443", "[2001:db8::7]:8443"])
  #expect(
    token["expires_at"] as? String == GatewayDocument.timestamp(now.addingTimeInterval(7_200)))
  let secret = try #require(token["secret"] as? String)
  #expect(fileMode(output) == 0o600)

  let records = fixture.records
  #expect(records.count == 1)
  #expect(records[0]["id"] as? String == summary.id)
  #expect(records[0]["verifier"] as? String == hex256(secret))
  #expect(records[0]["scope"] as? String == "incus")
  #expect(summary.redeemedAt == nil && summary.revokedAt == nil && summary.scope == .incus)
  // The request named the gateway certificate's fingerprint; the secret came only back.
  let requests = fixture.server.requests()
  #expect(requests.map(\.path) == ["/control/trust-tokens"])
  let body = try jsonObject(requests[0].body)
  #expect(body["server_fingerprint"] as? String == gatewayFingerprint)
  #expect(!String(decoding: requests[0].body, as: UTF8.self).contains(secret))
  // Issuance never writes gateway trust.
  #expect(
    !FileManager.default.fileExists(
      atPath: fixture.gatewayDirectory.appendingPathComponent("trusted-certificates.json").path))
}

@Test func trustTokenRefusalsSendNothing() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let manyAddresses = (1...9).map { "host\($0).example.net:8443" }
  let attempts: [@Sendable () async throws -> TrustTokenSummary] = [
    { try await fixture.issue("") },
    { try await fixture.issue("-laptop") },
    { try await fixture.issue("lap top") },
    { try await fixture.issue(addresses: []) },
    { try await fixture.issue(addresses: manyAddresses) },
    { try await fixture.issue(addresses: ["a.example.net:8443", "a.example.net:8443"]) },
    { try await fixture.issue(addresses: ["https://macus.example.net:8443"]) },
    { try await fixture.issue(addresses: ["macus.example.net"]) },
    { try await fixture.issue(addresses: ["macus.example.net:0"]) },
    { try await fixture.issue(addresses: ["macus.example.net:65536"]) },
    { try await fixture.issue(addresses: ["2001:db8::7:8443x"]) },
    { try await fixture.issue(addresses: ["[zz::1]:8443"]) },
    { try await fixture.issue(addresses: ["macus example:8443"]) },
    { try await fixture.issue(lifetime: 59) },
    { try await fixture.issue(lifetime: 30 * 86_400 + 1) },
    { try await fixture.issue(lifetime: -60) },
  ]
  for attempt in attempts {
    await #expect(throws: RuntimeError.self) { _ = try await attempt() }
  }
  #expect(fixture.server.requests().isEmpty)
  #expect(!FileManager.default.fileExists(atPath: fixture.output("laptop.trust-token").path))
  #expect(GatewayDocument.date(nil) == nil)
  #expect(TrustTokenStore.isAddress("127.0.0.1:8443"))
  #expect(TrustTokenStore.isAddress("[::1]:8443"))
}

@Test func trustTokenIssuanceRequiresTheGatewayCertificate() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let certificate = fixture.certificate

  func refused(_ contents: String, mode: mode_t = 0o644) async throws {
    try? FileManager.default.removeItem(at: certificate)
    try Data(contents.utf8).write(to: certificate)
    _ = chmod(certificate.path, mode)
    await #expect(throws: RuntimeError.self) { _ = try await fixture.issue() }
  }

  try await refused("not a certificate")
  try await refused(gatewayPEM + gatewayPEM)
  try await refused(gatewayPEM.replacingOccurrences(of: "MIIBlzCC", with: "MIIBlzCD"))
  try await refused(gatewayPEM, mode: 0o666)

  try? FileManager.default.removeItem(at: certificate)
  let real = fixture.output("real.crt")
  try Data(gatewayPEM.utf8).write(to: real)
  try FileManager.default.createSymbolicLink(at: certificate, withDestinationURL: real)
  await #expect(throws: RuntimeError.self) { _ = try await fixture.issue() }

  try FileManager.default.removeItem(at: certificate)
  await #expect(throws: RuntimeError.self) { _ = try await fixture.issue() }
  #expect(fixture.server.requests().isEmpty)

  try Data(gatewayPEM.utf8).write(to: certificate)
  _ = chmod(certificate.path, 0o644)
  #expect(try TrustTokenStore.certificateFingerprint(certificate) == gatewayFingerprint)
}

@Test func trustTokensListRedemptionsAndRevokeOnlyIssuedTokens() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  #expect(try await fixture.store.list().isEmpty)

  let laptop = try await fixture.issue("laptop", output: "laptop")
  let phone = try await fixture.issue("phone", output: "phone")
  // An existing output file is never replaced, and nothing is issued for it.
  await #expect(throws: RuntimeError.self) { _ = try await fixture.issue("again", output: "phone") }
  #expect(fixture.records.count == 2)
  fixture.server.redeemTrustToken(id: laptop.id, by: String(repeating: "b", count: 64))

  let listed = try await fixture.store.list()
  #expect(listed.map(\.id) == [laptop.id, phone.id])
  #expect(listed[0].redeemedAt != nil)
  #expect(listed[0].redeemedBy == String(repeating: "b", count: 64))
  #expect(listed[1].redeemedAt == nil)

  let revoked = try await fixture.store.revoke(id: phone.id)
  #expect(!revoked.alreadyRevoked)
  let first = try #require(revoked.record.revokedAt)
  let again = try await fixture.store.revoke(id: phone.id)
  #expect(again.alreadyRevoked && again.record.revokedAt == first)

  // A redeemed token cannot be revoked; its certificate is removed through Incus.
  do {
    _ = try await fixture.store.revoke(id: laptop.id)
    Issue.record("a redeemed token was revoked")
  } catch let error as RuntimeError {
    #expect(error.code == .conflict)
    #expect(error.message.contains("incus config trust remove"))
  }
  await #expect(throws: RuntimeError.self) {
    _ = try await fixture.store.revoke(id: "ffffffffffffffff")
  }
  await #expect(throws: RuntimeError.self) { _ = try await fixture.store.revoke(id: "nope") }
}

@Test func withoutARunningServerTrustTokenCommandsChangeNothing() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  fixture.server.stop()
  do {
    _ = try await fixture.issue()
    Issue.record("a trust token was issued without a server")
  } catch let error as RuntimeError {
    #expect(error.code == .unavailable && error.message.contains("not running"))
  }
  #expect(!FileManager.default.fileExists(atPath: fixture.output("laptop.trust-token").path))
  await #expect(throws: RuntimeError.self) { _ = try await fixture.store.list() }
}

@Test func serverTrustTokenCommandsNeverPrintTokens() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let state = fixture.state.path
  let certificate = fixture.certificate.path

  let before = Date()
  let human = try await runMacus([
    "--state-dir", state, "server", "trust", "token", "issue", "--name", "laptop",
    "--address", "macus.example.net:8443", "--server-certificate", certificate,
    "--output", fixture.output("human").path,
  ])
  let after = Date()
  #expect(human.status == 0, "\(human.stderr)")
  let humanToken = try nativeToken(at: fixture.output("human"))
  let humanRecord = fixture.records[0]
  let humanID = try #require(humanRecord["id"] as? String)
  #expect(human.stdout.contains("Trust token issued"))
  #expect(human.stdout.contains("server trust token revoke \(humanID)"))
  #expect(human.stdout.contains("incus remote add"))
  // The default lifetime is one hour from when the command ran. The server notes the
  // creation by its own clock, so that can be a second later. Times are whole seconds.
  let expires = try #require(GatewayDocument.date(humanRecord["expires_at"]))
  let hourAgo = expires.addingTimeInterval(-3_600)
  #expect(hourAgo > before.addingTimeInterval(-1) && hourAgo <= after)

  let json = try await runMacus([
    "--json", "--state-dir", state, "server", "trust", "token", "issue", "--name", "phone",
    "--address", "macus.example.net:8443", "--address", "203.0.113.7:8443",
    "--server-certificate", certificate, "--expires-in", "30d",
    "--output", fixture.output("json").path,
  ])
  #expect(json.status == 0, "\(json.stderr)")
  let jsonToken = try nativeToken(at: fixture.output("json"))
  let issued = try jsonObject(Data(json.stdout.utf8))["trust_token"] as! [String: Any]
  #expect(issued["name"] as? String == "phone")
  #expect(issued["addresses"] as? [String] == ["macus.example.net:8443", "203.0.113.7:8443"])
  #expect(issued["output"] as? String == fixture.output("json").path)
  #expect(issued["verifier"] == nil && issued["secret"] == nil)

  let tooLong = try await runMacus([
    "--state-dir", state, "server", "trust", "token", "issue", "--name", "tablet",
    "--address", "macus.example.net:8443", "--server-certificate", certificate,
    "--expires-in", "31d", "--output", fixture.output("long").path,
  ])
  #expect(tooLong.status != 0)
  #expect(!FileManager.default.fileExists(atPath: fixture.output("long").path))

  let list = try await runMacus([
    "--json", "--state-dir", state, "server", "trust", "token", "list",
  ])
  #expect(list.status == 0)
  let tokens = try jsonObject(Data(list.stdout.utf8))["trust_tokens"] as! [[String: Any]]
  #expect(tokens.map { $0["name"] as? String } == ["laptop", "phone"])
  #expect(tokens.allSatisfy { $0["verifier"] == nil })

  fixture.server.redeemTrustToken(id: humanID, by: String(repeating: "c", count: 64))
  let humanList = try await runMacus(["--state-dir", state, "server", "trust", "token", "list"])
  #expect(humanList.stdout.contains("Redeemed "))
  #expect(humanList.stdout.contains("by " + String(repeating: "c", count: 64)))
  #expect(humanList.stdout.contains("Active until"))

  let revoke = try await runMacus([
    "--json", "--state-dir", state, "server", "trust", "token", "revoke",
    try #require(issued["id"] as? String),
  ])
  #expect(revoke.status == 0)
  #expect(try jsonObject(Data(revoke.stdout.utf8))["already_revoked"] as? Bool == false)
  let revokedList = try await runMacus(["--state-dir", state, "server", "trust", "token", "list"])
  #expect(revokedList.stdout.contains("Revoked"))

  for result in [human, json, tooLong, list, humanList, revoke, revokedList] {
    for token in [humanToken, jsonToken] {
      let secret = token["secret"] as! String
      #expect(!result.stdout.contains(secret) && !result.stderr.contains(secret))
      #expect(!result.stdout.contains(hex256(secret)))
    }
    let raw = try String(contentsOf: fixture.output("human"), encoding: .utf8)
    #expect(!result.stdout.contains(raw.trimmingCharacters(in: .newlines)))
  }
  #expect(
    !FileManager.default.fileExists(
      atPath: fixture.gatewayDirectory.appendingPathComponent("trusted-certificates.json").path))
}

@Test func serverTrustTokenGrammarFailsBeforeAnyState() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let state = fixture.state.path
  let output = fixture.output("t").path
  let cert = fixture.certificate.path
  let base = ["server", "trust", "token", "issue"]
  let rejected: [[String]] = [
    base + ["--address", "a.example:1", "--server-certificate", cert, "--output", output],
    base + ["--name", "a", "--server-certificate", cert, "--output", output],
    base + ["--name", "a", "--address", "a.example:1", "--output", output],
    base + ["--name", "a", "--address", "a.example:1", "--server-certificate", cert],
    base + [
      "--name", "a", "--address", "a.example:1", "--server-certificate", "rel", "--output", output,
    ],
    base + [
      "--name", "a", "--name", "b", "--address", "a.example:1", "--server-certificate", cert,
      "--output", output,
    ],
    base + [
      "--name", "a", "--address", "a.example:1", "--server-certificate", cert, "--output", output,
      "--scope", "incus.read",
    ],
    ["server", "token", "issue", "--principal", "a", "--scope", "incus.read", "--name", "a"],
    ["server", "trust", "token", "list", "--name", "a"],
    ["--timeout", "5", "server", "trust", "token", "list"],
    ["server", "trust", "token", "revoke"],
    ["server", "trust", "token"],
    ["server", "trust"],
    ["runtime", "status", "--address", "a.example:1"],
  ]
  for arguments in rejected {
    let result = try await runMacus(["--state-dir", state] + arguments)
    #expect(result.status == 2, "\(arguments)")
    #expect(result.stdout.isEmpty)
  }
  #expect(!FileManager.default.fileExists(atPath: output))
  #expect(fixture.server.requests().isEmpty)

  let help = try await runMacus(["--help"])
  for text in ["server trust token issue", "--address", "--server-certificate", "--name"] {
    #expect(help.stdout.contains(text))
  }
}

private let appFingerprint = String(repeating: "c", count: 64)

/// The arguments the Macus app's helper passes, and one global `--state-dir`.
private func boundIssue(
  _ fixture: TrustFixture, output: String, fingerprint: String = appFingerprint,
  json: Bool = true
) -> [String] {
  [
    "--state-dir", fixture.state.path, "server", "trust", "token", "issue", "--name", "Macus.app",
    "--client-fingerprint", fingerprint, "--expires-in", "5m",
    "--output", fixture.output(output).path,
  ] + (json ? ["--json"] : [])
}

private func errorCode(_ result: CLIResult) throws -> String? {
  (try jsonObject(Data(result.stderr.utf8))["error"] as? [String: Any])?["code"] as? String
}

@Test func clientFingerprintIssuesATokenBoundToThePublishedEndpoint() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  try writeGatewayState(
    directory: fixture.state, url: "https://127.0.0.1:9443", fingerprint: gatewayFingerprint)
  let started = Date()

  let result = try await runMacus(boundIssue(fixture, output: "app"))
  #expect(result.status == 0, "\(result.stderr)")
  #expect(result.stderr.isEmpty)

  // The exact control request, and the only one.
  let requests = fixture.server.requests()
  #expect(requests.map(\.method) == ["POST"])
  #expect(requests.map(\.path) == ["/control/trust-tokens"])
  let body = try jsonObject(requests[0].body)
  #expect(
    Set(body.keys) == [
      "name", "addresses", "server_fingerprint", "scope", "expires_at", "client_fingerprint",
    ])
  #expect(body["name"] as? String == "Macus.app")
  #expect(body["addresses"] as? [String] == ["127.0.0.1:9443"])
  #expect(body["server_fingerprint"] as? String == gatewayFingerprint)
  #expect(body["scope"] as? String == "incus")
  #expect(body["client_fingerprint"] as? String == appFingerprint)
  let expires = try #require(GatewayDocument.date(body["expires_at"]))
  #expect((298...330).contains(expires.timeIntervalSince(started)))

  // The token is only in the new private file.
  let output = fixture.output("app")
  #expect(fileMode(output) == 0o600)
  let token = try nativeToken(at: output)
  #expect(token["fingerprint"] as? String == gatewayFingerprint)
  #expect(token["addresses"] as? [String] == ["127.0.0.1:9443"])
  let secret = try #require(token["secret"] as? String)
  let raw = try String(contentsOf: output, encoding: .utf8).trimmingCharacters(in: .newlines)

  // The whole reply: what the desktop pins as its fixture.
  let reply = try jsonObject(Data(result.stdout.utf8))
  #expect(Set(reply.keys) == ["trust_token"])
  let issued = try #require(reply["trust_token"] as? [String: Any])
  #expect(
    Set(issued.keys) == [
      "id", "name", "scope", "created_at", "expires_at", "revoked_at", "redeemed_at",
      "redeemed_by", "output", "addresses", "client_fingerprint", "state_directory",
    ])
  let id = try #require(issued["id"] as? String)
  #expect(id == fixture.records[0]["id"] as? String)
  #expect(issued["name"] as? String == "Macus.app")
  #expect(issued["scope"] as? String == "incus")
  #expect(issued["expires_at"] as? String == body["expires_at"] as? String)
  #expect(issued["output"] as? String == output.path)
  #expect(issued["addresses"] as? [String] == ["127.0.0.1:9443"])
  #expect(issued["client_fingerprint"] as? String == appFingerprint)
  #expect(issued["state_directory"] as? String == fixture.state.path)
  for key in ["revoked_at", "redeemed_at", "redeemed_by"] { #expect(issued[key] is NSNull) }

  let revoke = try await runMacus([
    "--state-dir", fixture.state.path, "server", "trust", "token", "revoke", id, "--json",
  ])
  #expect(revoke.status == 0, "\(revoke.stderr)")
  let revoked = try jsonObject(Data(revoke.stdout.utf8))
  #expect(Set(revoked.keys) == ["trust_token", "already_revoked", "state_directory"])
  #expect(revoked["already_revoked"] as? Bool == false)
  #expect(revoked["state_directory"] as? String == fixture.state.path)
  let record = try #require(revoked["trust_token"] as? [String: Any])
  #expect(
    Set(record.keys) == [
      "id", "name", "scope", "created_at", "expires_at", "revoked_at", "redeemed_at",
      "redeemed_by",
    ])
  #expect(record["id"] as? String == id && record["revoked_at"] is String)

  let human = try await runMacus(boundIssue(fixture, output: "human", json: false))
  #expect(human.status == 0, "\(human.stderr)")
  #expect(human.stdout.contains(appFingerprint))
  #expect(human.stdout.contains("only that client certificate"))
  let humanToken = try nativeToken(at: fixture.output("human"))
  let humanRaw = try String(contentsOf: fixture.output("human"), encoding: .utf8)
    .trimmingCharacters(in: .newlines)

  for text in [result, revoke, human].flatMap({ [$0.stdout, $0.stderr] }) {
    for hidden in [secret, raw, hex256(secret), humanToken["secret"] as! String, humanRaw] {
      #expect(!text.contains(hidden))
    }
  }
}

@Test func clientFingerprintGrammarFailsBeforeAnyRequest() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  try writeGatewayState(
    directory: fixture.state, url: "https://127.0.0.1:9443", fingerprint: gatewayFingerprint)
  let valid = boundIssue(fixture, output: "app")
  var rejected = [
    "", "laptop", String(repeating: "c", count: 63), String(repeating: "c", count: 65),
    String(repeating: "C", count: 64), String(repeating: "g", count: 64),
    String(repeating: "c", count: 63) + "\n", "sha256:" + String(repeating: "c", count: 57),
  ].map { boundIssue(fixture, output: "app", fingerprint: $0) }
  rejected += [
    valid + ["--address", "127.0.0.1:9443"],
    valid + ["--server-certificate", fixture.certificate.path],
    valid + ["--client-fingerprint", appFingerprint],
    valid + ["--scope", "docker"],
    valid.filter { $0 != "--name" && $0 != "Macus.app" },
    [
      "--json", "server", "trust", "token", "issue", "--name", "Macus.app", "--client-fingerprint",
      appFingerprint,
    ],
    ["--json", "server", "trust", "token", "list", "--client-fingerprint", appFingerprint],
    ["--json", "client", "setup", "--client-fingerprint", appFingerprint],
  ]
  for arguments in rejected {
    let result = try await runMacus(
      arguments, environment: ["MACUS_STATE_DIR": fixture.state.path])
    #expect(result.status == 2, "\(arguments)")
    #expect(result.stdout.isEmpty)
    #expect(try errorCode(result) == "invalid_request", "\(arguments)")
  }
  #expect(fixture.server.requests().isEmpty)
  #expect(!FileManager.default.fileExists(atPath: fixture.output("app").path))
  let help = try await runMacus(["--help"])
  #expect(help.stdout.contains("--client-fingerprint SHA256"))
}

@Test func clientFingerprintNeedsAPublishedEndpointAndARunningServer() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }

  let missing = try await runMacus(boundIssue(fixture, output: "app"))
  #expect(missing.status == 1 && missing.stdout.isEmpty)
  #expect(try errorCode(missing) == "unavailable")
  #expect(missing.stderr.contains("not published its endpoint"))
  #expect(fixture.server.requests().isEmpty)

  try writeGatewayState(
    directory: fixture.state, url: "https://127.0.0.1:9443", fingerprint: gatewayFingerprint)
  fixture.server.stop()
  let stopped = try await runMacus(boundIssue(fixture, output: "app"))
  #expect(stopped.status == 1 && stopped.stdout.isEmpty)
  #expect(try errorCode(stopped) == "unavailable")
  #expect(stopped.stderr.contains("not running"))
  #expect(fixture.records.isEmpty)
  #expect(!FileManager.default.fileExists(atPath: fixture.output("app").path))
}

@Test func aBoundTokenWithoutItsOutputFileIsNotIssuedOrIsRevoked() async throws {
  let fixture = try TrustFixture()
  defer {
    _ = chmod(fixture.outputs.path, 0o700)
    fixture.remove()
  }
  try writeGatewayState(
    directory: fixture.state, url: "https://127.0.0.1:9443", fingerprint: gatewayFingerprint)

  // A file that cannot be reserved: nothing is issued and an existing file is kept.
  try Data("mine".utf8).write(to: fixture.output("taken"))
  let taken = try await runMacus(boundIssue(fixture, output: "taken"))
  #expect(taken.status == 1 && taken.stdout.isEmpty)
  #expect(try errorCode(taken) == "conflict")
  #expect(try String(contentsOf: fixture.output("taken"), encoding: .utf8) == "mine")
  let absent = try await runMacus(boundIssue(fixture, output: "absent/app"))
  #expect(absent.status == 1 && absent.stdout.isEmpty)
  #expect(fixture.server.requests().isEmpty)

  // A directory that stops being writable once the server has issued the token.
  let outputs = fixture.outputs.path
  fixture.server.trustTokenIssued = { _ = chmod(outputs, 0o500) }
  let unwritable = try await runMacus(boundIssue(fixture, output: "app"))
  #expect(unwritable.status == 1 && unwritable.stdout.isEmpty)
  let records = fixture.records
  #expect(records.count == 1)
  let id = try #require(records[0]["id"] as? String)
  #expect(records[0]["revoked_at"] is String)
  #expect(
    fixture.server.requests().map(\.path) == [
      "/control/trust-tokens", "/control/trust-tokens/\(id)/revoke",
    ])
  // The reserved file never received the token.
  #expect(try Data(contentsOf: fixture.output("app")).isEmpty)
}

@Test func issuingWithoutAClientFingerprintIsUnchanged() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  // No endpoint is published: the owner's address and certificate are enough.
  let result = try await runMacus([
    "--json", "--state-dir", fixture.state.path, "server", "trust", "token", "issue",
    "--name", "laptop", "--address", "macus.example.net:8443",
    "--server-certificate", fixture.certificate.path, "--output", fixture.output("laptop").path,
  ])
  #expect(result.status == 0, "\(result.stderr)")
  let body = try jsonObject(try #require(fixture.server.requests().first).body)
  #expect(
    Set(body.keys) == ["name", "addresses", "server_fingerprint", "scope", "expires_at"])
  let issued = try #require(
    try jsonObject(Data(result.stdout.utf8))["trust_token"] as? [String: Any])
  #expect(
    Set(issued.keys) == [
      "id", "name", "scope", "created_at", "expires_at", "revoked_at", "redeemed_at",
      "redeemed_by", "output", "addresses",
    ])
}

@Test func boundTokensCarryTheClientFingerprintAndAreNeverWritten() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let client = String(repeating: "c", count: 64)
  let now = Date()
  let issued = try await fixture.store.issueBound(
    name: "incus-remote-macus", addresses: ["127.0.0.1:8443"],
    serverFingerprint: gatewayFingerprint, clientFingerprint: client,
    expiresAt: now.addingTimeInterval(300), now: now)

  let data = try #require(Data(base64Encoded: issued.token))
  let token = try JSONSerialization.jsonObject(with: data) as! [String: Any]
  #expect(Set(token.keys) == ["client_name", "fingerprint", "addresses", "secret", "expires_at"])
  #expect(token["fingerprint"] as? String == gatewayFingerprint)
  #expect(token["addresses"] as? [String] == ["127.0.0.1:8443"])
  let secret = try #require(token["secret"] as? String)

  let records = fixture.records
  #expect(records.count == 1)
  #expect(records[0]["id"] as? String == issued.summary.id)
  #expect(records[0]["client_fingerprint"] as? String == client)
  #expect(records[0]["verifier"] as? String == hex256(secret))
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: fixture.outputs.path) == ["gateway.crt"])
  // Listing and revocation treat it like any other token.
  #expect(try await fixture.store.list().map(\.id) == [issued.summary.id])
  #expect(try await fixture.store.revoke(id: issued.summary.id).alreadyRevoked == false)

  await #expect(throws: RuntimeError.self) {
    try await fixture.store.issueBound(
      name: "incus-remote-macus", addresses: ["127.0.0.1:8443"],
      serverFingerprint: gatewayFingerprint, clientFingerprint: "LAPTOP",
      expiresAt: now.addingTimeInterval(300), now: now)
  }
  #expect(fixture.records.count == 1)
}

@Test func dockerTokensAreBoundAndCarryTheirScope() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let client = String(repeating: "d", count: 64)
  let now = Date()
  let incus = try await fixture.issue()
  let docker = try await fixture.store.issueBound(
    name: "macus-docker", addresses: ["127.0.0.1:8443"],
    serverFingerprint: gatewayFingerprint, clientFingerprint: client,
    expiresAt: now.addingTimeInterval(300), scope: .docker, now: now)

  #expect(docker.summary.scope == .docker)
  #expect(docker.summary.jsonObject["scope"] as? String == "docker")
  // The native token is the same shape: the scope lives only in the server's record.
  let token =
    try JSONSerialization.jsonObject(with: try #require(Data(base64Encoded: docker.token)))
    as! [String: Any]
  #expect(Set(token.keys) == ["client_name", "fingerprint", "addresses", "secret", "expires_at"])

  let records = fixture.records
  #expect(records.map { $0["scope"] as? String } == ["incus", "docker"])
  #expect(records[1]["client_fingerprint"] as? String == client)
  #expect(try await fixture.store.list().map(\.scope) == [.incus, .docker])
  #expect(try await fixture.store.list().map(\.id) == [incus.id, docker.summary.id])
}

@Test func publicBoundTokensAlwaysCarryTheIncusScope() async throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  let now = Date()
  let issued = try await fixture.store.issueBound(
    name: "macus-app", addresses: ["127.0.0.1:8443"], serverFingerprint: gatewayFingerprint,
    clientFingerprint: String(repeating: "a", count: 64), expiresAt: now.addingTimeInterval(300),
    now: now)

  #expect(issued.summary.scope == .incus)
  let records = fixture.records
  #expect(records.count == 1)
  #expect(records[0]["scope"] as? String == "incus")
  #expect(records[0]["client_fingerprint"] as? String == String(repeating: "a", count: 64))
}

@Test func gatewayTrustEntriesSpanBothScopeFiles() throws {
  let fixture = try TrustFixture()
  defer { fixture.remove() }
  #expect(try GatewayTrust.entries(stateDirectory: fixture.state).isEmpty)

  try FileManager.default.createDirectory(
    at: fixture.gatewayDirectory, withIntermediateDirectories: true)
  _ = chmod(fixture.gatewayDirectory.path, 0o700)
  let incus = String(repeating: "1", count: 64)
  let docker = String(repeating: "2", count: 64)
  func write(_ name: String, _ records: [[String: Any]]) throws {
    try writePrivate(
      JSONSerialization.data(withJSONObject: ["schema_version": 1, "certificates": records]),
      to: fixture.gatewayDirectory.appendingPathComponent(name))
  }
  try write(
    "trusted-certificates.json",
    [
      [
        "fingerprint": incus, "name": "incus-remote-macus", "type": "client",
        "certificate": gatewayPEM, "description": "", "created_at": "2026-12-06T10:00:00Z",
      ]
    ])
  try write(
    "trusted-docker-certificates.json",
    [
      [
        "fingerprint": docker, "name": "macus-docker", "type": "client", "certificate": gatewayPEM,
        "description": "Docker Engine API only (docker scope)",
        "created_at": "2026-12-06T10:05:00+00:00",
      ]
    ])

  let entries = try GatewayTrust.entries(stateDirectory: fixture.state)
  #expect(entries.map(\.fingerprint) == [incus, docker])
  #expect(entries.map(\.scope) == [.incus, .docker])
  #expect(entries[0].createdAt == "2026-12-06T10:00:00Z")
  #expect(entries[1].createdAt == "2026-12-06T10:05:00+00:00")
  #expect(
    try GatewayTrust.entry(fingerprint: docker, stateDirectory: fixture.state)?.scope == .docker)
  #expect(
    try GatewayTrust.entry(
      fingerprint: String(repeating: "3", count: 64), stateDirectory: fixture.state) == nil)

  // A certificate under both scopes makes the server trust nothing, so reading refuses too.
  let complete: [String: Any] = [
    "fingerprint": incus, "name": "x", "type": "client", "certificate": gatewayPEM,
    "description": "", "created_at": "2026-12-06T10:00:00Z",
  ]
  try write("trusted-docker-certificates.json", [complete])
  #expect(throws: RuntimeError.self) { try GatewayTrust.entries(stateDirectory: fixture.state) }

  // So does any record the server would refuse: a missing field, another type, a restriction,
  // projects or a creation time that is not UTC.
  let other = String(repeating: "4", count: 64)
  for broken: [String: Any] in [
    complete.filter { $0.key != "certificate" },
    complete.filter { $0.key != "created_at" },
    complete.merging(["type": "token"]) { $1 },
    complete.merging(["restricted": true]) { $1 },
    complete.merging(["projects": ["default"]]) { $1 },
    complete.merging(["created_at": "2026-12-06T10:00:00+07:00"]) { $1 },
    complete.merging(["name": String(repeating: "n", count: 256)]) { $1 },
  ] {
    try write("trusted-docker-certificates.json", [broken.merging(["fingerprint": other]) { $1 }])
    #expect(throws: RuntimeError.self) { try GatewayTrust.entries(stateDirectory: fixture.state) }
  }
  // An explicit unrestricted, project-free record is accepted.
  try write(
    "trusted-docker-certificates.json",
    [complete.merging(["fingerprint": other, "restricted": false, "projects": []]) { $1 }])
  #expect(try GatewayTrust.entries(stateDirectory: fixture.state).count == 2)

  // An unsafe trust file is refused, not read.
  try write("trusted-docker-certificates.json", [])
  _ = chmod(
    fixture.gatewayDirectory.appendingPathComponent("trusted-certificates.json").path, 0o644)
  #expect(throws: RuntimeError.self) { try GatewayTrust.entries(stateDirectory: fixture.state) }
}

@Test func gatewayPinAcceptsOnlyThePinnedLeaf() throws {
  let certificate = try #require(pemCertificate(gatewayPEM))
  var trust: SecTrust?
  #expect(
    SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess
  )
  let serverTrust = try #require(trust)

  #expect(GatewayPin.fingerprint(certificate) == gatewayFingerprint)
  let accepted = try #require(GatewayPin(fingerprint: gatewayFingerprint).accept(serverTrust))
  #expect(accepted.leaf == SecCertificateCopyData(certificate) as Data)
  #expect(GatewayPin(fingerprint: String(repeating: "0", count: 64)).accept(serverTrust) == nil)
}
