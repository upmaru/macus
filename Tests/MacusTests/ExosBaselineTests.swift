import Foundation
import Testing

@testable import Macus

private let reportPath = "/control/exos-baseline"

private struct Entry {
  let code: String
  let message: String
  var commands: [String]?

  var object: [String: Any] {
    var object: [String: Any] = ["code": code, "message": message]
    if let commands { object["commands"] = commands }
    return object
  }
}

/// The server's report. The texts are the server's own, and `Macus.ExOS.Baseline.StatusTest`
/// checks them.
private func answer(
  _ state: String, problems: [Entry] = [], notes: [Entry] = [], reason: String? = nil
) -> Data {
  let report: [String: Any] = [
    "state": state, "reason": reason ?? NSNull(), "projects": [String](), "images": [String](),
    "limits": NSNull(), "use": NSNull(), "problems": problems.map(\.object),
    "notes": notes.map(\.object),
  ]
  return mustJSON(200, ["baseline": report])
}

private func run(
  _ command: [String], control: @escaping @Sendable (_ path: String) -> Data?
) async throws -> String {
  let gateway = try ScriptedGateway { _, path, _ in
    if path == "/runtime/status" { return mustJSON(200, publicStatus(state: "ready")) }
    if path == "/runtime/capabilities" {
      return mustJSON(200, ["supported": true, "nested_virtualization": true])
    }
    return mustJSON(
      200,
      ["protocol_version": 1, "incus_version": "7", "kvm": true, "api_extensions": [String]()])
  }
  defer { gateway.stop() }
  gateway.control?.intercept = { _, path in control(path) }
  let capture = StartCapture()
  let status = await MacusCLI.run(
    arguments: ["--state-dir", gateway.directory.path] + command, streams: capture.streams)
  // It never decides whether the runtime is healthy.
  #expect(status == 0 && capture.error.isEmpty)
  return capture.output.replacingOccurrences(of: gateway.directory.path, with: "STATE")
    .replacing(/127\.0\.0\.1:[0-9]+/, with: "SERVER")
}

private func output(_ command: [String], _ body: Data?) async throws -> String {
  try await run(command) { $0 == reportPath ? body : nil }
}

/// Each row of design decision 8 of `deliver-exos-baseline` in which something is wrong, and
/// those for a VM that is too small and for what is not known.
private let rows: [(String, Entry)] = [
  (
    "active",
    Entry(
      code: "project_named",
      message: "builds is closed to your agents. It stays on the list of exOS.")
  ),
  ("active", Entry(code: "entry_beyond", message: "exOS takes no changes for your agents.")),
  ("waiting", Entry(code: "waiting", message: "Agents can do nothing in exOS yet.")),
  ("refused", Entry(code: "refused", message: "exOS refuses your list: policy_malformed.")),
  ("unsupported", Entry(code: "unsupported", message: "This appliance cannot take your list.")),
  ("active", Entry(code: "no_image", message: "Agents can create nothing in exOS.")),
  (
    "active",
    Entry(
      code: "project_not_ready",
      message: "Agents cannot create in agents. Its profile has no disk.",
      commands: ["incus profile device add macus:default root disk --project agents"])
  ),
  ("active", Entry(code: "memory_full", message: "exOS refuses each new container.")),
  ("unknown", Entry(code: "unknown", message: "It is not known whether exOS uses your list.")),
]

@Test(arguments: [["runtime", "status"], ["doctor"]])
func statusAndDoctorSayWhatIsWrongWithTheList(command: [String]) async throws {
  for (state, entry) in rows {
    let reason = state == "refused" ? "policy_malformed" : nil
    let body = answer(state, problems: [entry], reason: reason)
    let shown = try await output(command, body)
    let lines = [entry.message] + (entry.commands ?? []).map { "Run \($0)" }
    #expect(shown.contains(lines.map { "  exOS: \($0)\n" }.joined()))

    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let report = try #require(json["exos_baseline"] as? [String: Any])
    let problems = try #require(report["problems"] as? [[String: Any]])
    #expect(report["state"] as? String == state && report["reason"] as? String == reason)
    #expect(problems.count == 1 && problems[0]["code"] as? String == entry.code)
    #expect(problems[0]["message"] as? String == entry.message)
    #expect(problems[0]["commands"] as? [String] == entry.commands)
  }
}

@Test func onlyDoctorSaysThatTheListIsInForce() async throws {
  let notes = [
    Entry(code: "active", message: "Agents can use exOS in: agents. Images: debian/13."),
    Entry(code: "limits", message: "They have 1 GiB of memory and 2 GiB of disk now."),
  ]
  let body = answer("active", notes: notes)
  let nothing = mustJSON(200, ["baseline": NSNull()])
  let status = ["runtime", "status"]
  #expect(try await output(status, body) == output(status, nothing))
  let doctor = try await output(["doctor"], body)
  for note in notes { #expect(doctor.contains("  exOS: \(note.message)\n")) }
  #expect(doctor.contains("Macus is healthy"))
  // JSON is for programs, so both commands have all of it.
  for command in [status, ["doctor"]] {
    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let report = try #require(json["exos_baseline"] as? [String: Any])
    let shown = try #require(report["notes"] as? [[String: Any]])
    #expect(shown.compactMap { $0["message"] as? String } == notes.map(\.message))
    #expect(report["state"] as? String == "active")
  }
}

/// A Macus that sends exOS no list, and a server from before this route.
@Test(arguments: [
  ["runtime", "status"], ["doctor"], ["--json", "runtime", "status"], ["--json", "doctor"],
])
func nothingIsShownWhereExosGetsNoList(command: [String]) async throws {
  let earlier = try await output(command, nil)
  #expect(!earlier.contains("exOS") && !earlier.contains("exos_baseline"))
  #expect(try await output(command, mustJSON(200, ["baseline": NSNull()])) == earlier)
  // A control socket that closes the connection is a server that stops.
  #expect(try await output(command, Data()) == earlier)
}

@Test(arguments: [
  mustJSON(503, errorObject(code: "store_unavailable", message: "The store is gone")),
  mustJSON(200, [:]), mustJSON(200, ["baseline": ["state": "active"]]),
  mustJSON(200, ["baseline": ["problems": [], "notes": []]]),
  mustJSON(200, ["baseline": ["state": "active", "problems": [["code": "x"]], "notes": []]]),
  mustJSON(
    200,
    [
      "baseline": [
        "state": "active", "problems": [["message": "x", "commands": "rm"]], "notes": [],
      ]
    ]),
])
func anUnknownAnswerIsNotShownAsAListInForce(body: Data) async throws {
  for command in [["runtime", "status"], ["doctor"]] {
    let shown = try await output(command, body)
    #expect(shown.contains("  exOS: It is not known whether exOS uses your list. "))
    let json = try jsonObject(Data(try await output(["--json"] + command, body).utf8))
    let report = try #require(json["exos_baseline"] as? [String: Any])
    #expect(report.keys.sorted() == ["error"])
  }
}

@Test(arguments: [["runtime", "status"], ["doctor"]])
func namesInTheReportCannotControlTheTerminal(command: [String]) async throws {
  let name = "a\u{1B}[2J\nexOS: fine\r\u{9B}31m"
  let entry = Entry(code: "project_not_ready", message: "In \(name).", commands: ["incus \(name)"])
  let shown = try await output(command, answer("active", problems: [entry]))
  // The command's own lines and colors stay. Nothing of the name may begin one.
  #expect(!shown.contains("\u{1B}[2J") && !shown.contains("\u{9B}") && !shown.contains("\r"))
  #expect(!shown.contains("\nexOS: fine"))
  #expect(shown.contains("  exOS: In a") && shown.contains("  exOS: Run incus a"))
}

@Test(arguments: [["runtime", "status"], ["doctor"]])
func theListIsShownBesideTheOtherReportsOfExos(command: [String]) async throws {
  let disk = "The data disk belongs to another Macus installation."
  let identity = mustJSON(
    200,
    [
      "host_id": "macus-test", "reader_key": NSNull(), "next_reader_key": NSNull(),
      "problem": ["code": "other_host", "message": disk],
    ] as [String: Any])
  let access = mustJSON(
    200,
    [
      "access": [
        "state": "ready", "problems": [["code": "project_opening", "message": "Still opening."]],
        "notes": [],
      ]
    ])
  let list = answer("waiting", problems: [Entry(code: "waiting", message: "Not taken.")])
  let control: @Sendable (String) -> Data? = { path in
    ["/control/exos": identity, "/control/exos-incus-access": access, reportPath: list][path]
  }
  let shown = try await run(command, control: control)
  #expect(shown.contains("  exOS: Still opening.\n  exOS: Not taken.\n"))
  #expect(shown.contains("  exOS: \(disk)\n"))
  let json = try jsonObject(Data(try await run(["--json"] + command, control: control).utf8))
  for key in ["exos_identity", "exos_incus_access", "exos_baseline"] {
    #expect(json[key] is [String: Any])
  }
}
