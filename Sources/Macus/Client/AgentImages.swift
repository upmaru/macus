import Foundation

/// `macus mcp client images`: from which images agents may make containers. The server reads the
/// image server, gets each version into Incus and tells exOS. Here the owner sees what would be
/// allowed and for whom, and confirms it.
enum AgentImages: Sendable, Equatable {
  case list
  case add(String)
  /// Nil takes the newest version of each image.
  case update(String?)
  case remove(String)

  /// The server reads the image server and looks into each project.
  private static let planTimeout = 180
  /// It waits up to 15 minutes for the files, and then a moment for exOS.
  private static let confirmTimeout = 1_100
  private static let path = "/control/agent-images"
  fileprivate static let direct =
    "Agents reach Incus directly now, so this limits nothing for them before they use exOS."

  /// Nil if the command has no such form.
  init?(arguments: [String]) {
    switch (arguments.first, arguments.dropFirst().first) {
    case (nil, _): self = .list
    case ("add", let name?) where arguments.count == 2: self = .add(name)
    case ("update", let name) where arguments.count <= 2: self = .update(name)
    case ("remove", let name?) where arguments.count == 2: self = .remove(name)
    default: return nil
    }
  }

  /// Whether there is something to confirm.
  var allowsMore: Bool {
    switch self {
    case .add, .update: true
    case .list, .remove: false
    }
  }

  struct Image {
    let name: String
    let date: String
    let hash: String
    /// The day of the version that it replaces.
    let replaces: String?
    let megabytes: Int?
    let agents: [String]
    /// What is missing before agents can use it, and in which projects.
    let waiting: String?
    let projects: [String]
    /// `available`, `none`, `gone` or `unknown`, and the day of the newer version.
    let newer: (state: String, date: String?)?

    init?(_ object: [String: Any]) {
      guard let name = jsonString(object["name"]),
        let released = jsonString(object["released_at"]),
        let fingerprint = jsonString(object["fingerprint"])
      else { return nil }
      self.name = name
      date = Self.day(released)
      hash = String(fingerprint.prefix(12))
      replaces = jsonString(object["replaces"]).map(Self.day)
      megabytes = (object["size"] as? Int).map { ($0 + 999_999) / 1_000_000 }
      agents = object["agents"] as? [String] ?? []
      waiting = jsonString(object["waiting_for"])
      projects = object["projects"] as? [String] ?? []
      newer = (object["newer"] as? [String: Any]).flatMap { newer in
        jsonString(newer["state"]).map { ($0, jsonString(newer["released_at"]).map(Self.day)) }
      }
    }

    private static func day(_ time: String) -> String { String(time.prefix(10)) }
  }

  /// What the owner is asked.
  struct Plan {
    /// Nil if there is nothing to do.
    let id: String?
    let images: [Image]
    let names: [String]
    let agents: [String]
    /// Images that the server does not have any more.
    let gone: [String]
    let route: AgentRoute
  }

  /// What became of an image that the owner took away.
  struct Removed {
    let name: String
    /// Nil while agents reach Incus directly, because exOS decides nothing for them then.
    let confirmed: Bool?
    /// The allowed images with the same version.
    let same: [String]
  }

  func run(
    confirmed: Bool, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) async throws {
    switch self {
    case .list:
      let control = ControlClient(stateDirectory: directory, timeout: Self.planTimeout)
      let response = try await control.request("GET", Self.path)
      let images = try Self.images(response)
      guard let removing = response["removing"] as? [String] else { throw Self.malformed }
      if json {
        streams.writeOutput(try jsonText(response))
      } else {
        presentation.images(
          images, removing: removing, problem: jsonString(response["image_server_problem"]),
          directory: directory)
      }
    case .remove(let name):
      let response = try await Self.send(
        "/remove", ["name": name], timeout: 30, directory: directory,
        unknown: "whether your agents can still use \(name)")
      let removed = try Self.removed(name, response)
      if json {
        streams.writeOutput(try jsonText(response))
      } else {
        presentation.removedImage(removed, directory: directory)
      }
    case .add, .update:
      try await allow(
        confirmed: confirmed, directory: directory, json: json, streams: streams,
        presentation: presentation)
    }
  }

  private func allow(
    confirmed: Bool, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) async throws {
    let plan = try await plan(directory)
    guard let id = plan.id else {
      if json {
        streams.writeOutput(
          try jsonText(["changed": false, "images": [Any](), "gone": plan.gone]))
      } else {
        presentation.nothingNewer(plan)
      }
      return
    }

    if !confirmed {
      guard !json, streams.stdinIsTTY, streams.stdoutIsTTY else {
        throw RuntimeError(
          .invalidRequest,
          "\(plan.summary) Nothing was changed. To do it, run \(command(directory, "--confirm"))")
      }
      presentation.question(plan)
      guard let answer = streams.readAnswer()?.trimmingCharacters(in: .whitespaces).lowercased(),
        ["y", "yes"].contains(answer)
      else {
        presentation.text("  Nothing was changed.\n")
        return
      }
    } else if !json {
      presentation.allowing(plan)
    }

    if !json { presentation.text("\n  Incus gets the images now. This can take some minutes.\n") }
    let response = try await Self.send(
      "", ["plan": id, "confirm": true], timeout: Self.confirmTimeout, directory: directory,
      unknown: "whether your agents have the new versions")
    let images = try Self.images(response)
    if json {
      streams.writeOutput(
        try jsonText(
          ["changed": true, "gone": plan.gone].merging(response) { first, _ in first }))
    } else {
      presentation.allowed(images, plan: plan, directory: directory)
    }
  }

  private func plan(_ directory: URL) async throws -> Plan {
    let body: [String: Any] =
      switch self {
      case .add(let name): ["add": name]
      case .update(let name): ["update": name ?? NSNull()]
      case .list, .remove: [:]
      }
    let control = ControlClient(stateDirectory: directory, timeout: Self.planTimeout)
    let response = try await control.request("POST", Self.path + "/plan", body: body)
    guard let names = response["names"] as? [String], let agents = response["agents"] as? [String],
      let gone = response["gone"] as? [String],
      let route = jsonString(response["route"]).flatMap(AgentRoute.init)
    else { throw Self.malformed }
    return Plan(
      id: jsonString(response["plan"]), images: try Self.images(response), names: names,
      agents: agents, gone: gone, route: route)
  }

  /// A request that changes something. Without an answer it can have been done.
  private static func send(
    _ path: String, _ body: [String: Any], timeout: Int, directory: URL, unknown: String
  ) async throws -> [String: Any] {
    let control = ControlClient(stateDirectory: directory, timeout: timeout)
    do {
      return try await control.request("POST", Self.path + path, body: body)
    } catch let error as RuntimeError
      where error.code == .timeout || error.message == control.notRunning.message
    {
      throw RuntimeError(
        error.code,
        "The Macus server did not answer, so it is not known \(unknown). See it with \(AgentImages.list.command(directory))"
      )
    }
  }

  private static func images(_ response: [String: Any]) throws -> [Image] {
    guard let objects = response["images"] as? [[String: Any]] else { throw malformed }
    let images = objects.compactMap(Image.init)
    guard images.count == objects.count else { throw malformed }
    return images
  }

  private static func removed(_ name: String, _ response: [String: Any]) throws -> Removed {
    guard let route = jsonString(response["route"]).flatMap(AgentRoute.init),
      let same = response["same_version"] as? [String]
    else { throw malformed }
    let confirmed = jsonBool(response["confirmed_by_exos"])
    if route == .exos, confirmed == nil { throw malformed }
    return Removed(name: name, confirmed: route == .exos ? confirmed : nil, same: same)
  }

  private static var malformed: RuntimeError {
    RuntimeError(.io, "The Macus server returned a malformed list of images")
  }

  func command(_ directory: URL, _ flags: String...) -> String {
    let arguments =
      switch self {
      case .list: [String]()
      case .add(let name): ["add", name]
      case .update(let name): ["update"] + (name.map { [$0] } ?? [])
      case .remove(let name): ["remove", name]
      }
    return shellCommand(
      ["macus", "--state-dir", directory.standardizedFileURL.path, "mcp", "client", "images"]
        + arguments + flags)
  }
}

extension AgentImages.Plan {
  fileprivate var lines: [String] {
    let new = images.map { image in
      var line = "\(image.name), version of \(image.date) (\(image.hash))"
      if let day = image.replaces { line += ", instead of the one of \(day)" }
      if let size = image.megabytes { line += ", \(size) MB to download" }
      return line
    }
    // Nothing newer, but agents that do not have them yet.
    let others = names.filter { name in !images.contains { $0.name == name } }
    return new + (agents.isEmpty ? [] : others.map { "\($0), the version that you have" })
  }

  fileprivate var who: String {
    if route == .direct { return AgentImages.direct }
    return agents.isEmpty
      ? "No agent may ask for changes yet. Those that you allow it later can use them."
      : "For these agents, which may ask for changes: \(agents.joined(separator: ", "))."
  }

  fileprivate var summary: String {
    terminalSafe(
      "Agents could then ask for containers from these images: \(lines.joined(separator: "; ")). \(who)"
    )
  }
}

extension HumanPresentation {
  fileprivate func images(
    _ images: [AgentImages.Image], removing: [String], problem: String?, directory: URL
  ) {
    heading("Images for agents")
    if images.isEmpty {
      text("  You have not allowed any.\n")
      self.removing(removing)
      next([AgentImages.add("debian/13").command(directory)])
      return
    }
    for image in images {
      heading("\n" + terminalSafe(image.name))
      field("Version", "\(image.date) (\(image.hash))")
      let newer: String =
        switch image.newer?.state {
        case "available": image.newer?.date ?? "Yes"
        case "none": "No"
        case "gone": "The image server does not have this image any more"
        default: "Not known"
        }
      field("Newer version", newer)
      field("Agents", image.agents.isEmpty ? "None" : image.agents.joined(separator: ", "))
      field("State", state(image))
    }
    self.removing(removing)
    if let problem { text("\n  \(terminalSafe(problem))\n") }
    if images.contains(where: { $0.newer?.state == "available" }) {
      next([AgentImages.update(nil).command(directory)])
    }
  }

  private func state(_ image: AgentImages.Image) -> String {
    switch image.waiting {
    case nil: "Ready"
    case "baseline": "Waiting for exOS to allow this version"
    case "projects": "Missing in these projects: \(image.projects.joined(separator: ", "))"
    case "grants": "Waiting for exOS to let your agents use this version"
    default: "Waiting"
    }
  }

  fileprivate func question(_ plan: AgentImages.Plan) {
    allowing(plan)
    text("\n  Allow this? [y/N] ")
  }

  fileprivate func allowing(_ plan: AgentImages.Plan) {
    heading("Images that agents could ask for")
    for line in plan.lines { text("  \(terminalSafe(line))\n") }
    text("\n  \(terminalSafe(plan.who))\n")
    gone(plan.gone)
  }

  fileprivate func allowed(
    _ images: [AgentImages.Image], plan: AgentImages.Plan, directory: URL
  ) {
    let ready = images.allSatisfy { $0.waiting == nil }
    let direct = plan.route == .direct
    heading(
      !ready
        ? "\nNot all of this is ready yet"
        : direct ? "\nThe images are ready" : "\nAgents can use these images now")
    for image in images { field(image.name, "\(image.date) (\(image.hash)). \(state(image))") }
    self.gone(plan.gone)
    if !ready {
      text(
        "\n  Macus goes on by itself.\(direct ? "" : " Until then your agents keep what they had.")\n"
      )
      next([AgentImages.list.command(directory)])
    }
  }

  fileprivate func nothingNewer(_ plan: AgentImages.Plan) {
    heading("There is no newer version")
    text("  Nothing was changed.\n")
    gone(plan.gone)
  }

  private func gone(_ names: [String]) {
    if names.isEmpty { return }
    text(
      "\n  The image server does not have these any more, so they stay as they are: \(terminalSafe(names.joined(separator: ", "))).\n"
    )
  }

  fileprivate func removedImage(_ image: AgentImages.Removed, directory: URL) {
    heading(image.confirmed == false ? "Image not removed everywhere yet" : "Image removed")
    field("Name", image.name)
    switch image.confirmed {
    case true?: text("  Agents cannot ask for new containers from it. Those that exist stay.\n")
    case false?:
      text(
        "  exOS has not confirmed it yet. Until then agents may still ask for new containers from it.\n  Containers that exist stay. Macus keeps trying.\n"
      )
    case nil: text("  Containers that exist stay. \(AgentImages.direct)\n")
    }
    if !image.same.isEmpty {
      text(
        "\n  You also allow the same version as \(terminalSafe(image.same.joined(separator: ", "))), and that stays.\n"
      )
    }
    if image.confirmed == false { next([AgentImages.list.command(directory)]) }
  }

  private func removing(_ names: [String]) {
    if names.isEmpty { return }
    text(
      "\n  Removed, but exOS has not confirmed it yet: \(terminalSafe(names.joined(separator: ", "))). Until then agents may still ask for new containers from it.\n"
    )
  }
}
