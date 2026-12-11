import CryptoKit
import Darwin
import Foundation
import Testing

@testable import Macus

/// A private state directory (0700, under /private/tmp), a private output directory, and,
/// unless `serving` is false, the server's control socket (`ControlServerFixture`).
private struct AdminFixture {
  let state: URL
  let outputs: URL
  let server: ControlServerFixture?
  var store: BearerTokenStore { BearerTokenStore(stateDirectory: state) }

  init(serving: Bool = true) throws {
    let root = URL(fileURLWithPath: "/private/tmp/macus-admin-\(UUID().uuidString.prefix(8))")
    state = root.appendingPathComponent("state", isDirectory: true)
    outputs = root.appendingPathComponent("out", isDirectory: true)
    for directory in [root, state, outputs] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      guard chmod(directory.path, 0o700) == 0 else { throw RuntimeError(.io, "chmod failed") }
    }
    server = serving ? try ControlServerFixture(state: state) : nil
  }

  func output(_ name: String) -> URL { outputs.appendingPathComponent(name) }

  func remove() {
    server?.stop()
    try? FileManager.default.removeItem(at: state.deletingLastPathComponent())
  }

  var records: [[String: Any]] { server?.bearerTokens ?? [] }
}

private func mode(_ url: URL) -> mode_t {
  var info = stat()
  _ = lstat(url.path, &info)
  return info.st_mode & 0o777
}

private func token(at url: URL) throws -> (id: String, secret: String) {
  let text = try String(contentsOf: url, encoding: .utf8)
  #expect(text.hasSuffix("\n"))
  let parts = text.trimmingCharacters(in: .newlines).split(separator: ".").map(String.init)
  #expect(parts.count == 3 && parts[0] == "macus")
  return (parts[1], parts[2])
}

private func sha256(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Test func issuanceWritesOnlyTheTokenToANewPrivateFileAndTheServerKeepsItsVerifier() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let now = Date()
  let output = fixture.output("laptop.token")

  let summary = try await fixture.store.issue(
    principal: "laptop", scopes: ["incus.read", "runtime.write"],
    expiresAt: now.addingTimeInterval(3_600), output: output, now: now)

  let (id, secret) = try token(at: output)
  #expect(id == summary.id && id.count == 16)
  #expect(secret.count == 43)
  #expect(mode(output) == 0o600)
  #expect(summary.principal == "laptop" && summary.scopes == ["incus.read", "runtime.write"])
  #expect(summary.expiresAt == GatewayDocument.timestamp(now.addingTimeInterval(3_600)))

  let records = fixture.records
  #expect(records.count == 1)
  #expect(records[0]["verifier"] as? String == sha256(secret))
  // The request named the token's principal and scopes; no secret travelled to the server.
  let requests = fixture.server!.requests()
  #expect(requests.map(\.path) == ["/control/tokens"])
  #expect(!String(decoding: requests[0].body, as: UTF8.self).contains(secret))
  // Nothing besides the socket and the token file was created.
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: fixture.store.gatewayDirectory.path)
      == ["control.sock"])
}

@Test func nativeScopesAreIssuedOnlyWhenNamed() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let composite = try await fixture.store.issue(
    principal: "agent", scopes: ["incus.read", "incus.write", "incus.exec", "incus.delete"],
    expiresAt: nil, output: fixture.output("composite"))
  #expect(!composite.scopes.contains { $0.hasPrefix("incus.native.") })
  let native = try await fixture.store.issue(
    principal: "admin-agent", scopes: ["incus.read", "incus.native.read", "incus.native.admin"],
    expiresAt: nil, output: fixture.output("native"))
  #expect(native.scopes == ["incus.read", "incus.native.read", "incus.native.admin"])
  #expect(
    BearerTokenStore.scopes.filter { $0.hasPrefix("incus.native.") } == [
      "incus.native.read", "incus.native.write", "incus.native.delete", "incus.native.admin",
    ])
}

@Test func issuanceRefusesUnsupportedScopesPrincipalsAndExpiryBeforeAnyRequest() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let now = Date()
  let cases: [(String, [String], Date?)] = [
    ("laptop", ["incus.native.instances.write"], nil),
    ("laptop", ["incus.read", "incus.native"], nil),
    ("laptop", ["admin"], nil),
    ("laptop", ["incus.read", "incus.read"], nil),
    ("laptop", [], nil),
    ("", ["incus.read"], nil),
    ("has space", ["incus.read"], nil),
    ("-leading", ["incus.read"], nil),
    (BearerTokenStore.localPrincipal, ["runtime.read"], nil),
    ("laptop", ["incus.read"], now.addingTimeInterval(-1)),
  ]
  for (principal, scopes, expiry) in cases {
    await #expect(throws: RuntimeError.self) {
      try await fixture.store.issue(
        principal: principal, scopes: scopes, expiresAt: expiry, output: fixture.output("t"),
        now: now)
    }
  }
  #expect(!FileManager.default.fileExists(atPath: fixture.output("t").path))
  #expect(fixture.server!.requests().isEmpty)
}

@Test func issuanceNeverReplacesAFileOrWritesToAnUnsafeDirectory() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let existing = fixture.output("existing")
  try Data("keep me\n".utf8).write(to: existing)

  await #expect(throws: RuntimeError.self) {
    try await fixture.store.issue(
      principal: "laptop", scopes: ["incus.read"], expiresAt: nil, output: existing)
  }
  #expect(try String(contentsOf: existing, encoding: .utf8) == "keep me\n")

  // A symbolic link at the destination is not followed.
  let target = fixture.output("target")
  try Data("target\n".utf8).write(to: target)
  let link = fixture.output("link")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
  await #expect(throws: RuntimeError.self) {
    try await fixture.store.issue(
      principal: "laptop", scopes: ["incus.read"], expiresAt: nil, output: link)
  }
  #expect(try String(contentsOf: target, encoding: .utf8) == "target\n")

  // Group-writable and missing destination directories are refused.
  let shared = fixture.outputs.appendingPathComponent("shared", isDirectory: true)
  try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
  _ = chmod(shared.path, 0o770)
  for output in [
    shared.appendingPathComponent("t"), fixture.outputs.appendingPathComponent("missing/t"),
  ] {
    await #expect(throws: RuntimeError.self) {
      try await fixture.store.issue(
        principal: "laptop", scopes: ["incus.read"], expiresAt: nil, output: output)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }
  // Refused before any record was issued.
  #expect(fixture.records.isEmpty)
}

@Test func revocationIsIdempotentAndUnknownIDsAreNotFound() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let issued = try await fixture.store.issue(
    principal: "laptop", scopes: ["incus.read"], expiresAt: nil, output: fixture.output("t"))
  let first = try await fixture.store.revoke(id: issued.id)
  #expect(!first.alreadyRevoked && first.record.revokedAt != nil)
  let second = try await fixture.store.revoke(id: issued.id)
  #expect(second.alreadyRevoked && second.record.revokedAt == first.record.revokedAt)
  #expect(try await fixture.store.list().map(\.revokedAt) == [first.record.revokedAt])

  do {
    _ = try await fixture.store.revoke(id: "ffffffffffffffff")
    Issue.record("an unknown ID was revoked")
  } catch let error as RuntimeError {
    #expect(error.code == .notFound && error.message == "No bearer token has ID ffffffffffffffff")
  }
  await #expect(throws: RuntimeError.self) { try await fixture.store.revoke(id: "../x") }
}

@Test func withoutARunningServerTokenCommandsSayHowToStartItAndChangeNothing() async throws {
  let fixture = try AdminFixture(serving: false)
  defer { fixture.remove() }
  for attempt in [
    { _ = try await fixture.store.list() },
    {
      _ = try await fixture.store.issue(
        principal: "laptop", scopes: ["incus.read"], expiresAt: nil, output: fixture.output("t"))
    },
    { _ = try await fixture.store.revoke(id: "0123456789abcdef") },
    { _ = try await fixture.store.prepareLocalCredential() },
  ] as [@Sendable () async throws -> Void] {
    do {
      try await attempt()
      Issue.record("a token command succeeded without a server")
    } catch let error as RuntimeError {
      #expect(error.code == .unavailable)
      #expect(error.message.contains("The Macus server is not running"))
      #expect(error.message.contains("macus start"))
    }
  }
  #expect(!FileManager.default.fileExists(atPath: fixture.output("t").path))
  #expect(!FileManager.default.fileExists(atPath: fixture.store.gatewayDirectory.path))

  let result = try await runMacus([
    "--state-dir", fixture.state.path, "server", "token", "list",
  ])
  #expect(result.status == 1)
  #expect(result.stderr.contains("The Macus server is not running"))
}

@Test func concurrentIssuanceKeepsEveryRecord() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let store = fixture.store
  let outputs = (0..<12).map { fixture.output("t\($0)") }
  try await withThrowingTaskGroup(of: String.self) { group in
    for output in outputs {
      group.addTask {
        try await store.issue(
          principal: "ci", scopes: ["incus.read"], expiresAt: nil, output: output
        ).id
      }
    }
    var ids = Set<String>()
    for try await id in group { ids.insert(id) }
    #expect(ids.count == outputs.count)
  }
  let records = fixture.records
  #expect(records.count == outputs.count)
  for output in outputs {
    let (id, secret) = try token(at: output)
    #expect(
      records.contains { $0["id"] as? String == id && $0["verifier"] as? String == sha256(secret) })
  }
}

@Test func theLocalCLICredentialIsKeptWhileCurrentAndReplacedOtherwise() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let store = fixture.store
  #expect(try await store.prepareLocalCredential() == true)
  #expect(mode(store.localCredentialFile) == 0o600)
  let first = try String(contentsOf: store.localCredentialFile, encoding: .utf8)
  #expect(try await store.prepareLocalCredential() == false)
  #expect(try String(contentsOf: store.localCredentialFile, encoding: .utf8) == first)

  // A revoked or missing file is replaced; the server revokes the earlier record.
  let id = first.split(separator: ".")[1]
  _ = try await store.revoke(id: String(id))
  #expect(try await store.prepareLocalCredential() == true)
  unlink(store.localCredentialFile.path)
  #expect(try await store.prepareLocalCredential() == true)
  let local = fixture.records.filter {
    $0["principal"] as? String == BearerTokenStore.localPrincipal
  }
  #expect(local.count == 3)
  #expect(local.filter { $0["state"] as? String == "active" }.count == 1)
  let leftovers = try FileManager.default.contentsOfDirectory(
    atPath: store.gatewayDirectory.path
  ).filter { $0.hasSuffix(".tmp") }
  #expect(leftovers.isEmpty)
}

@Test func serverTokenCommandsNeverPrintSecretsOrTouchTheRuntime() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  // A live runtime control socket and runtime disks in the same state directory.
  let runtime = try ScriptedSocket(name: "runtime.sock", directory: fixture.state) { _, _, _ in
    mustJSON(200, statusObject(state: "ready", incus: "/tmp/incus.sock"))
  }
  defer { runtime.stop() }
  let disks = fixture.state.appendingPathComponent("runtime", isDirectory: true)
  try FileManager.default.createDirectory(at: disks, withIntermediateDirectories: false)
  let disk = disks.appendingPathComponent("root.raw")
  try Data(repeating: 7, count: 4096).write(to: disk)
  let diskBefore = try FileManager.default.attributesOfItem(atPath: disk.path)
  let state = fixture.state.path

  let human = try await runMacus([
    "--state-dir", state, "server", "token", "issue", "--principal", "laptop",
    "--scope", "incus.read", "--scope", "runtime.read", "--expires-in", "30d",
    "--output", fixture.output("human").path,
  ])
  #expect(human.status == 0)
  let humanToken = try token(at: fixture.output("human"))
  #expect(human.stdout.contains("Bearer token issued"))
  #expect(human.stdout.contains(humanToken.id))
  #expect(human.stdout.contains("server token revoke \(humanToken.id)"))

  let json = try await runMacus([
    "--json", "--state-dir", state, "server", "token", "issue", "--principal", "ci@host",
    "--scope", "incus.exec", "--output", fixture.output("json").path,
  ])
  #expect(json.status == 0)
  let jsonToken = try token(at: fixture.output("json"))
  let issued = try jsonObject(Data(json.stdout.utf8))["token"] as! [String: Any]
  #expect(issued["id"] as? String == jsonToken.id)
  #expect(issued["expires_at"] is NSNull)
  #expect(issued["output"] as? String == fixture.output("json").path)
  #expect(issued["verifier"] == nil)

  let list = try await runMacus(["--json", "--state-dir", state, "server", "token", "list"])
  #expect(list.status == 0)
  let tokens = try jsonObject(Data(list.stdout.utf8))["tokens"] as! [[String: Any]]
  #expect(tokens.map { $0["id"] as? String } == [humanToken.id, jsonToken.id])
  #expect(tokens.allSatisfy { $0["verifier"] == nil })

  let humanList = try await runMacus(["--state-dir", state, "server", "token", "list"])
  #expect(humanList.stdout.contains("Active until"))
  #expect(humanList.stdout.contains("Active, no expiry"))

  let revoke = try await runMacus([
    "--json", "--state-dir", state, "server", "token", "revoke", humanToken.id,
  ])
  #expect(revoke.status == 0)
  #expect(try jsonObject(Data(revoke.stdout.utf8))["already_revoked"] as? Bool == false)
  let revokedList = try await runMacus(["--state-dir", state, "server", "token", "list"])
  #expect(revokedList.stdout.contains("Revoked"))

  let unknown = try await runMacus([
    "--state-dir", state, "server", "token", "revoke", "ffffffffffffffff",
  ])
  #expect(unknown.status == 1)

  for result in [human, json, list, humanList, revoke, revokedList, unknown] {
    for secret in [humanToken.secret, jsonToken.secret] {
      #expect(!result.stdout.contains(secret))
      #expect(!result.stderr.contains(secret))
    }
    #expect(!result.stdout.contains(sha256(humanToken.secret)))
  }

  try await Task.sleep(for: .milliseconds(50))
  #expect(runtime.requests().isEmpty)
  #expect(try Data(contentsOf: disk) == Data(repeating: 7, count: 4096))
  let diskAfter = try FileManager.default.attributesOfItem(atPath: disk.path)
  #expect(diskAfter[.modificationDate] as? Date == diskBefore[.modificationDate] as? Date)
  #expect(
    !FileManager.default.fileExists(
      atPath: fixture.state.appendingPathComponent("config.json").path))
}

@Test func serverTokenGrammarFailsBeforeAnyState() async throws {
  let fixture = try AdminFixture()
  defer { fixture.remove() }
  let state = fixture.state.path
  let output = fixture.output("t").path
  let rejected: [[String]] = [
    ["server", "token", "issue", "--scope", "incus.read", "--output", output],
    ["server", "token", "issue", "--principal", "laptop", "--output", output],
    ["server", "token", "issue", "--principal", "laptop", "--scope", "incus.read"],
    ["server", "token", "issue", "--principal", "a", "--scope", "incus.read", "--output", "rel"],
    [
      "server", "token", "issue", "--principal", "a", "--scope", "incus.read", "--output", output,
      "--expires-in", "30",
    ],
    [
      "server", "token", "issue", "--principal", "a", "--scope", "incus.read", "--output", output,
      "--expires-in", "30s",
    ],
    [
      "server", "token", "issue", "--principal", "a", "--principal", "b", "--scope", "incus.read",
      "--output", output,
    ],
    ["--timeout", "5", "server", "token", "list"],
    ["server", "token", "list", "--scope", "incus.read"],
    ["runtime", "status", "--output", output],
    ["server", "token", "revoke"],
    ["server", "token"],
    ["server"],
  ]
  for arguments in rejected {
    let result = try await runMacus(["--state-dir", state] + arguments)
    #expect(result.status == 2, "\(arguments)")
    #expect(result.stdout.isEmpty)
  }
  #expect(!FileManager.default.fileExists(atPath: output))
  #expect(fixture.server!.requests().isEmpty)

  let help = try await runMacus(["--help"])
  for text in ["server token issue", "--principal", "--scope", "--output", "server token revoke"] {
    #expect(help.stdout.contains(text))
  }
  #expect(ServerAdministration.expiry("1m") == 60)
  #expect(ServerAdministration.expiry("3650d") == 3_650 * 86_400)
  #expect(ServerAdministration.expiry("3651d") == nil)
  #expect(ServerAdministration.expiry("59s") == nil)
  #expect(ServerAdministration.expiry("-1d") == nil)
}

@Test func verifiersMatchTheServerGoldenVector() {
  // The same vector is asserted by server/test/macus/auth/bearer_test.exs.
  #expect(
    BearerTokenStore.verifier("secret")
      == "2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b")
}
