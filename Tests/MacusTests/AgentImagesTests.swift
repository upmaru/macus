import Foundation
import Testing

@testable import Macus

private let images = ["mcp", "client", "images"]
private let path = "/control/agent-images"
private let first = String(repeating: "a", count: 64)
private let second = String(repeating: "c", count: 64)

/// As `Macus.Control.Router` answers, which `Macus.Incus.ImagesTest` checks.
private func plan(
  id: Any = "plan-1", agents: [String] = ["claude"], gone: [String] = [],
  replaces: Any = NSNull(), route: String = "exos"
) -> Data {
  let version: [String: Any] = [
    "name": "debian/13", "fingerprint": second, "released_at": "2027-01-01T05:24:00.000000Z",
    "size": 95_400_000, "replaces": replaces,
  ]
  let images: [Any] = id is NSNull ? [] : [version]
  let plan: [String: Any] = [
    "plan": id, "images": images, "names": ["debian/13"], "agents": agents, "gone": gone,
    "route": route,
  ]
  return mustJSON(200, plan)
}

private func image(
  waiting: Any = NSNull(), projects: [String] = [], newer: [String: Any]? = nil,
  agents: [String] = ["claude"]
) -> [String: Any] {
  var image: [String: Any] = [
    "name": "debian/13", "fingerprint": second, "released_at": "2027-01-01T05:24:00.000000Z",
    "agents": agents, "waiting_for": waiting, "projects": projects,
  ]
  image["newer"] = newer
  return image
}

private func run(
  _ arguments: [String], answer: String? = nil, terminal: Bool = false,
  server: @escaping @Sendable (_ method: String, _ path: String) -> Data?
) async throws -> (status: Int32, output: String, error: String, requests: [String]) {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("mi-\(UUID().uuidString.prefix(8))", isDirectory: true)
  try FileManager.default.createDirectory(
    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  defer { try? FileManager.default.removeItem(at: directory) }
  let control = try ControlServerFixture(state: directory)
  defer { control.stop() }
  control.intercept = server

  let capture = StartCapture()
  var streams = capture.streams
  streams.stdinIsTTY = terminal
  streams.stdoutIsTTY = terminal
  streams.readAnswer = { answer }
  let status = await MacusCLI.run(
    arguments: ["--state-dir", directory.path] + arguments, environment: ["TERM": "dumb"],
    streams: streams)
  let plain = { (text: String) in
    text.replacingOccurrences(of: "\\/", with: "/")
      .replacingOccurrences(of: directory.standardizedFileURL.path, with: "STATE")
      .replacingOccurrences(of: directory.path, with: "STATE")
      .replacingOccurrences(of: "\r", with: "")
  }
  let requests = control.requests().map { request in
    let body = String(decoding: request.body, as: UTF8.self)
    return "\(request.method) \(request.path) \(body)".replacingOccurrences(of: "\\/", with: "/")
  }
  return (status, plain(capture.output), plain(capture.error), requests)
}

private let allowed: @Sendable (String, String) -> Data? = { _, asked in
  asked == path + "/plan" ? plan() : mustJSON(200, ["images": [image()]])
}

@Test func anImageIsAllowedWithOneCommand() async throws {
  let expected = """
    Images that agents could ask for
      debian/13, version of 2027-01-01 (cccccccccccc), 96 MB to download

      For these agents, which may ask for changes: claude.

      Incus gets the images now. This can take some minutes.

    Agents can use these images now
      debian/13: 2027-01-01 (cccccccccccc). Ready

    """
  let done = try await run(images + ["add", "debian/13", "--confirm"], server: allowed)
  #expect(done.status == 0 && done.error.isEmpty)
  #expect(done.output == expected)
  #expect(
    done.requests == [
      "POST \(path)/plan {\"add\":\"debian/13\"}",
      "POST \(path) {\"confirm\":true,\"plan\":\"plan-1\"}",
    ])
}

@Test(arguments: ["y", " Yes ", "n", "", "yes please", nil])
func aTerminalAsksBeforeAnythingChanges(answer: String?) async throws {
  let asked = try await run(
    images + ["update"], answer: answer, terminal: true, server: allowed)
  #expect(asked.status == 0 && asked.error.isEmpty)
  #expect(asked.output.contains("For these agents, which may ask for changes: claude."))
  #expect(asked.output.contains("Allow this? [y/N] "))
  let yes = ["y", " Yes "].contains(answer)
  #expect(asked.output.contains("Agents can use these images now") == yes)
  #expect(asked.output.contains("Nothing was changed.") == !yes)
  #expect(asked.requests.count == (yes ? 2 : 1))
  #expect(asked.requests[0] == "POST \(path)/plan {\"update\":null}")
}

@Test func withoutATerminalOrWithJSONItNeedsTheFlag() async throws {
  for (flags, terminal) in [([], false), (["--json"], true)] {
    let refused = try await run(
      images + ["update", "debian/13"] + flags, answer: "y", terminal: terminal
    ) { _, _ in plan(replaces: "2026-12-29T05:24:00.000000Z") }
    #expect(refused.status == 1 && refused.output.isEmpty)
    for text in [
      "debian/13, version of 2027-01-01 (cccccccccccc), instead of the one of 2026-12-29",
      "For these agents, which may ask for changes: claude.", "Nothing was changed.",
      "macus --state-dir STATE mcp client images update debian/13 --confirm",
    ] { #expect(refused.error.contains(text)) }
    #expect(refused.requests == ["POST \(path)/plan {\"update\":\"debian/13\"}"])
  }
}

@Test func withNothingNewerNothingIsAsked() async throws {
  let same = try await run(images + ["update"], terminal: true) { _, _ in
    plan(id: NSNull(), gone: ["old/1"])
  }
  #expect(same.status == 0)
  #expect(
    same.output == """
      There is no newer version
        Nothing was changed.

        The image server does not have these any more, so they stay as they are: old/1.

      """)
  #expect(same.requests.count == 1)
  let json = try await run(images + ["update", "--json"]) { _, _ in plan(id: NSNull()) }
  #expect(json.status == 0)
  #expect(try jsonObject(Data(json.output.utf8))["changed"] as? Bool == false)
}

@Test func whatIsMissingIsNotCalledAllowed() async throws {
  for (waiting, text) in [
    ("baseline", "Waiting for exOS to allow this version"),
    ("projects", "Missing in these projects: builds"),
    ("grants", "Waiting for exOS to let your agents use this version"),
    ("other", "Waiting"),
  ] {
    let body = mustJSON(200, ["images": [image(waiting: waiting, projects: ["builds"])]])
    let done = try await run(images + ["add", "debian/13", "--confirm"]) { _, asked in
      asked == path + "/plan" ? plan() : body
    }
    #expect(done.status == 0)
    #expect(done.output.contains("Not all of this is ready yet"))
    #expect(done.output.contains("debian/13: 2027-01-01 (cccccccccccc). \(text)\n"))
    #expect(done.output.contains("Macus goes on by itself."))
    #expect(done.output.contains("  macus --state-dir STATE mcp client images\n"))
    #expect(!done.output.contains("Agents can use"))
  }
}

@Test func aLostAnswerAboutImagesIsNotShownAsNothingChanged() async throws {
  let lost = try await run(images + ["update", "--confirm"]) { _, asked in
    asked == path + "/plan" ? plan() : Data()
  }
  #expect(lost.status == 1)
  #expect(lost.error.contains("it is not known whether your agents have the new versions"))
  #expect(!lost.error.contains("othing was changed"))
  let removed = try await run(images + ["remove", "debian/13"]) { _, _ in Data() }
  #expect(removed.status == 1)
  #expect(removed.error.contains("it is not known whether your agents can still use debian/13"))
  #expect(!removed.error.contains("othing was changed"))
}

@Test func theServersRefusalIsShown() async throws {
  let message = "The project builds has an alias debian/13 that Macus did not make"
  let refused = try await run(images + ["add", "debian/13", "--confirm"]) { _, _ in
    mustJSON(409, errorObject(code: "conflict", message: message))
  }
  #expect(refused.status == 1 && refused.error.contains(message))
  #expect(refused.requests.count == 1)
}

@Test func theListShowsVersionsAndWhatIsNewer() async throws {
  let newer: [String: Any] = [
    "state": "available", "fingerprint": first, "released_at": "2027-01-02T05:24:00.000000Z",
  ]
  let body = mustJSON(
    200,
    ["images": [image(newer: newer)], "image_server_problem": NSNull(), "removing": [String]()]
      as [String: Any])
  let list = try await run(images) { _, _ in body }
  #expect(list.status == 0)
  #expect(
    list.output == """
      Images for agents

      debian/13
        Version: 2027-01-01 (cccccccccccc)
        Newer version: 2027-01-02
        Agents: claude
        State: Ready

      Next steps
        macus --state-dir STATE mcp client images update

      """)
  #expect(list.requests == ["GET \(path) "])

  for (state, text) in [
    ("none", "No"), ("gone", "The image server does not have this image any more"),
    ("unknown", "Not known"),
  ] {
    let problem = "images.linuxcontainers.org does not answer. Nothing was changed"
    let body = mustJSON(
      200,
      [
        "images": [image(newer: ["state": state], agents: [])], "image_server_problem": problem,
        "removing": ["alpine/3.23"],
      ] as [String: Any])
    let list = try await run(images) { _, _ in body }
    #expect(list.output.contains("  Newer version: \(text)\n  Agents: None\n"))
    #expect(
      list.output.contains(
        "  Removed, but exOS has not confirmed it yet: alpine/3.23. Until then agents may still ask for new containers from it.\n"
      ))
    #expect(list.output.contains(problem) && !list.output.contains("Next steps"))
    let json = try await run(images + ["--json"]) { _, _ in body }
    let object = try jsonObject(Data(json.output.utf8))
    #expect((object["images"] as? [[String: Any]])?.first?["fingerprint"] as? String == second)
  }

  let none = try await run(images) { _, _ in
    mustJSON(200, ["images": [Any](), "removing": ["alpine/3.23"]] as [String: Any])
  }
  #expect(none.output.contains("You have not allowed any."))
  #expect(none.output.contains("exOS has not confirmed it yet: alpine/3.23."))
}

@Test func anImageThatCannotBeReadIsNotLeftOut() async throws {
  let list = try await run(images) { _, _ in
    mustJSON(200, ["images": [["name": "debian/13"]], "removing": [String]()] as [String: Any])
  }
  #expect(list.status == 1 && list.output.isEmpty)
  #expect(list.error.contains("malformed list of images"))
}

private func removed(
  route: String = "exos", confirmed: Any = true, same: [String] = []
) -> Data {
  mustJSON(
    200,
    [
      "removed": "debian/13", "route": route, "confirmed_by_exos": confirmed,
      "same_version": same,
    ] as [String: Any])
}

@Test func anImageIsRemovedWithoutAQuestion() async throws {
  let done = try await run(images + ["remove", "debian/13"]) { _, _ in removed() }
  #expect(done.status == 0)
  #expect(
    done.output == """
      Image removed
        Name: debian/13
        Agents cannot ask for new containers from it. Those that exist stay.

      """)
  #expect(done.requests == ["POST \(path)/remove {\"name\":\"debian/13\"}"])
}

@Test func anImageThatExOSCanStillAllowIsNotCalledRemoved() async throws {
  let waiting = try await run(images + ["remove", "debian/13"]) { _, _ in
    removed(confirmed: false, same: ["debian/trixie"])
  }
  #expect(waiting.status == 0)
  #expect(
    waiting.output == """
      Image not removed everywhere yet
        Name: debian/13
        exOS has not confirmed it yet. Until then agents may still ask for new containers from it.
        Containers that exist stay. Macus keeps trying.

        You also allow the same version as debian/trixie, and that stays.

      Next steps
        macus --state-dir STATE mcp client images

      """)
  let json = try await run(images + ["remove", "debian/13", "--json"]) { _, _ in
    removed(confirmed: false)
  }
  #expect(try jsonObject(Data(json.output.utf8))["confirmed_by_exos"] as? Bool == false)

  // An answer without the fact is not taken for a yes.
  for answer in [removed(confirmed: NSNull()), mustJSON(200, ["removed": "debian/13"])] {
    let unclear = try await run(images + ["remove", "debian/13"]) { _, _ in answer }
    #expect(unclear.status == 1 && unclear.output.isEmpty)
  }
}

@Test func onTheDirectPathNothingIsPromised() async throws {
  let limit =
    "Agents reach Incus directly now, so this limits nothing for them before they use exOS."
  let gone = try await run(images + ["remove", "debian/13"]) { _, _ in
    removed(route: "direct", confirmed: NSNull())
  }
  #expect(gone.output.contains("  Containers that exist stay. \(limit)\n"))
  #expect(!gone.output.contains("cannot") && !gone.output.contains("confirmed"))

  let added = try await run(images + ["add", "debian/13", "--confirm"]) { _, asked in
    asked == path + "/plan"
      ? plan(agents: [], route: "direct") : mustJSON(200, ["images": [image(agents: [])]])
  }
  #expect(added.output.contains(limit) && added.output.contains("\nThe images are ready\n"))
  #expect(!added.output.contains("No agent may") && !added.output.contains("Agents can use"))
}

@Test func theCommandForImagesTakesNothingElse() async throws {
  for arguments in [
    ["add"], ["remove"], ["add", "a", "b"], ["update", "a", "b"], ["debian/13"],
    ["--confirm"], ["remove", "a", "--confirm"], ["--timeout", "5"], ["add", "a", "--none"],
  ] {
    let refused = try await run(images + arguments) { _, _ in nil }
    #expect(refused.status == 2 && refused.output.isEmpty && refused.requests.isEmpty)
  }
  // It is published with the switch to exOS.
  #expect(!MacusCLI.helpText.contains("client images"))
}
