import Darwin
import Foundation
import Synchronization
import Testing

@testable import Macus

// Task 3.2 of add-first-run-onboarding: `macus mcp client` keeps an agent's token file and the
// server's records in step, whatever fails.

private let lookOnly = ["runtime.read", "incus.read"]
private let changes = ["runtime.read", "incus.read", "incus.write", "incus.exec"]

private struct ClientFixture {
  let state: URL
  let server: ControlServerFixture

  init() throws {
    state = URL(fileURLWithPath: "/tmp/macusc\(UUID().uuidString.prefix(8))")
    server = try ControlServerFixture(state: state)
    guard chmod(state.path, 0o700) == 0 else { throw RuntimeError(.io, "chmod failed") }
  }

  func remove() {
    server.stop()
    _ = chmod(directory.path, 0o700)
    try? FileManager.default.removeItem(at: state)
  }

  var directory: URL { state.appendingPathComponent("clients") }
  func file(_ name: String) -> URL { directory.appendingPathComponent("\(name).token") }
  func token(_ name: String) throws -> String {
    try String(contentsOf: file(name), encoding: .utf8).trimmingCharacters(in: .newlines)
  }

  func cli(_ arguments: String...) async -> (status: Int32, output: String, error: String) {
    await cli(arguments)
  }

  func cli(_ arguments: [String]) async -> (status: Int32, output: String, error: String) {
    await mcp(["client"] + arguments)
  }

  func mcp(_ arguments: [String]) async -> (status: Int32, output: String, error: String) {
    let capture = StartCapture()
    let status = await MacusCLI.run(
      arguments: ["--state-dir", state.path, "mcp"] + arguments, environment: [:],
      streams: capture.streams)
    return (status, capture.output, capture.error)
  }

  /// Runs `add NAME --json` and returns the client it reports.
  func add(_ name: String, _ arguments: String...) async throws -> [String: Any] {
    let capture = StartCapture()
    let status = await MacusCLI.run(
      arguments: ["mcp", "client", "add", name, "--json", "--state-dir", state.path] + arguments,
      environment: [:], streams: capture.streams)
    #expect(status == 0, "\(capture.error)")
    let object = try jsonObject(Data(capture.output.utf8))
    return try #require(object["client"] as? [String: Any])
  }

  /// Every client as `list --json` reports it, by name.
  func listed() async throws -> [String: [String: Any]] {
    let output = await cli("list", "--json").output
    let clients = try #require(
      try jsonObject(Data(output.utf8))["clients"] as? [[String: Any]])
    return Dictionary(uniqueKeysWithValues: clients.map { ($0["name"] as? String ?? "", $0) })
  }

  /// The IDs of the client's tokens that still work.
  func valid(_ name: String) -> [String] {
    server.bearerTokens.filter {
      $0["principal"] as? String == "agent:\(name)" && $0["state"] as? String == "active"
    }.compactMap { $0["id"] as? String }
  }

  /// No token works without an active record, which is what `add` and `remove` revoke by.
  func expectRevocable() {
    let recorded = server.agentClients.filter { $0["state"] as? String == "active" }
      .compactMap { $0["token_id"] as? String }
    for token in server.bearerTokens where token["state"] as? String == "active" {
      #expect(recorded.contains(token["id"] as? String ?? ""))
    }
  }

  func names() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
  }
}

private func mode(_ url: URL) -> mode_t {
  var info = stat()
  _ = lstat(url.path, &info)
  return info.st_mode & 0o7777
}

private func id(_ token: String) -> String { String(token.split(separator: ".")[1]) }

@Test func addingAClientWritesItsTokenAndPrintsHowToConnectIt() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let path = fixture.file("claude").path
  let bridge = "macus mcp --state-dir \(fixture.state.path) --token-file"

  let (status, output, error) = await fixture.cli("add", "claude")
  #expect(status == 0 && error.isEmpty)
  #expect(output.contains("claude mcp add --scope user macus -- \(bridge) \(path)\n"))
  #expect(output.contains("Access: Look only"))
  #expect(mode(fixture.file("claude")) == 0o600 && mode(fixture.directory) == 0o700)
  #expect(try fixture.names() == [".lock", "claude.token"])

  let token = try fixture.token("claude")
  let secret = String(token.split(separator: ".")[2])
  #expect(fixture.valid("claude") == [id(token)])
  #expect(fixture.server.bearerTokens.first?["scopes"] as? [String] == lookOnly)
  // The request names no scope, and the secret is only in the file.
  let requests = fixture.server.requests()
  #expect(
    requests.map(\.path) == [
      "/control/agent-clients", "/control/agent-clients/claude/complete",
    ])
  let body = try jsonObject(requests[0].body)
  #expect(Set(body.keys) == ["name", "allow_changes"])
  #expect(!output.contains(secret))
  #expect(!requests.contains { String(decoding: $0.body, as: UTF8.self).contains(secret) })

  let codex = try await fixture.add("codex")
  #expect(
    codex["command"] as? String
      == "codex mcp add macus -- \(bridge) \(fixture.file("codex").path)")
  let other = try await fixture.add("my-editor_2", "--expires-in", "1h")
  #expect(other["command"] as? String == "\(bridge) \(fixture.file("my-editor_2").path)")
  #expect(
    other["bridge"] as? [String] == [
      "macus", "mcp", "--state-dir", fixture.state.path, "--token-file",
      fixture.file("my-editor_2").path,
    ])
  let expiry = try #require(GatewayDocument.date(other["expires_at"]))
  #expect(abs(expiry.timeIntervalSinceNow - 3_600) < 30)
}

@Test func theDefaultStateIsNotNamedInTheCommand() throws {
  let standard = try MacusCLI.stateDirectory(flag: nil, environment: [:])
  let clients = MCPClients(stateDirectory: standard)
  #expect(
    clients.setupCommand("claude")
      == "claude mcp add --scope user macus -- macus mcp --token-file \(shellQuote(standard.path + "/clients/claude.token"))"
  )
}

@Test func eachAddStatesTheAccessOfItsToken() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  var earlier: [String] = []
  for (arguments, allowed, scopes) in [
    (["--allow-changes"], true, changes), ([], false, lookOnly),
    (["--allow-changes"], true, changes),
  ] {
    let client =
      arguments.isEmpty
      ? try await fixture.add("claude") : try await fixture.add("claude", arguments[0])
    #expect(client["allow_changes"] as? Bool == allowed)
    #expect(client["scopes"] as? [String] == scopes)
    let token = id(try fixture.token("claude"))
    // The file holds the only token that works, and it is a new one.
    #expect(client["token_id"] as? String == token)
    #expect(fixture.valid("claude") == [token] && !earlier.contains(token))
    earlier.append(token)
  }
  let (_, output, _) = await fixture.cli("add", "claude", "--allow-changes")
  #expect(output.contains("Access: Changes allowed"))
  #expect(output.contains("does not ask you before each step"))
  #expect(output.contains("The earlier token is revoked"))
  #expect(
    !fixture.server.bearerTokens.contains {
      ($0["scopes"] as? [String] ?? []).contains {
        ["runtime.write", "runtime.delete", "incus.delete"].contains($0)
          || $0.hasPrefix("incus.native.")
      }
    })
}

@Test func allowingChangesForOneClientLeavesAnotherLookOnly() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  _ = try await fixture.add("codex")
  let codex = try fixture.token("codex")
  #expect(try await fixture.add("claude", "--allow-changes")["scopes"] as? [String] == changes)
  #expect(try fixture.token("codex") == codex)
  #expect(fixture.valid("codex") == [id(codex)])

  let listed = await fixture.cli("list", "--json")
  let clients = try #require(
    try jsonObject(Data(listed.output.utf8))["clients"] as? [[String: Any]])
  #expect(
    Dictionary(
      uniqueKeysWithValues: clients.map { ($0["name"] as? String, $0["scopes"] as? [String]) })
      == ["claude": changes, "codex": lookOnly])
  let text = await fixture.cli("list").output
  #expect(text.contains("Access: Changes allowed") && text.contains("Access: Look only"))
}

@Test func theNewFileIsInPlaceBeforeTheOldTokenIsRevoked() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  let old = try fixture.token("claude")
  let seen = Mutex<[String]>([])
  fixture.server.intercept = { _, path in
    guard path.hasSuffix("/complete") else { return nil }
    let token = (try? fixture.token("claude")) ?? ""
    seen.withLock { $0 = [token] + fixture.valid("claude") }
    return nil
  }
  _ = try await fixture.add("claude")
  let new = try fixture.token("claude")
  #expect(new != old)
  #expect(seen.withLock { $0 } == [new, id(old), id(new)])
  #expect(fixture.valid("claude") == [id(new)])
}

@Test func aFailureBeforeTheOldTokenIsRevokedLeavesBothRecorded() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude", "--allow-changes")
  let old = id(try fixture.token("claude"))

  // The server goes away with the new file in place.
  fixture.server.intercept = { _, path in path.hasSuffix("/complete") ? Data() : nil }
  let (status, output, error) = await fixture.cli("add", "claude")
  #expect(status == 1 && output.isEmpty)
  #expect(error.contains("an earlier token of claude may still be valid"))
  let new = id(try fixture.token("claude"))
  #expect(fixture.valid("claude") == [old, new])
  fixture.expectRevocable()

  // Both are shown, with the access that each still gives.
  fixture.server.intercept = nil
  let listed = await fixture.cli("list", "--json")
  let clients = try #require(
    try jsonObject(Data(listed.output.utf8))["clients"] as? [[String: Any]])
  #expect(clients.map { $0["token_id"] as? String } == [old, new])
  #expect(clients.map { $0["allow_changes"] as? Bool } == [true, false])
  #expect(clients.map { $0["in_token_file"] as? Bool } == [false, true])
  #expect(await fixture.cli("list").output.contains("does not hold this token"))

  // The next add revokes both.
  _ = try await fixture.add("claude")
  #expect(fixture.valid("claude") == [id(try fixture.token("claude"))])
}

@Test func aFileThatIsNotSavedForGoodKeepsTheOldTokenValid() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  let old = id(try fixture.token("claude"))
  // The file can still be replaced in a directory that cannot be read, but not synced.
  let directory = fixture.directory.path
  fixture.server.intercept = { _, path in
    if path == "/control/agent-clients" { _ = chmod(directory, 0o300) }
    return nil
  }
  let (status, _, error) = await fixture.cli("add", "claude")
  fixture.server.intercept = nil
  #expect(chmod(directory, 0o700) == 0)
  #expect(status == 1 && error.contains("may still be valid"))
  #expect(fixture.valid("claude") == [old, id(try fixture.token("claude"))])
  #expect(
    !fixture.server.requests().map(\.path).dropFirst(2).contains { $0.hasSuffix("/complete") })
  fixture.expectRevocable()
}

@Test func removingWaitsForTheFirstAdd() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  // The removal starts while the first add, which creates the directory, waits for the server.
  let removal = Mutex<Task<Int32, Never>?>(nil)
  fixture.server.intercept = { _, path in
    if path == "/control/agent-clients" {
      removal.withLock { $0 = Task { await fixture.cli("remove", "claude").status } }
      usleep(200_000)
    }
    return nil
  }
  _ = try await fixture.add("claude")
  let task = try #require(removal.withLock { $0 })
  #expect(await task.value == 0)
  #expect(fixture.valid("claude").isEmpty)
  #expect(try fixture.names() == [".lock"])
}

@Test func aFileThatCannotBeReplacedKeepsTheOldTokenAndRevokesTheNew() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("codex")
  // A directory in the file's place: the token is issued, but cannot be put there.
  let blocked = fixture.file("claude")
  try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
  let (status, _, error) = await fixture.cli("add", "claude")
  #expect(status == 1 && error.contains("Cannot replace"))
  #expect(fixture.valid("claude").isEmpty)
  #expect(try fixture.names() == [".lock", "claude.token", "codex.token"])

  // If the server cannot revoke it either, its record still can.
  fixture.server.intercept = { _, path in path.hasSuffix("/remove") ? Data() : nil }
  let failed = await fixture.cli("add", "claude")
  #expect(failed.status == 1 && failed.error.contains("could not be revoked"))
  #expect(failed.error.contains("mcp client remove claude"))
  #expect(fixture.valid("claude").count == 1)
  fixture.expectRevocable()
  fixture.server.intercept = nil

  // Nothing is issued when no file can be written at all.
  let before = fixture.server.bearerTokens.count
  #expect(chmod(fixture.directory.path, 0o500) == 0)
  #expect(await fixture.cli("add", "codex").status == 1)
  #expect(fixture.server.bearerTokens.count == before)
  #expect(fixture.valid("codex") == [id(try fixture.token("codex"))])
}

@Test func aLostAnswerLeavesATokenThatTheNextAddRevokes() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  let old = try fixture.token("claude")
  // Issued by the server, but the command never learned of it.
  _ = try await ControlClient(stateDirectory: fixture.state).request(
    "POST", "/control/agent-clients", body: ["name": "claude", "allow_changes": true])
  #expect(fixture.valid("claude").count == 2)
  #expect(try fixture.token("claude") == old)
  fixture.expectRevocable()
  _ = try await fixture.add("claude")
  #expect(fixture.valid("claude") == [id(try fixture.token("claude"))])
}

@Test func addsOfOneClientDoNotRevokeEachOther() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  try await withThrowingTaskGroup(of: Void.self) { group in
    for _ in 0..<5 { group.addTask { _ = try await fixture.add("claude") } }
    try await group.waitForAll()
  }
  #expect(fixture.server.bearerTokens.count == 5)
  #expect(fixture.valid("claude") == [id(try fixture.token("claude"))])
}

@Test func removingAClientRevokesItsTokenAndDeletesItsFile() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  _ = try await fixture.add("codex")

  // Without the server nothing is revoked, so the file stays.
  fixture.server.intercept = { _, _ in Data() }
  let refused = await fixture.cli("remove", "codex")
  #expect(refused.status == 1 && refused.error.contains("not running"))
  #expect(FileManager.default.fileExists(atPath: fixture.file("codex").path))
  fixture.server.intercept = nil

  let removed = await fixture.cli("remove", "codex", "--json")
  #expect(removed.status == 0)
  #expect(try jsonObject(Data(removed.output.utf8))["removed"] as? String == "codex")
  #expect(fixture.valid("codex").isEmpty && fixture.valid("claude").count == 1)
  #expect(try fixture.names() == [".lock", "claude.token"])
  #expect(!(await fixture.cli("list").output.contains("codex")))

  let again = await fixture.cli("remove", "codex")
  #expect(again.status == 1 && again.error.contains("No agent client is named codex"))
  // A removal that stopped after the revocation is finished by the next.
  try writePrivate(Data("macus.x".utf8), to: fixture.file("codex"))
  #expect(await fixture.cli("remove", "codex").status == 0)
  #expect(!FileManager.default.fileExists(atPath: fixture.file("codex").path))
}

@Test func aLinkInPlaceOfATokenFileIsReplacedNotFollowed() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("codex")
  let target = fixture.state.appendingPathComponent("elsewhere")
  try writePrivate(Data("mine".utf8), to: target)
  try FileManager.default.createSymbolicLink(at: fixture.file("claude"), withDestinationURL: target)
  _ = try await fixture.add("claude")
  #expect(try String(contentsOf: target, encoding: .utf8) == "mine")
  #expect(fixture.valid("claude") == [id(try fixture.token("claude"))])

  #expect(chmod(fixture.directory.path, 0o755) == 0)
  let loose = await fixture.cli("add", "claude")
  #expect(loose.status == 1 && loose.error.contains("must be a 0700 directory"))
}

@Test func clientCommandsRefuseOtherArguments() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  for arguments in [
    ["add"], ["add", "Claude"], ["add", "../x"], ["add", "a.b"], ["add", "agent:x"],
    ["add", "claude", "codex"], ["add", String(repeating: "a", count: 64)], ["remove"], [],
    ["show", "claude"], ["list", "claude"], ["list", "--allow-changes"],
    ["remove", "claude", "--allow-changes"], ["remove", "claude", "--expires-in", "1h"],
    ["add", "claude", "--scope", "incus.delete"], ["add", "claude", "--output", "/tmp/x"],
    ["add", "claude", "--timeout", "5"], ["add", "claude", "--expires-in", "never"],
    ["add", "claude", "--allow-changes", "--allow-changes"],
    ["add", "claude", "--token-file", "/x"],
  ] {
    let capture = StartCapture()
    let status = await MacusCLI.run(
      arguments: ["mcp", "client"] + arguments + ["--state-dir", fixture.state.path],
      environment: [:], streams: capture.streams)
    #expect(status == 2, "\(arguments)")
    #expect(capture.output.isEmpty && !capture.error.isEmpty)
  }
  #expect(fixture.server.requests().isEmpty)
  #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
}

@Test func onlyAClientsOwnTokenFileNamesTheClient() throws {
  let state = URL(fileURLWithPath: "/private/tmp/macusn\(UUID().uuidString.prefix(8))")
  let clients = state.appendingPathComponent("clients")
  try FileManager.default.createDirectory(at: clients, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: state) }
  func name(_ path: String) -> String? { MCPClients.name(ofTokenFile: path, stateDirectory: state) }
  #expect(name(clients.path + "/claude.token") == "claude")
  // The same directory by another path.
  #expect(name("/tmp/\(state.lastPathComponent)/clients/claude.token") == "claude")
  #expect(name(state.path + "/clients/../clients/claude.token") == "claude")
  for other in [
    state.path + "/claude.token", clients.path + "/claude.txt", clients.path + "/Claude.token",
    clients.path + "/a/claude.token", "/private/tmp/clients/claude.token",
  ] { #expect(name(other) == nil, "\(other)") }
}

// Task 2.12 of route-workloads-through-exos: the access an agent has on the current route.

private func withoutTimes(_ text: String) -> String {
  text.replacing(/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z/, with: "TIME")
}

@Test func beforeASwitchTheTextIsTodaysAndTheJSONHasTwoMoreFields() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let state = fixture.state.path
  func setup(_ name: String) -> String {
    "\(name) mcp add \(name == "claude" ? "--scope user " : "")macus -- macus mcp --state-dir \(state) --token-file \(state)/clients/\(name).token"
  }

  // Recorded from the command as it was before this change.
  #expect(
    withoutTimes(await fixture.cli("add", "claude", "--allow-changes").output) == """
      Agent client added
        Name: claude
        Access: Changes allowed
        Expires: TIME
        Token file: \(state)/clients/claude.token

        This agent can create, change and stop your containers and virtual machines and run
        commands in them. Macus does not ask you before each step.

      Next steps
        \(setup("claude"))

      """)
  _ = await fixture.cli("add", "codex")
  #expect(
    withoutTimes(await fixture.cli("add", "codex").output) == """
      Agent client has a new token
        Name: codex
        Access: Look only
        Expires: TIME
        Token file: \(state)/clients/codex.token

        The earlier token is revoked. An agent that is already set up uses the new one.

      Next steps
        \(setup("codex"))

      """)
  #expect(
    withoutTimes(await fixture.cli("list").output) == """
      Agent clients

      claude
        Access: Changes allowed
        Scopes: runtime.read incus.read incus.write incus.exec
        Token: Active
        Expires: TIME
        Last used: Never

      codex
        Access: Look only
        Scopes: runtime.read incus.read
        Token: Active
        Expires: TIME
        Last used: Never

      """)

  let today: Set = [
    "name", "allow_changes", "scopes", "token_id", "token_state", "created_at", "expires_at",
    "last_used_at", "token_file",
  ]
  let added = try await fixture.add("claude")
  #expect(
    Set(added.keys)
      == today.union(["command", "bridge", "workload_route", "agreement_needed"]))
  for client in try await fixture.listed().values {
    #expect(
      Set(client.keys) == today.union(["in_token_file", "workload_route", "agreement_needed"]))
    #expect(client["workload_route"] as? String == "direct")
    #expect(client["agreement_needed"] as? Bool == false)
  }
  #expect(!(await fixture.cli("--help").output.contains("projects")))
}

@Test func afterASwitchTheAccessThroughExOSIsShown() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let look = """
      This agent can look at the instances in these projects: agents, builds.
      It can change nothing. It can see the names of their settings, but not a password stored
      there.

    """
  let ask = """
      This agent can ask to create instances in these projects: agents, builds.
      You approve each one, within 5 minutes. It cannot change, stop or delete instances or run
      commands in them.

    """
  fixture.server.setRoute("exos")
  let added = await fixture.cli("add", "claude", "--allow-changes").output
  #expect(added.contains("  Access: Changes with approval\n"))
  #expect(added.contains("\n\n" + ask + "\nNext steps\n"))
  #expect(!added.contains("does not ask you"))
  let codex = await fixture.cli("add", "codex").output
  #expect(codex.contains("  Access: Look only\n") && codex.contains("\n\n" + look))
  let list = await fixture.cli("list").output
  #expect(list.contains(look) && list.contains(ask))
  #expect(!list.contains("again") && !list.contains("does not answer"))

  let client = try #require(try await fixture.listed()["claude"])
  #expect(client["workload_route"] as? String == "exos")
  #expect(client["allow_changes"] as? Bool == true)
  #expect(client["projects"] as? [String] == ["agents", "builds"])
  #expect(states(client) == ["agents working working", "builds working working"])
  #expect(states(try await fixture.listed()["codex"]) == ["agents working -", "builds working -"])
  #expect(client["withdrawal_outstanding"] as? Bool == false)
  #expect(client["exos_answers"] as? Bool == true)
}

@Test func theListShowsEachAgentItsOwnProjects() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  for name in ["claude", "codex", "later"] {
    #expect(await fixture.cli("add", name, "--allow-changes").status == 0)
  }
  func own(_ projects: [String]) -> [String: Any] {
    [
      "projects": projects,
      "project_access": projects.map { ["project": $0, "look": "working", "create": "working"] },
    ]
  }
  fixture.server.setRoute(
    "exos",
    ["claude": own(["agents", "macus"]), "codex": own(["builds"]), "later": own([])])

  let list = await fixture.cli("list").output
  let ask = "  This agent can ask to create instances in these projects:"
  #expect(
    told(list, "claude") == ["  Access: Changes with approval", "\(ask) agents, macus."])
  #expect(told(list, "codex") == ["  Access: Changes with approval", "\(ask) builds."])
  #expect(
    told(list, "later") == [
      "  Access: No access to instances",
      "  This agent has no project yet, so there are no instances that it can use.",
    ])

  let listed = try await fixture.listed()
  #expect(listed["claude"]?["projects"] as? [String] == ["agents", "macus"])
  #expect(states(listed["claude"]) == ["agents working working", "macus working working"])
  #expect(listed["codex"]?["projects"] as? [String] == ["builds"])
  #expect(states(listed["codex"]) == ["builds working working"])
  #expect(listed["later"]?["projects"] as? [String] == [])
  #expect(states(listed["later"]) == [])
}

@Test func theListSaysWhichPathAgentsUseAlsoWithoutAnAgent() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  func list() async throws -> [String: Any] {
    let result = await fixture.cli("list", "--json")
    #expect(result.status == 0, "\(result.error)")
    return try jsonObject(Data(result.output.utf8))
  }

  for count in 0...1 {
    if count == 1 { _ = try await fixture.add("claude") }
    for route in ["direct", "exos"] {
      fixture.server.setRoute(route)
      let listing = try await list()
      #expect(Set(listing.keys) == ["clients", "workload_route"])
      #expect(listing["workload_route"] as? String == route)
      let clients = try #require(listing["clients"] as? [[String: Any]])
      #expect(
        clients.map { $0["workload_route"] as? String } == Array(repeating: route, count: count))
    }
  }

  // After a rollback the token reaches no path, and the path of agents is the direct one.
  fixture.server.setRoute("none")
  let ended = try await list()
  #expect(ended["workload_route"] as? String == "direct")
  #expect(try await fixture.listed()["claude"]?["workload_route"] as? String == "none")
}

@Test func aServerThatDoesNotSayThePathIsNotReadAsDirect() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.answerAsEarlierServer()
  for _ in 0...1 {
    let listing = try jsonObject(Data(await fixture.cli("list", "--json").output.utf8))
    #expect(listing["workload_route"] is NSNull)
    _ = try await fixture.add("claude")
  }

  // A value that is there and not one of the two is no answer.
  for value in [#""none""#, #""later""#, "null", "1"] {
    let answer = try jsonObject(Data(#"{"clients":[],"workload_route":\#(value)}"#.utf8))
    let data = mustJSON(200, answer)
    fixture.server.intercept = { _, path in path == "/control/agent-clients" ? data : nil }
    let result = await fixture.cli("list", "--json")
    #expect(result.status != 0 && result.output.isEmpty)
  }
}

/// `project_access` of a client in the JSON output: the project, `look` and `create`.
private func states(_ client: [String: Any]?) -> [String] {
  (client?["project_access"] as? [[String: Any]] ?? []).map {
    let create = $0["create"] is NSNull ? "-" : $0["create"] as? String ?? "missing"
    return "\($0["project"] ?? "") \($0["look"] ?? "") \(create)"
  }
}

private func reach(_ states: [(String, String?)]) -> [String: Any] {
  let projects = zip(["agents", "builds"], states).map { project, state -> [String: Any] in
    ["project": project, "look": state.0, "create": state.1.map { $0 as Any } ?? NSNull()]
  }
  return ["project_access": projects]
}

/// The part of `text` about the access of `name`, from `add` or from `list`.
private func told(_ text: String, _ name: String) -> [String] {
  let entry: Substring
  if text.hasPrefix("Agent clients\n") {
    let rest = text.components(separatedBy: "\n\n\(name)\n")
    entry = rest.count == 2 ? rest[1][...] : ""
  } else {
    entry = text[...]
  }
  let lines = entry.components(separatedBy: "\n")
  let next = lines.firstIndex { !$0.isEmpty && !$0.hasPrefix(" ") && !$0.hasPrefix("Agent") }
  return lines[..<(next ?? lines.count)].filter {
    $0.contains("Access:") || $0.contains("agent") && $0.contains("project")
      || $0.contains("earlier access") || $0.contains("instances until")
  }
}

@Test func onlyWhatExOSConfirmedIsShownAsAccess() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let look = "look at the instances in these projects:"
  let ask = "ask to create instances in these projects:"
  let waiting = "  exOS has not confirmed yet that this agent can"
  let refused = "  exOS does not let this agent"
  let unknown = "  Macus cannot find out now whether this agent can"
  let cases: [(states: [(String, String?)], access: String, lines: [String])] = [
    (
      [("waiting", nil), ("waiting", nil)], "Look only, not confirmed by exOS",
      ["\(waiting) \(look) agents, builds."]
    ),
    (
      [("refused", nil), ("refused", nil)], "No access to instances",
      ["\(refused) \(look) agents, builds."]
    ),
    (
      [("unknown", nil), ("unknown", nil)], "Look only, not confirmed by exOS",
      ["\(unknown) \(look) agents, builds."]
    ),
    (
      [("working", nil), ("refused", nil)], "Look only",
      ["  This agent can \(look) agents.", "\(refused) \(look) builds."]
    ),
    (
      [("waiting", nil), ("refused", nil)], "Look only, not confirmed by exOS",
      ["\(waiting) \(look) agents.", "\(refused) \(look) builds."]
    ),
    (
      [("working", "working"), ("waiting", "working")], "Changes with approval",
      [
        "  This agent can \(ask) agents, builds.", "  This agent can \(look) agents.",
        "\(waiting) \(look) builds.",
      ]
    ),
    (
      [("working", "refused"), ("working", "refused")], "Look only",
      ["\(refused) \(ask) agents, builds."]
    ),
    (
      [("unknown", "unknown"), ("unknown", "unknown")],
      "Changes with approval, not confirmed by exOS",
      ["\(unknown) \(ask) agents, builds.", "\(unknown) \(look) agents, builds."]
    ),
    // From a later server.
    (
      [("paused", nil), ("working", nil)], "Look only",
      ["  This agent can \(look) builds.", "\(unknown) \(look) agents."]
    ),
  ]
  for (states, access, lines) in cases {
    let changes = states[0].1 != nil
    fixture.server.setRoute("exos", ["claude": reach(states)])
    let added = await fixture.cli(["add", "claude"] + (changes ? ["--allow-changes"] : [])).output
    #expect(told(added, "claude") == ["  Access: \(access)"] + lines)
    #expect(told(await fixture.cli("list").output, "claude") == told(added, "claude"))
    // Only a promise is followed by what it means.
    #expect(added.contains("You approve each one") == states.contains { $0.1 == "working" })
    #expect(
      added.contains("It can change nothing.")
        == (!changes && states.contains { $0.0 == "working" }))
  }

  fixture.server.setRoute("exos", ["claude": ["project_access": [["project": "agents"]]]])
  let malformed = await fixture.cli("list")
  #expect(malformed.status == 1 && malformed.output.isEmpty)
}

@Test func aMissingReaderIsLocalEvenWhenExOSAnswers() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let blocked = reach([("blocked", "blocked"), ("blocked", "blocked")])
    .merging(["access_blocked": "reader_key_missing"]) { $1 }
  fixture.server.setRoute("exos", ["claude": blocked])
  let added = await fixture.cli("add", "claude", "--allow-changes")
  let listed = await fixture.cli("list")
  for result in [added, listed] {
    #expect(result.status == 0)
    #expect(result.output.contains("Access: No access to instances"))
    #expect(result.output.lowercased().contains("reader key"))
    #expect(!result.output.contains("This agent can"))
    #expect(!result.output.contains("You approve each one"))
    #expect(!result.output.contains("exOS does not answer"))
    #expect(!result.output.contains("exOS does not let"))
    #expect(!result.output.contains("exOS has not confirmed"))
    #expect(result.output.contains("ask to create instances in these projects: agents, builds."))
    #expect(result.output.contains("look at the instances in these projects: agents, builds."))
  }
  let addedJSON = try await fixture.add("claude", "--allow-changes")
  let all = try await fixture.listed()
  let listedJSON = try #require(all["claude"])
  for row in [addedJSON, listedJSON] {
    #expect(row["access_blocked"] as? String == "reader_key_missing")
    #expect(row["exos_answers"] as? Bool == true)
    #expect(row["projects"] as? [String] == ["agents", "builds"])
    #expect(states(row) == ["agents blocked blocked", "builds blocked blocked"])
  }

  fixture.server.setRoute("exos")
  let recovered = await fixture.cli("list")
  #expect(recovered.status == 0)
  #expect(recovered.output.contains("This agent can ask to create instances"))
  #expect(!recovered.output.lowercased().contains("reader key"))
  let fresh = try await fixture.listed()
  #expect(fresh["claude"]?["token_id"] as? String == addedJSON["token_id"] as? String)
  #expect(states(fresh["claude"]) == ["agents working working", "builds working working"])
}

@Test func anExpiredTokenStillShowsLocalFailuresWithoutAccess() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.setRoute("exos")
  let added = try await fixture.add("claude", "--allow-changes")
  for reason in ["reader_key_missing", "access_unavailable", nil] {
    var expired: [String: Any] = [
      "token_state": "expired", "allow_changes": false, "project_access": [],
    ]
    expired["access_blocked"] = reason
    fixture.server.setRoute("exos", ["claude": expired])
    let row = try #require(try await fixture.listed()["claude"])
    #expect(row["token_state"] as? String == "expired")
    #expect(row["token_id"] as? String == added["token_id"] as? String)
    #expect(row["scopes"] as? [String] == added["scopes"] as? [String])
    #expect(row["access_blocked"] as? String == reason)
    #expect(row["allow_changes"] as? Bool == false)
    #expect(row["agreement_needed"] as? Bool == false)
    #expect((row["project_access"] as? [Any])?.isEmpty == true)
    let listed = await fixture.cli("list")
    #expect(listed.status == 0)
    #expect(listed.output.contains("Token: Expired"))
    #expect(listed.output.contains("Access: No access to instances"))
    #expect(!listed.output.contains("This agent can"))
    #expect(listed.output.contains("reader key") == (reason == "reader_key_missing"))
    #expect(
      listed.output.contains("cannot verify local access") == (reason == "access_unavailable"))
  }
}

@Test func changingRoutesInvalidateTheAnswerWithoutAnOutage() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  var changed = reach([("unknown", nil), ("unknown", nil)])
  changed["route_changed"] = true
  changed["exos_answers"] = false
  changed["allow_changes"] = false
  changed["agreement_needed"] = true
  fixture.server.setRoute("exos", ["claude": changed])
  let added = await fixture.cli("add", "claude", "--allow-changes")
  let listed = await fixture.cli("list")
  for result in [added, listed] {
    #expect(result.status == 0)
    #expect(result.output.contains("Access: Not confirmed"))
    #expect(result.output.contains("route changed"))
    #expect(result.output.contains("macus mcp client list"))
    #expect(!result.output.contains("exOS does not answer"))
    #expect(!result.output.contains("This agent can"))
    #expect(!result.output.contains("mcp client add"))
  }

  changed["access_blocked"] = "reader_key_missing"
  fixture.server.setRoute("exos", ["claude": changed])
  let blocked = await fixture.cli("list").output
  #expect(blocked.contains("No access to instances") && blocked.contains("reader key"))
  #expect(blocked.contains("macus mcp client list") && !blocked.contains("exOS does not answer"))
  #expect(!blocked.contains("mcp client add"))
  #expect(!blocked.contains("Changes need your agreement again"))
  #expect(blocked.contains("look at the instances in these projects: agents, builds."))
  let addedJSON = try await fixture.add("claude", "--allow-changes")
  let all = try await fixture.listed()
  let listedJSON = try #require(all["claude"])
  for row in [addedJSON, listedJSON] {
    #expect(row["route_changed"] as? Bool == true)
    #expect(row["exos_answers"] as? Bool == false)
    #expect(row["agreement_needed"] as? Bool == true)
    #expect(row["access_blocked"] as? String == "reader_key_missing")
    #expect(states(row) == ["agents unknown -", "builds unknown -"])
  }
}

@Test func aLocalBlockStillNamesTheProjectsInEachState() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  for reason in ["reader_key_missing", "access_unavailable"] {
    var mixed = reach([("working", "waiting"), ("refused", "unknown")])
    mixed["access_blocked"] = reason
    fixture.server.setRoute("exos", ["claude": mixed])
    let added = await fixture.cli("add", "claude", "--allow-changes")
    let listed = await fixture.cli("list")
    for result in [added, listed] {
      #expect(result.status == 0)
      let text = result.output
      #expect(text.contains("Access: No access to instances"))
      #expect(
        text.contains(
          "Macus blocks this agent locally when it tries to look at the instances in these projects: agents."
        ))
      #expect(
        text.contains(
          "exOS does not let this agent look at the instances in these projects: builds."))
      #expect(
        text.contains(
          "not confirmed yet that this agent can ask to create instances in these projects: agents."
        ))
      #expect(
        text.contains(
          "cannot find out now whether this agent can ask to create instances in these projects: builds."
        ))
      #expect(!text.contains("This agent can") && !text.contains("You approve each one"))
      #expect(!text.contains("exOS does not answer"))
    }

    // A new agreement is still required after resolving the local block.
    mixed["allow_changes"] = false
    mixed["agreement_needed"] = true
    fixture.server.setRoute("exos", ["claude": mixed])
    let advice = await fixture.cli("list").output
    #expect(advice.contains("mcp client add claude --allow-changes"))
    #expect(advice.contains("Resolve the local access problem first."))
    #expect(advice.contains("Changes need your agreement again"))
    #expect(!advice.contains("ask to create instances"))
  }
}

@Test func aLocalBlockWinsOverContradictoryProjectAccess() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  // Without a project override the fixture returns a working grant for each project.
  fixture.server.setRoute("exos", ["claude": ["access_blocked": "reader_key_missing"]])
  let look = try await fixture.add("claude")
  #expect(states(look) == ["agents blocked -", "builds blocked -"])
  #expect(look["allow_changes"] as? Bool == false)
  #expect(look["token_state"] as? String == "active")
  #expect(look["agreement_needed"] as? Bool == false)
  let changes = try await fixture.add("claude", "--allow-changes")
  #expect(states(changes) == ["agents blocked blocked", "builds blocked blocked"])
  #expect(changes["allow_changes"] as? Bool == true)
  #expect(changes["agreement_needed"] as? Bool == false)
  let text = await fixture.cli("list").output
  #expect(text.contains("reader key") && !text.contains("This agent can"))

  fixture.server.setRoute(
    "exos", ["claude": ["access_blocked": "access_unavailable", "withdrawal_outstanding": true]])
  let unavailable = await fixture.cli("list").output
  #expect(unavailable.contains("No access to instances"))
  #expect(unavailable.contains("earlier access ended"))
  #expect(unavailable.contains("look at the instances in these projects: agents, builds."))
  #expect(!unavailable.contains("reader key") && !unavailable.contains("This agent can"))
}

@Test func addShowsTheAccessOnceTheEarlierTokenIsRevoked() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let server = fixture.server
  server.setRoute("exos")
  _ = await fixture.cli("add", "claude", "--allow-changes")

  // The first answer still says look only. The end of the earlier token takes that away.
  server.intercept = { _, path in
    if path.hasSuffix("/complete") {
      let held = reach([("waiting", nil), ("waiting", nil)])
      server.setRoute("exos", ["claude": held.merging(["withdrawal_outstanding": true]) { $1 }])
    }
    return nil
  }
  let added = await fixture.cli("add", "claude").output
  #expect(added.contains("Access: No access to instances") && !added.contains("can look at"))
  #expect(added.contains("exOS has not confirmed yet that this agent's earlier access ended."))
  #expect(told(await fixture.cli("list").output, "claude") == told(added, "claude"))

  server.setRoute("exos")
  let json = try await fixture.add("claude")
  #expect(json["withdrawal_outstanding"] as? Bool == true)
  #expect(states(json) == ["agents waiting -", "builds waiting -"])
  let listed = try #require(try await fixture.listed()["claude"])
  for key in listed.keys where key != "in_token_file" {
    #expect("\(listed[key] ?? "")" == "\(json[key] ?? "")", "\(key)")
  }

  // exOS confirms it.
  server.intercept = nil
  server.setRoute("exos")
  let after = await fixture.cli("add", "claude").output
  #expect(after.contains("Access: Look only\n") && after.contains("can look at the instances"))
  #expect(told(await fixture.cli("list").output, "claude") == told(after, "claude"))
}

@Test func theAccessOfAnotherTokenIsNotShownAsThisOne() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.setRoute("exos")
  _ = await fixture.cli("add", "codex")
  let codex = try #require(try await fixture.listed()["codex"])
  let answer = mustJSON(200, ["client": codex, "replaced": [String]()])
  fixture.server.intercept = { _, path in path.hasSuffix("/complete") ? answer : nil }
  let (status, output, _) = await fixture.cli("add", "claude")
  #expect(status == 1 && output.isEmpty)
}

@Test func anEarlierServerWithoutTheNewFieldsStillWorks() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let direct = withoutTimes(await fixture.cli("add", "claude", "--allow-changes").output)
  let again = withoutTimes(await fixture.cli("add", "claude", "--allow-changes").output)
  let list = withoutTimes(await fixture.cli("list").output)
  fixture.server.answerAsEarlierServer()
  #expect(withoutTimes(await fixture.cli("add", "claude", "--allow-changes").output) == again)
  #expect(withoutTimes(await fixture.cli("list").output) == list)
  _ = await fixture.cli("remove", "claude")
  #expect(withoutTimes(await fixture.cli("add", "claude", "--allow-changes").output) == direct)

  // It does not say what works, so nothing is promised.
  fixture.server.setRoute("exos")
  for output in [await fixture.cli("add", "claude").output, await fixture.cli("list").output] {
    #expect(output.contains("Access: Look only, not confirmed by exOS"))
    #expect(output.contains("Macus cannot find out now whether this agent can look at"))
    #expect(!output.contains("This agent can"))
  }
  #expect(states(try await fixture.listed()["claude"]) == ["agents unknown -", "builds unknown -"])

  fixture.server.setRoute("exos", ["claude": ["token_state": "expired"]])
  let over = try await fixture.listed()["claude"]
  #expect((over?["project_access"] as? [Any])?.isEmpty == true)
  #expect(await fixture.cli("list").output.contains("Access: No access to instances"))
}

@Test func whatTheOwnerHasToKnowAfterARouteChangeIsShown() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  for name in ["claude", "codex", "old", "over"] {
    _ = try await fixture.add(name, "--allow-changes")
  }
  let again = "  macus --state-dir \(fixture.state.path) mcp client add"

  let silent: [String: Any] = ["exos_answers": false].merging(
    reach([("unknown", nil), ("unknown", nil)])
  ) { $1 }
  fixture.server.setRoute(
    "exos",
    [
      "claude": silent.merging(["allow_changes": false, "agreement_needed": true]) { $1 },
      "codex": silent.merging(["allow_changes": false, "withdrawal_outstanding": true]) { $1 },
      "old": silent.merging(["allow_changes": false, "token_state": "expired"]) { $1 },
      "over": silent.merging([
        "allow_changes": false, "token_state": "expired", "withdrawal_outstanding": true,
      ]) { $1 },
    ])
  let list = await fixture.cli("list").output
  let entries = list.components(separatedBy: "\n\n")
  let claude = try #require(entries.first { $0.hasPrefix("claude\n") })
  #expect(claude.contains("Access: Look only, not confirmed by exOS"))
  #expect(claude.contains("Macus cannot find out now whether this agent can look at"))
  #expect(!claude.contains("This agent can"))
  #expect(
    claude.hasSuffix("  Changes need your agreement again:\n\(again) claude --allow-changes"))
  let codex = try #require(entries.first { $0.hasPrefix("codex\n") })
  #expect(codex.contains("exOS has not confirmed yet that this agent's earlier access ended."))
  #expect(codex.contains("Access: No access to instances") && !codex.contains("Look only"))
  #expect(!codex.contains("can look at the instances"))
  let old = try #require(entries.first { $0.hasPrefix("old\n") })
  #expect(old.contains("Token: Expired") && !old.contains("This agent can"))
  #expect(old.contains("Access: No access to instances") && !old.contains("Look only"))
  // A new token would not help before exOS confirmed, so an expired one does not hide that.
  let over = try #require(entries.first { $0.hasPrefix("over\n") })
  #expect(over.contains("Token: Expired") && over.contains("Access: No access to instances"))
  #expect(over.contains("exOS has not confirmed yet that this agent's earlier access ended."))
  // Said once for all agents.
  #expect(list.components(separatedBy: "exOS does not answer.").count == 2)
  #expect(list.hasSuffix("Agents cannot use instances until it does.\n"))
  #expect(try await fixture.listed()["claude"]?["agreement_needed"] as? Bool == true)

  fixture.server.setRoute("none", ["claude": ["allow_changes": false]])
  let ended = await fixture.cli("list").output
  #expect(
    ended.contains(
      "  Connect this agent again to give it access:\n\(again) claude\n"))
  #expect(ended.contains("Access: No access to instances") && !ended.contains("Look only"))
  #expect(try await fixture.listed()["claude"]?["workload_route"] as? String == "none")

  // An answer that this version does not know is not shown as something else.
  fixture.server.setRoute("elsewhere")
  let unknown = await fixture.cli("list")
  #expect(unknown.status == 1 && unknown.output.isEmpty)
}

@Test func theOwnerNamesTheProjectsOfAgents() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  #expect(
    await fixture.cli("projects").output == "Projects for agents\n  None are named.\n")
  #expect(
    await fixture.cli("projects", "builds", "agents").output
      == "Projects for agents\n  agents\n  builds\n")
  let shown = await fixture.cli("projects", "--json")
  #expect(try jsonObject(Data(shown.output.utf8))["projects"] as? [String] == ["agents", "builds"])
  #expect(fixture.server.requests().map(\.method) == ["GET", "POST", "GET"])
  #expect(await fixture.cli("projects", "agents", "--allow-changes").status == 2)
}

@Test func theOwnerClosesProjectsOfAgents() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  // Before agents use exOS, no project is called closed: they reach all of them directly.
  _ = await fixture.cli("projects", "agents", "old")
  #expect(
    await fixture.cli("projects", "agents").output == "Projects for agents\n  agents\n")
  _ = await fixture.cli("projects", "agents", "builds", "tests")
  fixture.server.setRoute("exos")

  let opened = await fixture.cli("projects", "agents", "new")
  #expect(opened.status == 1 && opened.output.isEmpty)
  #expect(opened.error.contains("you can only close projects"))

  #expect(
    await fixture.cli("projects", "agents").output == """
      Projects for agents
        agents

        Closed: builds, tests. Nothing in there was stopped, changed or deleted.

        If exOS was still creating an instance there, Incus finishes it, but exOS can't report how it ended.
        Look for the instance yourself:
          incus list macus: --project builds
          incus list macus: --project tests

      """)
  let shown = await fixture.cli("projects", "--json").output
  #expect(try jsonObject(Data(shown.utf8)).keys.sorted() == ["projects"])

  // The last one needs its own flag, so that no names never mean all.
  let last = await fixture.cli("projects", "--none", "--json").output
  let object = try jsonObject(Data(last.utf8))
  #expect(object["projects"] as? [String] == [] && object["closed"] as? [String] == ["agents"])
  #expect(object["closing"] == nil)
  let body = try #require(fixture.server.requests().last?.body)
  #expect(try jsonObject(body)["projects"] as? [String] == [])
  let before = fixture.server.requests().count
  #expect(await fixture.cli("projects", "--none", "agents").status == 2)
  #expect(await fixture.cli("list", "--none").status == 2)
  #expect(await fixture.cli("projects", "--none", "--none").status == 2)
  #expect(fixture.server.requests().count == before)
}

@Test(arguments: [
  (["incus", "exos"], "Incus and exOS have"), (["incus"], "Incus has"), (["exos"], "exOS has"),
])
func aProjectIsNotCalledClosedBeforeEveryoneHasConfirmed(sides: [String], who: String)
  async throws
{
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = try await fixture.add("claude")
  _ = await fixture.cli("projects", "agents", "builds")
  let unchanged = await fixture.cli("list").output
  fixture.server.setWaiting(for: sides)
  let outstanding = """

      Not closed yet: builds. \(who) not confirmed it.
      Macus keeps trying. macus mcp client list shows whether it is still outstanding.

    """
  let closed = await fixture.cli("projects", "agents")
  #expect(closed.status == 0)
  let running = """

      If exOS was still creating an instance there, Incus finishes it, but exOS can't report how it ended.
      Look for the instance yourself:
        incus list macus: --project builds

    """
  #expect(closed.output == "Projects for agents\n  agents\n" + outstanding + running)
  #expect(await fixture.cli("projects").output == closed.output)
  #expect(await fixture.cli("list").output == unchanged + outstanding)

  for command in ["projects", "list"] {
    let answer = try jsonObject(Data(await fixture.cli(command, "--json").output.utf8))
    let closing = try #require(answer["closing"] as? [[String: Any]])
    #expect(closing.count == 1 && closing[0]["project"] as? String == "builds")
    #expect(closing[0]["waiting_for"] as? [String] == sides)
    #expect(answer["closed"] == nil)
  }

  fixture.server.setWaiting(for: [])
  #expect(await fixture.cli("list").output == unchanged)
  let listed = try jsonObject(Data(await fixture.cli("list", "--json").output.utf8))
  #expect(listed.keys.sorted() == ["clients", "workload_route"])

  // An answer that this version does not know is not shown as closed.
  fixture.server.setWaiting(for: ["somebody"])
  _ = await fixture.cli("projects", "agents", "builds")
  let unknown = await fixture.cli("projects", "agents")
  #expect(unknown.status == 1 && unknown.output.isEmpty)
}

@Test func namingProjectsLeavesThoseThatMacusMade() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = await fixture.cli("projects", "agents", "builds")
  fixture.server.make("macus")
  #expect(
    await fixture.cli("projects").output == """
      Projects for agents
        agents
        builds
        macus (made by Macus)

      """)
  #expect(
    await fixture.cli("projects", "agents").output == """
      Projects for agents
        agents
        macus (made by Macus)

        This command changes only projects that you made yourself. 1 project that Macus made stays open.
        To close one of those: macus mcp project close PROJECT

      """)

  // One that was opened since the owner looked.
  fixture.server.make("other-macus")
  let none = await fixture.cli("projects", "--none")
  #expect(
    none.output == """
      Projects for agents
        macus (made by Macus)
        other-macus (made by Macus)

        This command changes only projects that you made yourself. 2 projects that Macus made stay open.
        To close one of those: macus mcp project close PROJECT

      """)
  let shown = try jsonObject(Data(await fixture.cli("projects", "--json").output.utf8))
  #expect(shown["projects"] as? [String] == ["macus", "other-macus"])
  #expect(shown["made_by_macus"] as? [String] == ["macus", "other-macus"])

  let refused = await fixture.cli("projects", "macus")
  #expect(refused.status == 1 && refused.output.isEmpty)
  #expect(refused.error.contains("macus mcp project close PROJECT"))
}

@Test func theOwnerSeesWhatANamedProjectLacks() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let disk =
    "incus profile device add macus:default root disk path=/ pool=default size=2GiB --project agents"
  let network =
    "incus profile device add macus:default eth0 nic network=incusbr0 name=eth0 --project agents"
  let problems = [
    ["code": "no_disk", "message": "Its profile has no disk."],
    ["code": "no_network", "message": "Its profile has no network."],
  ]
  let empty: [String: Any] = [
    "project": "agents", "state": "not_ready", "problems": problems, "commands": [disk, network],
  ]
  let setting: [String: Any] = [
    "project": "builds", "state": "not_ready", "commands": [String](),
    "problems": [
      [
        "code": "setting",
        "message": "Its profile has settings that exOS does not allow: security.nesting.",
      ]
    ],
  ]
  let unknown: [String: Any] = [
    "project": "notes", "state": "unknown", "problems": [[String: Any]](),
    "commands": [String](),
  ]
  fixture.server.setChecks([empty, setting, unknown])
  let shown = await fixture.cli("projects", "agents", "builds", "notes")
  #expect(
    shown.output == """
      Projects for agents
        agents
        builds
        notes

        Agents cannot create containers in agents yet.
          Its profile has no disk.
          Its profile has no network.
        To add what is missing:
          \(disk)
          \(network)

        Agents cannot create containers in builds yet.
          Its profile has settings that exOS does not allow: security.nesting.

        Macus could not check whether agents can create containers in notes, because Incus gave
        no answer. When the runtime runs, run this command again.

      """)
  #expect(shown.status == 0)

  let json = try jsonObject(
    Data(await fixture.cli("projects", "agents", "builds", "notes", "--json").output.utf8))
  #expect(
    json["checks"] as? NSArray == [empty, setting, unknown] as NSArray)
  // Only naming them checks them.
  #expect(!(await fixture.cli("projects").output.contains("cannot create")))

  // An answer that is not understood is not taken for a project that is ready.
  for damaged in [
    ["project": "agents"], empty.merging(["state": "fine"]) { $1 },
    empty.merging(["problems": [[String: Any]]()]) { $1 },
    empty.merging(["problems": [["code": "no_disk"]]]) { $1 },
  ] {
    fixture.server.setChecks([damaged])
    let answer = await fixture.cli("projects", "agents")
    #expect(answer.status == 1 && answer.output.isEmpty)
  }
}

@Test func theOwnerClosesOneProjectByName() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  _ = await fixture.cli("projects", "agents", "builds")
  fixture.server.make("macus", "other-macus", "notes")
  // Without exOS nothing is called closed.
  #expect(
    await fixture.mcp(["project", "close", "notes"]).output == """
      Project for agents
        Name: notes
        Agents: claude, codex

        It is off your list. Agents do not use exOS, so they still reach it directly.

      """)
  fixture.server.setRoute("exos")
  let running = """

      If exOS was still creating an instance there, Incus finishes it, but exOS can't report how it ended.
      Look for the instance yourself:
        incus list macus: --project macus

    """
  let closed = await fixture.mcp(["project", "close", "macus"])
  #expect(
    closed.output == """
      Project for agents
        Name: macus
        Agents: claude, codex

        It is closed to all agents. Nothing in there was stopped, changed or deleted.

      """ + running)
  let body = try #require(fixture.server.requests().last)
  #expect(body.path == "/control/agent-projects/3/close")
  #expect(try jsonObject(body.body)["revision"] as? Int == 7)
  let left = try jsonObject(Data(await fixture.cli("projects", "--json").output.utf8))
  #expect(left["projects"] as? [String] == ["agents", "builds", "other-macus"])

  // One that the owner made, which nobody has confirmed yet.
  fixture.server.setWaiting(for: ["incus", "exos"])
  let waiting = await fixture.mcp(["project", "close", "builds"])
  #expect(waiting.status == 0 && !waiting.output.contains("It is closed"))
  #expect(waiting.output.contains("Agents: None"))
  #expect(waiting.output.contains("Not closed yet: builds. Incus and exOS have not confirmed it."))
  #expect(waiting.output.contains("incus list macus: --project builds"))
}

@Test func theOwnerCancelsAnOpening() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.make("macus", "notes", "other-macus", "later")
  fixture.server.setOpening(read: true, closed: true)
  let cancelled = """
      Agents: claude, codex

      Macus was still opening it, and that is cancelled. Macus takes the project out of Incus again,
      if nothing but Macus's own things are in it. It can still be there for a while. To look:
        incus project list macus:

    """
  // Without exOS an agent needs no opening.
  let direct = await fixture.mcp(["project", "close", "notes"])
  #expect(direct.status == 0)
  #expect(
    direct.output == "Project for agents\n  Name: notes\n" + cancelled + """

        Agents do not use exOS, so they reach it directly as long as it is in Incus.

      """)

  fixture.server.setRoute("exos")
  #expect(
    await fixture.mcp(["project", "close", "macus"]).output
      == "Project for agents\n  Name: macus\n" + cancelled)

  // It opened after the command had read it, and what is in it stays.
  fixture.server.setOpening(read: true, closed: false)
  let closed = await fixture.mcp(["project", "close", "other-macus"])
  #expect(closed.output.contains("It is closed to all agents. Nothing in there was stopped"))
  #expect(!closed.output.contains("cancelled"))

  fixture.server.setOpening(read: false, closed: true)
  fixture.server.setWaiting(for: ["incus"])
  let waiting = await fixture.mcp(["project", "close", "later"])
  #expect(waiting.output.contains("that is cancelled"))
  #expect(waiting.output.contains("Not closed yet: later. Incus has not confirmed it."))
  for text in ["Nothing in there", "It is closed", "exOS was still creating"] {
    #expect(!waiting.output.contains(text))
  }
}

@Test func aProjectThatIsNotClosedIsNotCalledClosed() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.make("macus")
  let missing = await fixture.mcp(["project", "close", "other"])
  #expect(missing.status == 1 && missing.output.isEmpty)
  #expect(missing.error.contains("No project for agents is named other. Nothing was changed"))

  // The project is another one by the time the change arrives.
  fixture.server.intercept = { method, _ in
    method == "POST"
      ? mustJSON(409, errorObject(code: "conflict", message: "It was changed")) : nil
  }
  let changed = await fixture.mcp(["project", "close", "macus"])
  #expect(changed.status == 1 && changed.output.isEmpty && changed.error.contains("It was changed"))

  // Without a clear answer it is neither closed nor open, and nothing is sent again.
  let answer: [String: Any] = [
    "project": "macus", "cancelled": true, "closing": [Any](), "workload_route": "exos",
  ]
  let unclear = [
    Data(), Data("HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\n{".utf8),
    mustJSON(503, errorObject(code: "unavailable", message: "The store is not running")),
    mustJSON(200, answer.filter { $0.key != "cancelled" }),
    mustJSON(200, answer.merging(["project": "other"]) { $1 }),
  ]
  for state in [true, false] {
    fixture.server.setOpening(read: state, closed: state)
    for data in unclear {
      let before = fixture.server.requests().count
      fixture.server.intercept = { method, _ in method == "POST" ? data : nil }
      let lost = await fixture.mcp(["project", "close", "macus"])
      #expect(lost.status == 1 && lost.output.isEmpty)
      #expect(lost.error.contains("it is not known whether macus was closed"))
      #expect(!lost.error.lowercased().contains("nothing was changed"))
      #expect(!lost.error.contains("cancelled"))
      #expect(fixture.server.requests().count == before + 2)
    }
  }

  let sent = fixture.server.requests().count
  for arguments in [
    ["close"], ["close", "macus", "builds"], ["close", "-x"], ["close", "a/b"], ["close", ""],
    ["close", "macus", "--json"], ["close", "macus", "--none"], ["close", "macus", "--confirm"],
    ["close", "macus", "--timeout", "5"], ["close", "macus", "--token-file", "/x"], ["list"],
    ["open", "macus"], [],
  ] {
    #expect(await fixture.mcp(["project"] + arguments).status == 2, "\(arguments)")
  }
  #expect(fixture.server.requests().count == sent)
}

@Test func theSwitchIsRefusedWithEveryReason() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.setSwitch(missing: ["exOS does not answer.", "The app is too old."])
  #expect(
    await fixture.cli("route").output == """
      How agents reach instances
        Path: Directly

        Agents cannot use exOS yet:
        - exOS does not answer.
        - The app is too old.

      """)

  for arguments in [["route", "exos"], ["route", "exos", "--confirm"]] {
    let refused = await fixture.cli(arguments)
    #expect(refused.status == 1 && refused.output.isEmpty)
    #expect(refused.error.contains("nothing was changed"))
    #expect(refused.error.contains("exOS does not answer. The app is too old."))
  }
  #expect(!fixture.server.requests().contains { $0.method == "POST" })
}

@Test func theOwnerConfirmsTheSwitchAndTheRollback() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let command = "macus --state-dir \(fixture.state.path) mcp client route"

  let unconfirmed = await fixture.cli("route", "exos")
  #expect(unconfirmed.status == 1 && unconfirmed.output.isEmpty)
  #expect(unconfirmed.error.contains("Nothing was changed."))
  #expect(unconfirmed.error.contains("\(command) exos --confirm"))
  #expect(!fixture.server.requests().contains { $0.method == "POST" })

  #expect(
    await fixture.cli("route", "exos", "--confirm").output == """
      Agents now use exOS
        Every agent can only look at instances in its own projects. Changes need your agreement
        again for each agent.

      Next steps
        macus --state-dir \(fixture.state.path) mcp client list

      """)
  #expect(
    await fixture.cli("route").output == """
      How agents reach instances
        Path: Through exOS

      """)
  // Repeated after a lost answer, it needs no confirmation and changes nothing.
  #expect(
    await fixture.cli("route", "exos").output
      == "Agents already use exOS\n  Nothing was changed.\n")

  // A rollback does not depend on what a switch needs.
  fixture.server.setSwitch(missing: ["exOS does not answer."], ended: 2)
  let rollback = await fixture.cli("route", "direct")
  #expect(rollback.status == 1 && rollback.error.contains("until you connect it again"))
  #expect(
    await fixture.cli("route", "direct", "--confirm").output == """
      Agents no longer use exOS
        No agent reaches an instance until you connect it again.

        Requests that were still running and were ended: 2. What they did may have taken effect.

      Next steps
        macus --state-dir \(fixture.state.path) mcp client list

      """)
  // It also stops a switch that is still checking what it needs, which nobody can see.
  #expect(
    await fixture.cli("route", "direct", "--confirm").output == """
      Agents already reach instances directly
        A switch to exOS that had not finished will not go on.

      """)
  #expect(
    await fixture.cli("route", "direct").output
      == "Agents already reach instances directly\n  Nothing was changed.\n")
  let json = try jsonObject(
    Data(await fixture.cli("route", "direct", "--confirm", "--json").output.utf8))
  #expect(json["route"] as? String == "direct" && json["changed"] as? Bool == false)
  #expect(json["ended"] as? Int == 0)
}

@Test func aRouteThatChangesMeanwhileIsNotChangedWithoutConfirmation() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  // Another command switches after this one has looked.
  fixture.server.intercept = { [server = fixture.server] method, _ in
    if method == "POST" { server.setRoute("exos") }
    return nil
  }
  let refused = await fixture.cli("route", "direct")
  #expect(refused.status == 1 && refused.output.isEmpty)
  #expect(refused.error.contains("It was not confirmed. Nothing was changed"))
  fixture.server.intercept = nil
  #expect(await fixture.cli("route").output.contains("Path: Through exOS"))
}

@Test func aRollbackCancelsASwitchThatStillWaits() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  let command = "macus --state-dir \(fixture.state.path) mcp client route direct --confirm"
  fixture.server.setSwitch(missing: ["exOS does not answer."], ended: 1, changingTo: "exos")
  #expect(
    await fixture.cli("route").output == """
      How agents reach instances
        Path: Directly

        Agents are changing to exOS now. Macus is waiting for their running requests.
        To cancel it, run \(command)

      """)
  let unconfirmed = await fixture.cli("route", "direct")
  #expect(unconfirmed.status == 1 && unconfirmed.output.isEmpty)
  #expect(unconfirmed.error.contains("A switch to exOS is under way. Nothing was changed."))
  #expect(unconfirmed.error.contains(command))
  #expect(!fixture.server.requests().contains { $0.method == "POST" })
  let second = await fixture.cli("route", "exos", "--confirm")
  #expect(second.status == 1 && second.error.contains("Another command changes it"))

  #expect(
    await fixture.cli("route", "direct", "--confirm").output == """
      The switch to exOS was cancelled
        Agents stay on the direct path and keep their access.

        Requests that were still running and were ended: 1. What they did may have taken effect.

      """)
}

@Test func aRollbackUnderWayIsShownAndRefusesOthers() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.setRoute("exos")
  fixture.server.setSwitch(changingTo: "direct")
  #expect(
    await fixture.cli("route").output == """
      How agents reach instances
        Path: Through exOS

        Agents are changing to the direct path now. Macus is waiting for their running requests.

      """)
  for arguments in [["route", "exos"], ["route", "direct", "--confirm"]] {
    let refused = await fixture.cli(arguments)
    #expect(refused.status == 1 && refused.output.isEmpty)
    #expect(refused.error.contains("Another command changes it"))
  }
}

@Test func aLostAnswerToTheSwitchIsNotReportedAsUnchanged() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  fixture.server.intercept = { method, _ in method == "POST" ? Data() : nil }
  let lost = await fixture.cli("route", "exos", "--confirm")
  #expect(lost.status == 1 && lost.output.isEmpty)
  #expect(lost.error.contains("it is not known which path agents use now"))
  #expect(!lost.error.contains("nothing was changed"))
}

@Test func theRouteCommandIsStrictAndNotInTheHelp() async throws {
  let fixture = try ClientFixture()
  defer { fixture.remove() }
  for arguments in [
    ["route", "elsewhere"], ["route", "exos", "direct"], ["route", "--confirm"],
    ["list", "--confirm"], ["route", "exos", "--allow-changes"],
  ] {
    #expect(await fixture.cli(arguments).status == 2)
  }
  #expect(fixture.server.requests().isEmpty)
  #expect(!(await fixture.cli("--help").output.contains("client route")))
}
