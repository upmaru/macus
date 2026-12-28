import Foundation

/// `macus mcp client route`: the path on which all agents reach instances, directly or through
/// exOS. The server decides whether they can use exOS yet, and ends running requests before it
/// changes the path.
enum AgentRoute: String, Sendable {
  case exos, direct

  struct Status {
    let route: AgentRoute
    /// The path that a change under way brings once running requests have ended.
    let changingTo: AgentRoute?
    /// What agents still need before they can use exOS, in the server's words.
    let missing: [(code: String, message: String)]
    fileprivate let object: [String: Any]
  }

  struct Change {
    /// False if agents used this path already.
    let changed: Bool
    /// True if a switch that still waited was stopped instead.
    let cancelled: Bool
    /// The requests that did not end by themselves.
    let ended: Int
    fileprivate let object: [String: Any]
  }

  /// The server waits for running requests before it answers.
  private static let timeout = 90

  static func status(_ control: ControlClient) async throws -> Status {
    let response = try await control.request("GET", "/control/agent-route")
    guard let route = jsonString(response["route"]).flatMap(AgentRoute.init),
      let records = response["missing"] as? [[String: Any]]
    else { throw malformed }
    let missing = try records.map { record in
      guard let code = jsonString(record["code"]), let message = jsonString(record["message"])
      else { throw malformed }
      return (code, message)
    }
    var changingTo: AgentRoute?
    if let name = jsonString(response["changing_to"]) {
      guard let route = AgentRoute(rawValue: name) else { throw malformed }
      changingTo = route
    }
    return Status(route: route, changingTo: changingTo, missing: missing, object: response)
  }

  /// Without `confirmed` the server changes nothing, also if the path is another one by then.
  func change(
    confirmed: Bool, directory: URL, transport: any LocalHTTPTransport = UnixHTTPClient()
  ) async throws -> Change {
    let control = ControlClient(
      stateDirectory: directory, transport: transport, timeout: Self.timeout)
    let response: [String: Any]
    do {
      response = try await control.request(
        "POST", "/control/agent-route", body: ["route": rawValue, "confirm": confirmed])
    } catch let error as RuntimeError
      where error.code == .timeout || error.message == control.notRunning.message
    {
      // The server can have changed the path before its answer was lost.
      throw RuntimeError(
        error.code,
        "The Macus server did not answer, so it is not known which path agents use now. See it with \(Self.command(directory))"
      )
    }
    guard let changed = jsonBool(response["changed"]),
      let cancelled = jsonBool(response["cancelled"]), let ended = response["ended"] as? Int
    else { throw Self.malformed }
    return Change(changed: changed, cancelled: cancelled, ended: ended, object: response)
  }

  static func command(_ directory: URL, _ arguments: String...) -> String {
    shellCommand(
      ["macus", "--state-dir", directory.standardizedFileURL.path, "mcp", "client", "route"]
        + arguments)
  }

  private static var malformed: RuntimeError {
    RuntimeError(.io, "The Macus server returned a malformed path of agents")
  }

  /// What the owner confirms.
  private var consequence: String {
    switch self {
    case .exos:
      "Every agent will use exOS and can then only look at instances in the projects for agents. Changes will need your agreement again for each agent."
    case .direct:
      "No agent will reach an instance until you connect it again."
    }
  }

  static func run(
    to route: AgentRoute?, confirmed: Bool, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) async throws {
    let status = try await status(ControlClient(stateDirectory: directory))
    guard let route else {
      if json {
        streams.writeOutput(try jsonText(status.object))
      } else {
        presentation.agentRoute(status, directory: directory)
      }
      return
    }

    if status.changingTo == .exos, route == .direct, !confirmed {
      throw RuntimeError(
        .invalidRequest,
        "A switch to exOS is under way. Nothing was changed. To cancel it and keep agents on the direct path, run \(command(directory, route.rawValue, "--confirm"))"
      )
    }
    // While a change is under way the server only lets the owner cancel a switch.
    if status.route != route, status.changingTo == nil {
      guard route == .direct || status.missing.isEmpty else {
        throw RuntimeError(
          .conflict,
          "Agents cannot use exOS yet, and nothing was changed. "
            + status.missing.map(\.message).joined(separator: " "))
      }
      guard confirmed else {
        throw RuntimeError(
          .invalidRequest,
          "\(route.consequence) Running requests of agents get about half a minute to finish and are then ended. Nothing was changed. To do it, run \(command(directory, route.rawValue, "--confirm"))"
        )
      }
    }
    // The server says so itself if nothing is left to do.
    let change = try await route.change(confirmed: confirmed, directory: directory)
    if json {
      streams.writeOutput(try jsonText(change.object))
    } else {
      presentation.changedRoute(route, change, confirmed: confirmed, directory: directory)
    }
  }
}

extension HumanPresentation {
  fileprivate func agentRoute(_ status: AgentRoute.Status, directory: URL) {
    heading("How agents reach instances")
    field("Path", status.route == .exos ? "Through exOS" : "Directly")
    if let route = status.changingTo {
      text(
        "\n  Agents are changing \(route == .exos ? "to exOS" : "to the direct path") now. Macus is waiting for their running requests.\n"
      )
      if route == .exos {
        text("  To cancel it, run \(AgentRoute.command(directory, "direct", "--confirm"))\n")
      }
      return
    }
    guard status.route == .direct, !status.missing.isEmpty else { return }
    text("\n  Agents cannot use exOS yet:\n")
    for (_, message) in status.missing { text("  - \(terminalSafe(message))\n") }
  }

  fileprivate func changedRoute(
    _ route: AgentRoute, _ change: AgentRoute.Change, confirmed: Bool, directory: URL
  ) {
    if change.cancelled {
      heading("The switch to exOS was cancelled")
      text("  Agents stay on the direct path and keep their access.\n")
      endedRequests(change)
      return
    }
    guard change.changed else {
      heading(
        route == .exos ? "Agents already use exOS" : "Agents already reach instances directly")
      // The server cannot tell whether another command was still checking what a switch needs.
      text(
        route == .direct && confirmed
          ? "  A switch to exOS that had not finished will not go on.\n"
          : "  Nothing was changed.\n")
      return
    }
    switch route {
    case .exos:
      heading("Agents now use exOS")
      text(
        "  Every agent can only look at instances in the projects for agents. Changes need your\n  agreement again for each agent.\n"
      )
    case .direct:
      heading("Agents no longer use exOS")
      text("  No agent reaches an instance until you connect it again.\n")
    }
    endedRequests(change)
    next([
      shellCommand([
        "macus", "--state-dir", directory.standardizedFileURL.path, "mcp", "client", "list",
      ])
    ])
  }

  private func endedRequests(_ change: AgentRoute.Change) {
    if change.ended > 0 {
      text(
        "\n  Requests that were still running and were ended: \(change.ended). What they did may have taken effect.\n"
      )
    }
  }
}
