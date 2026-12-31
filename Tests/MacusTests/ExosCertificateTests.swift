import Foundation
import Testing

@testable import Macus

private let reportPath = "/control/exos-incus-access"
private let replacePath = "/control/exos-incus-certificate/replace"

/// The server's report for one row of what can be wrong. The texts are the server's own, and
/// `Macus.ExOS.IncusAccessTest` checks them.
private func access(
  _ state: String, problems: [(String, String)] = [], notes: [(String, String)] = []
) -> [String: Any] {
  func entries(_ list: [(String, String)]) -> [[String: Any]] {
    list.map { ["code": $0.0, "message": $0.1] }
  }
  return [
    "state": state, "reason": NSNull(), "projects": ["agents"], "skipped": [Any](),
    "certificate": NSNull(), "replacement_outstanding": false, "problems": entries(problems),
    "notes": entries(notes),
  ]
}

/// A serving Macus whose control socket gives `answer` to requests about exOS and Incus.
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

  /// What was asked on the control socket about exOS and Incus.
  var asked: [String] {
    (gateway.control?.requests() ?? []).filter { $0.path.contains("exos") }
      .map { "\($0.method) \($0.path)" }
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

private let rows: [(String, String, String)] = [
  ("waiting", "waiting", "exOS can use no project yet."),
  ("ready", "project_missing", "exOS cannot use builds: there is no such project."),
  ("ready", "project_unrestricted", "exOS cannot use builds: it is not restricted."),
  ("refused", "state_damaged", "exOS cannot use Incus: its certificate is damaged."),
  ("refused", "entry_removed", "exOS cannot use Incus: it was removed from Incus."),
  ("refused", "entry_exchanged", "exOS cannot use Incus: it was exchanged in Incus."),
  ("refused", "not_valid", "exOS cannot use Incus: its certificate has expired."),
  ("ready", "expires_soon", "The certificate of exOS for Incus ends on 2027-01-31."),
  ("refused", "listener_conflict", "exOS cannot use Incus: Incus has a network address."),
  ("refused", "listener_unavailable", "exOS cannot use Incus: another program uses it."),
  ("unavailable", "unavailable", "exOS cannot use Incus: its program does not answer."),
  ("refused", "incus_unavailable", "exOS cannot use Incus: Incus does not answer."),
  ("refused", "no_authority", "exOS cannot use Incus: no key."),
  ("ready", "corrected", "Somebody changed the rights of exOS in Incus on 2026-11-03."),
  ("unavailable", "other_host", "The data disk belongs to another Macus installation."),
  ("unavailable", "host_unverified", "Macus has not verified the host of the data disk yet."),
  ("off", "replacement_outstanding", "The new certificate is not there yet."),
  ("absent", "absent", "This appliance does not let exOS use Incus."),
]

@Test(arguments: [["runtime", "status"], ["doctor"]])
func statusAndDoctorSayWhatExosCannotUse(command: [String]) async throws {
  for (state, code, text) in rows {
    let body = mustJSON(200, ["access": access(state, problems: [(code, text)])])
    let shown = try await output(command, body)
    #expect(shown.contains("  exOS: \(text)\n"))

    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let report = try #require(json["exos_incus_access"] as? [String: Any])
    let problems = try #require(report["problems"] as? [[String: Any]])
    #expect(report["state"] as? String == state)
    #expect(problems.count == 1 && problems[0]["code"] as? String == code)
    #expect(problems[0]["message"] as? String == text)
  }
}

@Test(arguments: [["runtime", "status"], ["doctor"]])
func identityAndCertificateReportsCoexist(command: [String]) async throws {
  let disk = "The data disk belongs to another Macus installation."
  let identity = mustJSON(
    200,
    [
      "host_id": "macus-test", "reader_key": NSNull(), "next_reader_key": NSNull(),
      "problem": ["code": "other_host", "message": disk],
    ] as [String: Any])
  let certificate = mustJSON(
    200, ["access": access("unavailable", problems: [("other_host", disk)])])
  let macus = try ServingMacus { _, path in
    switch path {
    case "/control/exos": identity
    case reportPath: certificate
    default: nil
    }
  }
  defer { macus.stop() }

  let text = await macus.run(command)
  #expect(text.status == 0 && text.error.isEmpty)
  #expect(text.output.components(separatedBy: disk).count == 2)
  let json = await macus.run(["--json"] + command)
  #expect(json.status == 0 && json.error.isEmpty)
  let object = try jsonObject(Data(json.output.utf8))
  let host = try #require(object["exos_identity"] as? [String: Any])
  let report = try #require(object["exos_incus_access"] as? [String: Any])
  #expect(host["host_id"] as? String == "macus-test")
  #expect(report["state"] as? String == "unavailable")
}

@Test func onlyDoctorSaysThatAllIsWell() async throws {
  let notes = [
    ("ready", "exOS can use Incus in: agents."),
    ("new_certificate", "exOS has a new certificate for Incus since 2026-12-01."),
  ]
  let body = mustJSON(200, ["access": access("ready", notes: notes)])
  let nothing = mustJSON(200, ["access": NSNull()])
  let status = ["runtime", "status"]
  #expect(try await output(status, body) == output(status, nothing))
  let doctor = try await output(["doctor"], body)
  for (_, text) in notes { #expect(doctor.contains("  exOS: \(text)\n")) }
  #expect(doctor.contains("Macus is healthy"))
}

/// A Macus that gives exOS no access, and a server from before this route.
@Test(arguments: [
  ["runtime", "status"], ["doctor"], ["--json", "runtime", "status"], ["--json", "doctor"],
])
func nothingIsShownWhereExosHasNoAccess(command: [String]) async throws {
  let earlier = try await output(command, nil)
  #expect(!earlier.contains("exOS") && !earlier.contains("exos_incus_access"))
  #expect(try await output(command, mustJSON(200, ["access": NSNull()])) == earlier)
  // A control socket that closes the connection is a server that stops.
  #expect(try await output(command, Data()) == earlier)
}

@Test(arguments: [
  mustJSON(503, errorObject(code: "store_unavailable", message: "The store is gone")),
  mustJSON(200, ["access": ["state": "ready"]]), mustJSON(200, [:]),
  mustJSON(200, ["access": ["state": "ready", "problems": [["code": "x"]], "notes": []]]),
])
func anUnknownAnswerIsNotShownAsWorking(body: Data) async throws {
  for command in [["runtime", "status"], ["doctor"]] {
    let shown = try await output(command, body)
    #expect(shown.contains("  exOS: It is not known whether exOS can use Incus. "))
    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let report = try #require(json["exos_incus_access"] as? [String: Any])
    #expect(report.keys.sorted() == ["error"])
  }
}

// MARK: The command

private let replace = ["exos", "incus-certificate", "replace"]

@Test func withoutAConfirmationNothingIsReplaced() async throws {
  let damaged = "exOS cannot use Incus: its certificate is damaged."
  for (problems, reason) in [
    ([("state_damaged", damaged)], damaged),
    ([], "Macus knows no problem with the certificate of exOS."),
  ] {
    let body = mustJSON(200, ["access": access("ready", problems: problems)])
    let macus = try ServingMacus { _, path in path == reportPath ? body : nil }
    defer { macus.stop() }
    for flags in [[], ["--json"]] {
      let refused = await macus.run(replace + flags)
      #expect(refused.status == 1 && refused.output.isEmpty)
      // JSON escapes the slashes of the path.
      let error = refused.error.replacingOccurrences(of: "\\/", with: "/")
        .replacingOccurrences(of: macus.directory, with: "STATE")
      for text in [
        reason, "the result can stay unknown", "Nothing was changed.",
        "macus --state-dir STATE exos incus-certificate replace --confirm",
      ] { #expect(error.contains(text)) }
    }
    #expect(macus.asked == ["GET \(reportPath)", "GET \(reportPath)"])
  }
}

@Test(arguments: ["other_host", "host_unverified"])
func noConfirmationOfferedBeforeTheHostMatches(code: String) async throws {
  let message = "The disk has not been verified."
  let body = mustJSON(200, ["access": access("unavailable", problems: [(code, message)])])
  let macus = try ServingMacus { _, path in path == reportPath ? body : nil }
  defer { macus.stop() }
  for flags in [[], ["--json"]] {
    let refused = await macus.run(replace + flags)
    #expect(refused.status == 1 && refused.output.isEmpty)
    #expect(refused.error.contains(message))
    #expect(!refused.error.contains("--confirm"))
  }
  #expect(macus.asked == ["GET \(reportPath)", "GET \(reportPath)"])
}

@Test func theOwnerReplacesTheCertificate() async throws {
  for (replaced, off, text) in [
    (
      true, false,
      """
      exOS has a new certificate for Incus
        Incus does not accept the old one any more.

      """
    ),
    (
      false, true,
      """
      The new certificate of exOS is outstanding
        The runtime is off. The certificate is made after its next start.

      Next steps
        macus --state-dir STATE doctor

      """
    ),
    (
      false, false,
      """
      The new certificate of exOS is outstanding
        Incus does not use it yet, or still has the old one. Macus keeps trying.

      Next steps
        macus --state-dir STATE doctor

      """
    ),
  ] {
    let answer: [String: Any] = ["replaced": replaced, "runtime_off": off]
    let body = mustJSON(200, answer)
    let macus = try ServingMacus { _, path in path == replacePath ? body : nil }
    defer { macus.stop() }
    let done = await macus.run(replace + ["--confirm"])
    #expect(done.status == 0 && done.error.isEmpty)
    #expect(done.output == text)
    let json = await macus.run(replace + ["--json", "--confirm"])
    #expect(json.status == 0)
    let object = try jsonObject(Data(json.output.utf8))
    #expect(object["replaced"] as? Bool == replaced && object["runtime_off"] as? Bool == off)

    #expect(macus.asked == ["POST \(replacePath)", "POST \(replacePath)"])
    for request in macus.gateway.control?.requests() ?? [] where request.path == replacePath {
      #expect(try jsonObject(request.body)["confirm"] as? Bool == true)
    }
  }
}

@Test func aLostAnswerIsNotShownAsNothingChanged() async throws {
  for body in [Data(), mustJSON(200, ["replaced": true])] {
    let macus = try ServingMacus { _, path in path == replacePath ? body : nil }
    defer { macus.stop() }
    let lost = await macus.run(replace + ["--confirm"])
    #expect(lost.status == 1 && lost.output.isEmpty)
    #expect(!lost.error.contains("othing was changed"))
    if body.isEmpty {
      #expect(lost.error.contains("it is not known whether exOS gets another certificate"))
      #expect(lost.error.contains("macus --state-dir STATE doctor"))
    }
  }
}

@Test func theCommandIsRefusedWhereExosHasNoAccess() async throws {
  let refusal = mustJSON(
    409, errorObject(code: "conflict", message: "This Macus does not let exOS use Incus"))
  let macus = try ServingMacus { method, path in
    if method == "POST", path == replacePath { return refusal }
    return path == reportPath ? mustJSON(200, ["access": NSNull()]) : nil
  }
  defer { macus.stop() }
  for flags in [[], ["--confirm"]] {
    let refused = await macus.run(replace + flags)
    #expect(refused.status == 1 && refused.output.isEmpty)
    #expect(refused.error.contains("does not let exOS use Incus"))
  }
}

@Test func theCommandTakesNothingElse() async throws {
  for arguments in [
    replace + ["--confirm", "--lose-sealed-content"],
    replace + ["--timeout", "5"], replace + ["now"], ["exos", "incus-certificate"], ["exos"],
    ["runtime", "status", "--confirm"],
  ] {
    let capture = StartCapture()
    let status = await MacusCLI.run(
      arguments: ["--state-dir", "/tmp/macus-none"] + arguments, streams: capture.streams)
    #expect(status == 2 && capture.output.isEmpty)
  }
  #expect(!MacusCLI.helpText.contains("incus-certificate"))
}
