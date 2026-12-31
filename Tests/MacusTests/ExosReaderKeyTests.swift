import Foundation
import Testing

@testable import Macus

// Tasks 2.17 and 2.18 of route-workloads-through-exos. The texts are the server's own, and
// `Macus.ExOS.IdentityTest` checks them.

private let reportPath = "/control/exos"
private let replacePath = "/control/exos/reader-key"
private let host = "macus-" + String(repeating: "ab", count: 16)
private let first = String(repeating: "1a", count: 32)
private let second = String(repeating: "2b", count: 32)

private func report(
  host: String? = host, key: String? = first, next: String? = nil,
  problem: (String, String)? = nil
) -> Data {
  mustJSON(
    200,
    [
      "host_id": host ?? NSNull(), "reader_key": key ?? NSNull(),
      "next_reader_key": next ?? NSNull(),
      "problem": problem.map { ["code": $0.0, "message": $0.1] } ?? NSNull(),
    ] as [String: Any])
}

/// A serving Macus whose control socket gives `answer` to requests about exOS.
private final class ServingMacus {
  let gateway: ScriptedGateway
  var directory: String { gateway.directory.path }

  init(answer: @escaping @Sendable (_ method: String, _ path: String) -> Data?) throws {
    gateway = try ScriptedGateway { _, path, _ in
      if path == "/runtime/status" { return mustJSON(200, publicStatus(state: "ready")) }
      if path == "/runtime/capabilities" {
        return mustJSON(200, ["supported": true, "nested_virtualization": true])
      }
      return mustJSON(
        200,
        ["protocol_version": 1, "incus_version": "7", "kvm": true, "api_extensions": [String]()])
    }
    gateway.control?.intercept = answer
  }

  func run(_ arguments: [String]) async -> (status: Int32, output: String, error: String) {
    let capture = StartCapture()
    let status = await MacusCLI.run(
      arguments: ["--state-dir", directory] + arguments, streams: capture.streams)
    return (status, plain(capture.output), plain(capture.error))
  }

  private func plain(_ text: String) -> String {
    text.replacingOccurrences(of: directory, with: "STATE")
      .replacing(/127\.0\.0\.1:[0-9]+/, with: "SERVER")
  }

  /// The bodies of the requests for another key.
  func replacements() throws -> [[String: Bool]] {
    try (gateway.control?.requests() ?? []).filter { $0.path == replacePath }.map {
      #expect($0.method == "POST")
      return try #require(try JSONSerialization.jsonObject(with: $0.body) as? [String: Bool])
    }
  }

  func stop() { gateway.stop() }
}

private func output(_ command: [String], _ body: Data?) async throws -> String {
  let macus = try ServingMacus { _, path in path == reportPath ? body : nil }
  defer { macus.stop() }
  let result = await macus.run(command)
  // It never decides whether the runtime is healthy.
  #expect(result.status == 0 && result.error.isEmpty)
  return result.output
}

@Test(arguments: [["runtime", "status"], ["doctor"]])
func statusAndDoctorSayWhatIsWrongWithTheHostOrTheReaderKey(command: [String]) async throws {
  for (code, text) in [
    ("other_host", "The data disk belongs to another Macus installation."),
    ("host_unknown", "The appliance has exOS data of a host that Macus does not know."),
    ("reader_key_missing", "The key with which Macus reads what exOS records is missing."),
    ("signing_key_missing", "The key with which Macus signs its requests to exOS is missing."),
  ] {
    // Without a host ID too: a new store and the disk of another installation.
    for id in [host, nil] {
      let body = report(host: id, problem: (code, text))
      #expect(try await output(command, body).contains("  exOS: \(text)\n"))
      let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
      let identity = try #require(json["exos_identity"] as? [String: Any])
      let problem = try #require(identity["problem"] as? [String: Any])
      #expect(problem["code"] as? String == code && problem["message"] as? String == text)
      #expect(identity["host_id"] as? String == id)
    }
  }
}

@Test func onlyDoctorNamesTheHostAndAWaitingKey() async throws {
  let status = ["runtime", "status"]
  let nothing = try await output(status, nil)
  #expect(try await output(status, report(next: second)) == nothing)
  let doctor = try await output(["doctor"], report(next: second))
  #expect(doctor.contains("  exOS: Its host ID is \(host).\n"))
  #expect(doctor.contains("  exOS: A new key for reading what exOS records waits"))
  #expect(doctor.contains("Macus is healthy"))
  #expect(!(try await output(["doctor"], report())).contains("waits"))
}

/// An installed Macus without exOS, and a server from before this route.
@Test(arguments: [
  ["runtime", "status"], ["doctor"], ["--json", "runtime", "status"], ["--json", "doctor"],
])
func nothingIsShownWithoutExos(command: [String]) async throws {
  let earlier = try await output(command, nil)
  #expect(!earlier.contains("exOS") && !earlier.contains("exos_identity"))
  #expect(try await output(command, report(host: nil, key: nil)) == earlier)
  // A control socket that closes the connection is a server that stops.
  #expect(try await output(command, Data()) == earlier)
}

@Test(arguments: [
  mustJSON(503, errorObject(code: "store_unavailable", message: "The store is gone")),
  mustJSON(200, [:]), mustJSON(200, ["host_id": host]),
  mustJSON(
    200,
    [
      "host_id": 7, "reader_key": NSNull(), "next_reader_key": NSNull(), "problem": NSNull(),
    ] as [String: Any]),
  mustJSON(
    200,
    [
      "host_id": host, "reader_key": first, "next_reader_key": NSNull(),
      "problem": ["code": "reader_key_missing"],
    ] as [String: Any]),
])
func anUnknownIdentityIsNotShownAsWorking(body: Data) async throws {
  for command in [["runtime", "status"], ["doctor"]] {
    let shown = try await output(command, body)
    #expect(shown.contains("  exOS: It is not known whether Macus can read what exOS records. "))
    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let identity = try #require(json["exos_identity"] as? [String: Any])
    #expect(identity.keys.sorted() == ["error"])
  }
}

// MARK: The command

private let replace = ["exos", "reader-key", "replace"]
private let command = "macus --state-dir STATE exos reader-key replace"

@Test func anotherReaderKeyNeedsAConfirmation() async throws {
  let macus = try ServingMacus { _, path in
    if path == reportPath { return report() }
    return mustJSON(400, errorObject(code: "invalid_request", message: "exOS restarts"))
  }
  defer { macus.stop() }
  let result = await macus.run(replace)
  #expect(result.status != 0 && result.output.isEmpty)
  #expect(result.error.contains("exOS restarts. To do it, run \(command) --confirm\n"))
  #expect(try macus.replacements() == [["confirm": false, "lose_sealed_content": false]])
}

@Test func confirmedReplacementSaysWhatStaysReadable() async throws {
  let macus = try ServingMacus { _, path in
    path == reportPath ? report() : mustJSON(200, ["next_reader_key": second])
  }
  defer { macus.stop() }
  let result = await macus.run(replace + ["--confirm"])
  #expect(result.status == 0 && result.error.isEmpty)
  #expect(result.output.contains("what is recorded already stays readable"))
  #expect(result.output.contains("macus --state-dir STATE doctor"))
  let json = await macus.run(["--json"] + replace + ["--confirm"])
  #expect(
    try jsonObject(Data(json.output.utf8)) as? [String: String] == ["next_reader_key": second])
  #expect(
    try macus.replacements()
      == Array(repeating: ["confirm": true, "lose_sealed_content": false], count: 2))
}

@Test(arguments: ["reader_key_missing", "reader_key_invalid"])
func aLostKeyIsGivenUpOnlyInItsOwnWords(code: String) async throws {
  let macus = try ServingMacus { _, path in
    if path == reportPath { return report(problem: (code, "The key is gone.")) }
    return mustJSON(409, errorObject(code: "conflict", message: "Never opened again"))
  }
  let refused = await macus.run(replace + ["--confirm"])
  #expect(refused.status != 0)
  #expect(
    refused.error.contains(
      "Never opened again. If you have no backup of the file, run \(command) --lose-sealed-content --confirm\n"
    ))
  // The command never adds it by itself.
  #expect(try macus.replacements() == [["confirm": true, "lose_sealed_content": false]])
  // Said already, so it is not the way out of another conflict.
  let again = await macus.run(replace + ["--lose-sealed-content", "--confirm"])
  #expect(again.error.contains("Never opened again") && !again.error.contains("If you have no"))
  macus.stop()

  let giving = try ServingMacus { _, path in
    path == reportPath
      ? report(problem: (code, "The key is gone.")) : mustJSON(200, ["next_reader_key": second])
  }
  defer { giving.stop() }
  let done = await giving.run(replace + ["--lose-sealed-content", "--confirm"])
  #expect(done.status == 0 && done.output.contains("What was sealed to the lost key stays closed"))
  #expect(!done.output.contains("stays readable"))
  #expect(try giving.replacements() == [["confirm": true, "lose_sealed_content": true]])
}

@Test func givingUpALostKeyNeedsAConfirmationToo() async throws {
  let macus = try ServingMacus { _, path in
    if path == reportPath { return report(problem: ("reader_key_missing", "The key is gone.")) }
    return mustJSON(400, errorObject(code: "invalid_request", message: "exOS restarts"))
  }
  defer { macus.stop() }
  let result = await macus.run(replace + ["--lose-sealed-content"])
  #expect(result.status != 0)
  #expect(result.error.contains("To do it, run \(command) --lose-sealed-content --confirm\n"))
}

@Test func anotherConflictDoesNotOfferToLoseAnything() async throws {
  for problem in [nil, ("other_host", "Another installation."), ("reader_key_unsafe", "Open.")]
    as [(String, String)?]
  {
    let macus = try ServingMacus { _, path in
      if path == reportPath { return report(problem: problem) }
      return mustJSON(409, errorObject(code: "conflict", message: "No key to replace"))
    }
    let result = await macus.run(replace + ["--confirm"])
    #expect(result.status != 0 && result.error.contains("No key to replace"))
    #expect(!result.error.contains("--lose-sealed-content"))
    macus.stop()
  }
}

@Test func aLostAnswerIsNotTakenForAFailure() async throws {
  let macus = try ServingMacus { _, path in path == reportPath ? report() : Data() }
  defer { macus.stop() }
  let result = await macus.run(replace + ["--confirm"])
  #expect(result.status != 0)
  #expect(result.error.contains("it is not known whether it made a new key"))
  #expect(result.error.contains("run macus --state-dir STATE doctor"))
  #expect(!result.error.contains("nothing was changed"))
  // Never sent twice.
  #expect(try macus.replacements().count == 1)
}

@Test func anUnreadableAnswerAboutTheKeyIsAnError() async throws {
  let macus = try ServingMacus { _, path in path == reportPath ? report() : mustJSON(200, [:]) }
  defer { macus.stop() }
  #expect(await macus.run(replace + ["--confirm"]).error.contains("malformed answer about the key"))
}

@Test func aStoppedServerChangesNothing() async throws {
  let state = URL(fileURLWithPath: "/private/tmp/macusk\(UUID().uuidString.prefix(8))")
  defer { try? FileManager.default.removeItem(at: state) }
  let capture = StartCapture()
  let status = await MacusCLI.run(
    arguments: ["--state-dir", state.path] + replace + ["--confirm"], streams: capture.streams)
  #expect(status != 0 && capture.error.contains("nothing was changed"))
}

@Test(arguments: [
  replace + ["--timeout", "5"], replace + ["more"], ["exos", "reader-key"], ["exos"],
  replace + ["--lose-sealed-content", "--lose-sealed-content"],
  ["doctor", "--lose-sealed-content"],
  ["runtime", "backups", "--lose-sealed-content"],
])
func replacementTakesNothingElse(arguments: [String]) async throws {
  let macus = try ServingMacus { _, _ in nil }
  defer { macus.stop() }
  #expect(await macus.run(arguments).status == 2)
  #expect(try macus.replacements().isEmpty)
}
