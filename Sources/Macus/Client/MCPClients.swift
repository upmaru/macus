import Darwin
import Foundation

/// An agent client as the server records it, with the state of its token. Never the secret.
struct MCPClient: Sendable, Equatable {
  let name: String
  let allowChanges: Bool
  let scopes: [String]
  let tokenID: String
  let tokenState: String
  let createdAt: String
  let expiresAt: String?
  let lastUsedAt: String?
  let route: Route
  /// Changes were allowed for this token, but not on the route that agents use now.
  let agreementNeeded: Bool

  var routeChanged: Bool {
    if case .exos(let access) = route { access.routeChanged } else { false }
  }

  /// How the agent reaches instances now.
  enum Route: Sendable, Equatable {
    /// Macus's own path, the only one before a switch to exOS.
    case direct
    case exos(ExOSAccess)
    /// The token is from before a rollback and reaches none.
    case ended

    var name: String {
      switch self {
      case .direct: "direct"
      case .exos: "exos"
      case .ended: "none"
      }
    }
  }

  struct ExOSAccess: Sendable, Equatable {
    /// Those that the owner gave to this agent. It has access only where `access` says `working`.
    let projects: [String]
    let access: [ProjectAccess]
    /// exOS has not confirmed yet that an earlier access of this agent ended.
    let withdrawalOutstanding: Bool
    let answers: Bool
    /// A second route change invalidated the retry. No answer applies to the final route.
    let routeChanged: Bool
    /// A local prerequisite can stop requests even when exOS confirms the grants.
    let blocked: Block?

    enum Block: String, Sendable {
      case readerKey = "reader_key_missing"
      case unavailable = "access_unavailable"
    }

    init?(_ record: [String: Any], allowChanges: Bool, active: Bool) {
      guard let projects = record["projects"] as? [String],
        let outstanding = jsonBool(record["withdrawal_outstanding"]),
        let answers = jsonBool(record["exos_answers"])
      else { return nil }
      self.projects = projects
      withdrawalOutstanding = outstanding
      routeChanged = jsonBool(record["route_changed"]) ?? false
      self.answers = answers && !routeChanged
      if let value = record["access_blocked"] {
        guard let reason = jsonString(value) else { return nil }
        blocked = Block(rawValue: reason) ?? .unavailable
      } else {
        blocked = nil
      }
      // A server without the field does not say what works. A token that is over has no access.
      guard let listed = record["project_access"] else {
        access = (active ? projects : []).map {
          ProjectAccess(project: $0, look: .unknown, create: allowChanges ? .unknown : nil)
        }
        return
      }
      let access = (listed as? [[String: Any]])?.map(ProjectAccess.init)
      guard let access, !access.contains(nil) else { return nil }
      let rows = access.compactMap { $0 }
      if routeChanged {
        self.access = rows.map { $0.replacingWorking(with: .unknown) }
      } else {
        self.access = blocked == nil ? rows : rows.map { $0.replacingWorking(with: .blocked) }
      }
    }
  }

  struct ProjectAccess: Sendable, Equatable {
    let project: String
    let look: Reach
    /// Nil unless changes are allowed.
    let create: Reach?

    init(project: String, look: Reach, create: Reach?) {
      self.project = project
      self.look = look
      self.create = create
    }

    init?(_ record: [String: Any]) {
      guard let project = jsonString(record["project"]), let look = jsonString(record["look"])
      else { return nil }
      let create = jsonString(record["create"])
      self.init(project: project, look: Reach(look), create: create.map(Reach.init))
    }

    /// A contradictory row must not turn into a promise in the JSON output either.
    func replacingWorking(with state: Reach) -> Self {
      Self(
        project: project, look: look == .working ? state : look,
        create: create == .working ? state : create)
    }

    var jsonObject: [String: Any] {
      ["project": project, "look": look.rawValue, "create": create?.rawValue ?? NSNull()]
    }
  }

  /// What exOS lets an agent do in one project, as the server found out.
  enum Reach: String, Sendable {
    case working, waiting, refused, unknown, blocked

    /// A state that this version does not know is no promise.
    init(_ name: String) { self = Reach(rawValue: name) ?? .unknown }
  }

  init?(_ record: [String: Any]?) {
    guard let record, let name = jsonString(record["name"]),
      let allowChanges = jsonBool(record["allow_changes"]),
      let scopes = record["scopes"] as? [String], let tokenID = jsonString(record["token_id"]),
      let tokenState = jsonString(record["token_state"]),
      let createdAt = jsonString(record["created_at"])
    else { return nil }
    self.name = name
    self.allowChanges = allowChanges
    self.scopes = scopes
    self.tokenID = tokenID
    self.tokenState = tokenState
    self.createdAt = createdAt
    expiresAt = jsonString(record["expires_at"])
    lastUsedAt = jsonString(record["last_used_at"])
    agreementNeeded = jsonBool(record["agreement_needed"]) ?? false
    // A server without the field knows only the direct path.
    switch jsonString(record["workload_route"]) ?? "direct" {
    case "direct": route = .direct
    case "none": route = .ended
    case "exos":
      guard
        let access = ExOSAccess(
          record, allowChanges: allowChanges, active: tokenState == "active")
      else { return nil }
      route = .exos(access)
    default: return nil
    }
  }

  var jsonObject: [String: Any] {
    var object: [String: Any] = [
      "name": name, "allow_changes": allowChanges, "scopes": scopes, "token_id": tokenID,
      "token_state": tokenState, "created_at": createdAt, "expires_at": expiresAt ?? NSNull(),
      "last_used_at": lastUsedAt ?? NSNull(), "workload_route": route.name,
      "agreement_needed": agreementNeeded,
    ]
    if case .exos(let access) = route {
      object["projects"] = access.projects
      object["project_access"] = access.access.map(\.jsonObject)
      object["withdrawal_outstanding"] = access.withdrawalOutstanding
      object["exos_answers"] = access.answers
      if access.routeChanged { object["route_changed"] = true }
      if let blocked = access.blocked { object["access_blocked"] = blocked.rawValue }
    }
    return object
  }
}

/// The Incus projects that agents may use through exOS, and what became of closed ones.
struct AgentProjects: Sendable, Equatable {
  let open: [String]
  /// Those of `open` that Macus made for a repository or a folder. Naming projects leaves them.
  let madeByMacus: [String]
  /// Closed by the command, and confirmed by everyone who has to.
  let closed: [String]
  let closing: [Closing]
  /// The named projects that are not ready for agents. Only the answer to a change has them.
  let checks: [Check]

  /// What a project lacks before agents can create containers in it.
  struct Check: Sendable, Equatable {
    struct Problem: Sendable, Equatable {
      let code: String
      let message: String
    }

    let project: String
    /// Nil if Incus gave the server no answer, so nobody knows whether anything is wrong.
    let problems: [Problem]?
    /// What the owner can run to add what is missing.
    let commands: [String]

    init?(_ record: [String: Any]) {
      guard let project = jsonString(record["project"]),
        let commands = record["commands"] as? [String],
        let problems = record["problems"] as? [[String: Any]]
      else { return nil }
      self.project = project
      self.commands = commands
      switch jsonString(record["state"]) {
      case "unknown": self.problems = nil
      case "not_ready":
        let known = problems.compactMap { problem -> Problem? in
          guard let code = jsonString(problem["code"]), let text = jsonString(problem["message"])
          else { return nil }
          return Problem(code: code, message: text)
        }
        guard !known.isEmpty, known.count == problems.count else { return nil }
        self.problems = known
      default: return nil
      }
    }

    var jsonObject: [String: Any] {
      [
        "project": project, "state": problems == nil ? "unknown" : "not_ready",
        "problems": (problems ?? []).map { ["code": $0.code, "message": $0.message] },
        "commands": commands,
      ]
    }
  }

  /// A project that the owner closed and that somebody has not confirmed yet.
  struct Closing: Sendable, Equatable {
    enum Side: String, Sendable { case incus, exos }

    let project: String
    let waitingFor: [Side]

    init?(_ record: [String: Any]) {
      guard let project = jsonString(record["project"]),
        let names = record["waiting_for"] as? [String], !names.isEmpty
      else { return nil }
      let sides = names.compactMap(Side.init)
      guard sides.count == names.count else { return nil }
      self.project = project
      waitingFor = sides
    }

    var jsonObject: [String: Any] {
      ["project": project, "waiting_for": waitingFor.map(\.rawValue)]
    }

    /// Nil for an answer that is not understood. A server without the field closes nothing later.
    static func list(_ value: Any?) -> [Closing]? {
      guard let value else { return [] }
      guard let records = value as? [[String: Any]] else { return nil }
      let closing = records.compactMap(Closing.init)
      return closing.count == records.count ? closing : nil
    }
  }

  init?(_ response: [String: Any]) {
    guard let open = response["projects"] as? [String],
      let made = (response["made_by_macus"] ?? [String]()) as? [String],
      let closed = (response["closed"] ?? [String]()) as? [String],
      let closing = Closing.list(response["closing"]),
      let records = (response["checks"] ?? [[String: Any]]()) as? [[String: Any]]
    else { return nil }
    checks = records.compactMap(Check.init)
    guard checks.count == records.count else { return nil }
    self.open = open
    madeByMacus = made
    self.closed = closed
    self.closing = closing
  }
}

/// One project that the owner closed, as it was when they closed it.
struct ClosedAgentProject: Sendable, Equatable {
  let name: String
  /// The agents that had it.
  let agents: [String]
  /// Macus was still opening it, and now takes what it made out of Incus.
  let cancelled: Bool
  let closing: [AgentProjects.Closing]
  /// Without exOS, agents reach every project, closed or not.
  let usesExOS: Bool
}

/// `macus mcp client`: the owner's agents and their token files, `<state-dir>/clients/NAME.token`.
///
/// The server issues the tokens, chooses their scopes and keeps the records; this type writes the
/// files. A new token replaces an old one in this order, so that a failure at any point leaves a
/// file that works and no valid token without a record:
///
/// 1. The server issues the new token together with its record. The old token stays valid.
/// 2. The new token replaces the file in one step.
/// 3. The server revokes every other token of the client.
///
/// If this process ends in between, both tokens are valid and recorded, and the next `add` or
/// `remove` of that client revokes them.
struct MCPClients: Sendable {
  let stateDirectory: URL
  private let control: ControlClient

  init(stateDirectory: URL, transport: any LocalHTTPTransport = UnixHTTPClient()) {
    self.stateDirectory = stateDirectory.standardizedFileURL
    control = ControlClient(stateDirectory: self.stateDirectory, transport: transport)
  }

  private var directory: URL { Self.directory(stateDirectory) }

  private static func directory(_ stateDirectory: URL) -> URL {
    stateDirectory.appendingPathComponent("clients", isDirectory: true)
  }

  func tokenFile(_ name: String) -> URL { directory.appendingPathComponent("\(name).token") }

  /// 1-63 lowercase letters, digits, '_' or '-', starting with a letter or digit: the name is
  /// also a file name, and the file system ignores case. The server applies the same rule.
  static func isName(_ name: String) -> Bool {
    name.wholeMatch(of: /[a-z0-9][a-z0-9_\-]{0,62}/) != nil
  }

  /// The client that `path` is the token file of, or nil for any other file.
  static func name(ofTokenFile path: String, stateDirectory: URL) -> String? {
    let file = URL(fileURLWithPath: path)
    let name = file.deletingPathExtension().lastPathComponent
    guard file.pathExtension == "token", isName(name),
      file.deletingLastPathComponent().resolvingSymlinksInPath().path
        == directory(stateDirectory).resolvingSymlinksInPath().path
    else { return nil }
    return name
  }

  // MARK: Commands

  /// Issues a token with the access asked for, whatever the client had before, and puts it in
  /// the client's file. Returns the access that the client has once its earlier token is
  /// revoked. `replaced` says whether it had one.
  func add(name: String, allowChanges: Bool, expiresAt: Date?) async throws -> (
    client: MCPClient, replaced: Bool
  ) {
    try prepareDirectory()
    return try await withLock {
      let staged = directory.appendingPathComponent(
        ".\(name).\(GatewayDocument.randomHex(bytes: 8)).tmp")
      // Nothing is issued when the file cannot be written.
      try GatewayDocument.writeExclusive(Data(), to: staged)
      defer { unlink(staged.path) }
      var body: [String: Any] = ["name": name, "allow_changes": allowChanges]
      if let expiresAt { body["expires_at"] = GatewayDocument.timestamp(expiresAt) }
      let response = try await control.request("POST", "/control/agent-clients", body: body)
      guard let token = jsonString(response["token"]),
        let client = MCPClient(response["client"] as? [String: Any])
      else { throw malformed }

      do {
        unlink(staged.path)
        try GatewayDocument.writeExclusive(Data((token + "\n").utf8), to: staged)
        guard rename(staged.path, tokenFile(name).path) == 0 else {
          throw RuntimeError(.io, "Cannot replace \(tokenFile(name).path)")
        }
      } catch {
        // The old token and its file stay as they were.
        do {
          _ = try await removeRecords(name, tokenID: client.tokenID)
        } catch let withdrawal as RuntimeError {
          throw RuntimeError(
            withdrawal.code,
            "\(sentence(error)) The new token, which no file holds, could not be revoked. \(sentence(withdrawal)) Run \(command("remove", name)) or add the client again"
          )
        }
        throw error
      }

      let completed: [String: Any]
      do {
        // A crash must not bring back the old file once its token is revoked.
        try GatewayDocument.syncDirectory(directory)
        completed = try await control.request(
          "POST", "/control/agent-clients/\(name)/complete", body: ["token_id": client.tokenID])
      } catch let error as RuntimeError {
        throw RuntimeError(
          error.code,
          "The new token is in \(tokenFile(name).path), but an earlier token of \(name) may still be valid. \(sentence(error)) Add the client again to revoke it"
        )
      }
      let replaced = (completed["replaced"] as? [Any])?.isEmpty == false
      // An earlier server says there only what it recorded, and no access.
      guard let record = completed["client"] as? [String: Any], record["workload_route"] != nil
      else { return (client, replaced) }
      guard let current = MCPClient(record), current.tokenID == client.tokenID
      else { throw malformed }
      return (current, replaced)
    }
  }

  /// Every client, and whether its file holds the listed token. A client has more than one entry
  /// only when a new token could not be completed. `route` is the path of all agents, which is
  /// there without a client too. It is nil if the server does not say, and then unknown.
  func list() async throws -> (
    clients: [(client: MCPClient, inFile: Bool)], closing: [AgentProjects.Closing],
    route: AgentRoute?
  ) {
    let response = try await control.request("GET", "/control/agent-clients")
    guard let records = response["clients"] as? [[String: Any]],
      let closing = AgentProjects.Closing.list(response["closing"])
    else { throw malformed }
    let route = jsonString(response["workload_route"]).flatMap(AgentRoute.init)
    guard route != nil || response["workload_route"] == nil else { throw malformed }
    let clients = try records.map { record in
      guard let client = MCPClient(record), Self.isName(client.name) else { throw malformed }
      return (
        client: client,
        inFile: BearerTokenStore.readLocalToken(tokenFile(client.name))?.id == client.tokenID
      )
    }
    return (clients, closing, route)
  }

  /// Revokes the client's tokens, then deletes its file. Finishes an earlier removal that
  /// stopped before the file was deleted.
  func remove(name: String) async throws {
    try prepareDirectory()
    try await withLock {
      do {
        _ = try await removeRecords(name)
      } catch let error as RuntimeError where error.code == .notFound {
        guard unlink(tokenFile(name).path) == 0 else { throw error }
        return
      }
      guard unlink(tokenFile(name).path) == 0 || errno == ENOENT else {
        throw RuntimeError(
          .io, "The token of \(name) is revoked, but \(tokenFile(name).path) cannot be deleted")
      }
    }
  }

  /// The projects for agents. With `naming` those are the only ones that the owner made, and every
  /// other one of theirs is closed, so an empty list closes all of them. The server leaves those
  /// that Macus made, and waits up to 10 seconds for Incus and exOS to confirm the change.
  func projects(naming projects: [String]?) async throws -> AgentProjects {
    let response =
      if let projects {
        try await control.request(
          "POST", "/control/agent-projects", body: ["projects": projects])
      } else {
        try await control.request("GET", "/control/agent-projects")
      }
    guard let result = AgentProjects(response) else { throw malformed }
    return result
  }

  /// Closes the project `name` and no other, made by Macus or by the owner. The server refuses if
  /// it is not the project that was read here any more.
  func closeProject(_ name: String) async throws -> ClosedAgentProject {
    let found: [String: Any]
    do {
      found = try await control.request("GET", "/control/agent-projects/\(name)")
    } catch let error as RuntimeError where error.code == .notFound {
      throw RuntimeError(.notFound, "No project for agents is named \(name). Nothing was changed")
    }
    guard let project = found["project"] as? [String: Any],
      jsonString(project["name"]) == name, let number = jsonInt(project["number"]),
      let revision = jsonInt(project["revision"]), let agents = project["agents"] as? [String]
    else { throw malformed }
    let done: [String: Any]
    do {
      done = try await control.request(
        "POST", "/control/agent-projects/\(number)/close", body: ["revision": revision])
    } catch let error as RuntimeError
      where ![.conflict, .notFound, .invalidRequest].contains(error.code)
    {
      // The request may have arrived.
      throw unknownOutcome(of: name, error.code)
    }
    guard jsonString(done["project"]) == name,
      let cancelled = jsonBool(done["cancelled"]),
      let closing = AgentProjects.Closing.list(done["closing"]),
      let route = jsonString(done["workload_route"]).flatMap(AgentRoute.init)
    else { throw unknownOutcome(of: name, .io) }
    return ClosedAgentProject(
      name: name, agents: agents, cancelled: cancelled, closing: closing,
      usesExOS: route == .exos)
  }

  private func unknownOutcome(of name: String, _ code: RuntimeError.Code) -> RuntimeError {
    RuntimeError(
      code,
      "The Macus server gave no clear answer, and it is not known whether \(name) was closed. To find out, run the command again: it says so if \(name) is not open any more"
    )
  }

  /// A name of a project as the server takes it. It is also a part of the path of a request.
  static func isProjectName(_ name: String) -> Bool {
    name.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9._\-]{0,254}/) != nil
  }

  private func removeRecords(_ name: String, tokenID: String? = nil) async throws {
    do {
      _ = try await control.request(
        "POST", "/control/agent-clients/\(name)/remove", body: tokenID.map { ["token_id": $0] })
    } catch let error as RuntimeError where error.code == .notFound {
      throw RuntimeError(.notFound, "No agent client is named \(name)")
    }
  }

  // MARK: The agent's command

  /// The bridge's command line for the client. Names the state directory unless it is the
  /// default, because the agent doesn't pass on the owner's environment.
  func bridge(_ name: String) -> [String] {
    var arguments = ["macus", "mcp"]
    let standard = try? MacusCLI.stateDirectory(flag: nil, environment: [:])
    if stateDirectory.path != standard?.standardizedFileURL.path {
      arguments += ["--state-dir", stateDirectory.path]
    }
    return arguments + ["--token-file", tokenFile(name).path]
  }

  /// What the owner runs to connect the agent: its own command for a known one, else the bridge.
  func setupCommand(_ name: String) -> String {
    let add: [String] =
      switch name {
      // Without a scope, Claude Code adds a server only for the current project folder.
      case "claude": ["claude", "mcp", "add", "--scope", "user", "macus", "--"]
      case "codex": ["codex", "mcp", "add", "macus", "--"]
      default: []
      }
    return shellCommand(add + bridge(name))
  }

  private func command(_ verb: String, _ arguments: String...) -> String {
    shellCommand(["macus", "--state-dir", stateDirectory.path, "mcp", "client", verb] + arguments)
  }

  /// What the owner runs to give the client the access that the route took from it.
  func reconnectCommand(_ client: MCPClient) -> String? {
    if client.agreementNeeded { return command("add", client.name, "--allow-changes") }
    return client.route == .ended ? command("add", client.name) : nil
  }

  /// The command that issues a new token for the client. It names no access, which the owner
  /// chooses each time.
  static func renewal(_ name: String, stateDirectory: URL) -> String {
    MCPClients(stateDirectory: stateDirectory).command("add", name)
  }

  // MARK: Files

  private var malformed: RuntimeError {
    RuntimeError(.io, "The Macus server returned a malformed agent client")
  }

  private func sentence(_ error: any Error) -> String {
    let message = (error as? RuntimeError)?.message ?? "Cannot write the token file"
    return message.hasSuffix(".") ? message : message + "."
  }

  /// `<state-dir>/clients`, 0700 and this user's. The state directory must exist.
  private func prepareDirectory() throws {
    guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
      if errno == ENOENT { throw control.notRunning }
      throw RuntimeError(.io, "Cannot create \(directory.path)")
    }
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == getuid(), info.st_mode & 0o777 == 0o700
    else {
      throw RuntimeError(
        .invalidConfiguration, "\(directory.path) must be a 0700 directory owned by this user")
    }
  }

  /// Two commands for the same client would each revoke the other's token.
  private func withLock<T>(_ body: () async throws -> T) async throws -> T {
    let descriptor = open(
      directory.appendingPathComponent(".lock").path,
      O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw RuntimeError(.io, "Cannot lock \(directory.path)") }
    defer { close(descriptor) }
    let deadline = ContinuousClock.now + .seconds(5)
    while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else {
        throw RuntimeError(.conflict, "Another macus command is changing the agent clients")
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    return try await body()
  }
}

/// `macus mcp client` and `macus mcp project`, printed for people or as JSON.
enum MCPClientCommand: Sendable {
  case add(name: String, allowChanges: Bool, expiresIn: Int?)
  case list
  case remove(name: String)
  /// Nil shows them. An empty list closes all that the owner made.
  case projects([String]?)
  case images(AgentImages, confirmed: Bool)
  case closeProject(name: String)
  case route(AgentRoute?, confirmed: Bool)

  func run(
    directory: URL, json: Bool, streams: MacusStreams, presentation: HumanPresentation,
    now: Date = Date()
  ) async throws {
    let clients = MCPClients(stateDirectory: directory)
    switch self {
    case .add(let name, let allowChanges, let expiresIn):
      let (client, replaced) = try await clients.add(
        name: name, allowChanges: allowChanges,
        expiresAt: expiresIn.map { now.addingTimeInterval(TimeInterval($0)) })
      let file = clients.tokenFile(name).path
      let command = clients.setupCommand(name)
      if json {
        var object = client.jsonObject
        object["token_file"] = file
        object["command"] = command
        object["bridge"] = clients.bridge(name)
        streams.writeOutput(try jsonText(["client": object, "replaced": replaced]))
      } else {
        presentation.addedClient(client, replaced: replaced, file: file, command: command)
        presentation.unavailable([client])
      }
    case .list:
      let (listed, closing, route) = try await clients.list()
      if json {
        let objects = listed.map { entry in
          entry.client.jsonObject.merging([
            "token_file": clients.tokenFile(entry.client.name).path, "in_token_file": entry.inFile,
          ]) { $1 }
        }
        let path: Any = route.map { $0.rawValue as Any } ?? NSNull()
        var object: [String: Any] = ["clients": objects, "workload_route": path]
        if !closing.isEmpty { object["closing"] = closing.map(\.jsonObject) }
        streams.writeOutput(try jsonText(object))
      } else {
        presentation.clients(listed, reconnect: clients.reconnectCommand)
        presentation.closing(closing)
        presentation.unavailable(listed.map(\.client))
      }
    case .remove(let name):
      try await clients.remove(name: name)
      if json {
        streams.writeOutput(try jsonText(["removed": name]))
      } else {
        presentation.removedClient(name)
      }
    case .projects(let names):
      let projects = try await clients.projects(naming: names)
      if json {
        var object: [String: Any] = ["projects": projects.open]
        if !projects.madeByMacus.isEmpty { object["made_by_macus"] = projects.madeByMacus }
        if !projects.closed.isEmpty { object["closed"] = projects.closed }
        if !projects.closing.isEmpty { object["closing"] = projects.closing.map(\.jsonObject) }
        if !projects.checks.isEmpty { object["checks"] = projects.checks.map(\.jsonObject) }
        streams.writeOutput(try jsonText(object))
      } else {
        presentation.agentProjects(projects, changed: names != nil)
      }
    case .images(let images, let confirmed):
      try await images.run(
        confirmed: confirmed, directory: directory, json: json, streams: streams,
        presentation: presentation)
    case .closeProject(let name):
      presentation.closedProject(try await clients.closeProject(name))
    case .route(let route, let confirmed):
      try await AgentRoute.run(
        to: route, confirmed: confirmed, directory: directory, json: json, streams: streams,
        presentation: presentation)
    }
  }
}

extension HumanPresentation {
  func addedClient(_ client: MCPClient, replaced: Bool, file: String, command: String) {
    heading(replaced ? "Agent client has a new token" : "Agent client added")
    field("Name", client.name)
    field("Access", access(client))
    field("Expires", client.expiresAt)
    field("Token file", file)
    if let explanation = exOSAccess(client) { text("\n" + explanation) }
    if client.allowChanges, client.route == .direct {
      text(
        "\n  This agent can create, change and stop your containers and virtual machines and run\n  commands in them. Macus does not ask you before each step.\n"
      )
    }
    if replaced {
      text(
        "\n  The earlier token is revoked. An agent that is already set up uses the new one.\n")
    }
    next([command])
  }

  func clients(
    _ clients: [(client: MCPClient, inFile: Bool)], reconnect: (MCPClient) -> String?
  ) {
    heading("Agent clients")
    if clients.isEmpty {
      text("  No agent clients are connected.\n")
      return
    }
    for (client, inFile) in clients {
      heading("\n" + terminalSafe(client.name))
      field("Access", access(client))
      field("Scopes", client.scopes.joined(separator: " "))
      field("Token", client.tokenState.capitalized)
      field("Expires", client.expiresAt)
      field("Last used", client.lastUsedAt ?? "Never")
      if !inFile {
        let advice = client.routeChanged ? "" : " Add the client again or remove it."
        text("  Its token file does not hold this token.\(advice)\n")
      }
      if let explanation = exOSAccess(client) { text(explanation) }
      if !client.routeChanged, let command = reconnect(client) {
        if case .exos(let access) = client.route, access.blocked != nil {
          text("  Resolve the local access problem first.\n")
        }
        text(
          client.agreementNeeded
            ? "  Changes need your agreement again:\n"
            : "  Connect this agent again to give it access:\n")
        text("  \(terminalSafe(command))\n")
      }
    }
  }

  func removedClient(_ name: String) {
    heading("Agent client removed")
    field("Name", name)
    text("  Its token is revoked and its token file is deleted.\n")
  }

  func agentProjects(_ projects: AgentProjects, changed: Bool) {
    heading("Projects for agents")
    if projects.open.isEmpty { text("  None are named.\n") }
    for project in projects.open {
      let made = projects.madeByMacus.contains(project) ? " (made by Macus)" : ""
      text("  \(terminalSafe(project))\(made)\n")
    }
    if changed, !projects.madeByMacus.isEmpty {
      let count = projects.madeByMacus.count
      text(
        """

          This command changes only projects that you made yourself. \
        \(count == 1 ? "1 project that Macus made stays" : "\(count) projects that Macus made stay") open.
          To close one of those: macus mcp project close PROJECT

        """)
    }
    if !projects.closed.isEmpty {
      text(
        "\n  Closed: \(terminalSafe(projects.closed.joined(separator: ", "))). Nothing in there was stopped, changed or deleted.\n"
      )
    }
    closing(projects.closing)
    runningCreates(in: projects.closed + projects.closing.map(\.project))
    for check in projects.checks { self.check(check) }
  }

  private func check(_ check: AgentProjects.Check) {
    let project = terminalSafe(check.project)
    guard let problems = check.problems else {
      text(
        "\n  Macus could not check whether agents can create containers in \(project), because Incus gave\n  no answer. When the runtime runs, run this command again.\n"
      )
      return
    }
    text("\n  Agents cannot create containers in \(project) yet.\n")
    for problem in problems { text("    \(terminalSafe(problem.message))\n") }
    guard !check.commands.isEmpty else { return }
    text("  To add what is missing:\n")
    for command in check.commands { text("    \(terminalSafe(command))\n") }
  }

  func closedProject(_ project: ClosedAgentProject) {
    heading("Project for agents")
    field("Name", project.name)
    field("Agents", project.agents.isEmpty ? "None" : project.agents.joined(separator: ", "))
    if project.cancelled {
      text(
        """

          Macus was still opening it, and that is cancelled. Macus takes the project out of Incus again,
          if nothing but Macus's own things are in it. It can still be there for a while. To look:
            incus project list macus:

        """)
      if !project.usesExOS {
        text("\n  Agents do not use exOS, so they reach it directly as long as it is in Incus.\n")
      }
    } else if !project.usesExOS {
      text("\n  It is off your list. Agents do not use exOS, so they still reach it directly.\n")
    } else if project.closing.isEmpty {
      text("\n  It is closed to all agents. Nothing in there was stopped, changed or deleted.\n")
    }
    closing(project.closing)
    // Macus sends no create for a project that it still opens.
    if !project.cancelled, project.usesExOS || !project.closing.isEmpty {
      runningCreates(in: [project.name])
    }
  }

  /// Incus also refuses exOS's question about a create that it is still working on in a project
  /// that is closed, so only the owner can see what became of it.
  private func runningCreates(in projects: [String]) {
    if projects.isEmpty { return }
    text(
      "\n  If exOS was still creating an instance there, Incus finishes it, but exOS can't report how it ended.\n"
    )
    text("  Look for the instance yourself:\n")
    for project in projects {
      text("    incus list macus: --project \(terminalSafe(project))\n")
    }
  }

  /// Says for each project who has not confirmed that it is closed. It is never called closed.
  func closing(_ projects: [AgentProjects.Closing]) {
    if projects.isEmpty { return }
    text("\n")
    for project in projects {
      let who =
        switch (project.waitingFor.contains(.incus), project.waitingFor.contains(.exos)) {
        case (true, true): "Incus and exOS have"
        case (true, false): "Incus has"
        default: "exOS has"
        }
      text("  Not closed yet: \(terminalSafe(project.project)). \(who) not confirmed it.\n")
    }
    text("  Macus keeps trying. macus mcp client list shows whether it is still outstanding.\n")
  }

  /// Said once, since it is about every agent.
  func unavailable(_ clients: [MCPClient]) {
    if clients.contains(where: \.routeChanged) {
      text(
        "\n  The route changed while Macus was checking access. Run macus mcp client list again.\n")
      return
    }
    let silent = clients.contains {
      if case .exos(let access) = $0.route { !access.answers } else { false }
    }
    if silent { text("\n  exOS does not answer. Agents cannot use instances until it does.\n") }
  }

  private func access(_ client: MCPClient) -> String {
    switch client.route {
    case .direct: client.allowChanges ? "Changes allowed" : "Look only"
    case .exos(let access)
    where access.blocked != nil || access.withdrawalOutstanding || client.tokenState != "active":
      "No access to instances"
    case .exos(let access) where access.routeChanged: "Not confirmed"
    case .exos(let access): self.access(access.access, allowed: client.allowChanges)
    case .ended: "No access to instances"
    }
  }

  /// What works somewhere, else what the owner chose, if exOS may still confirm it.
  private func access(_ projects: [MCPClient.ProjectAccess], allowed changes: Bool) -> String {
    if projects.contains(where: { $0.create == .working }) { return "Changes with approval" }
    if projects.contains(where: { $0.look == .working }) { return "Look only" }
    if projects.allSatisfy({ $0.look == .refused && [nil, .refused].contains($0.create) }) {
      return "No access to instances"
    }
    return (changes ? "Changes with approval" : "Look only") + ", not confirmed by exOS"
  }

  /// What the agent can do through exOS. A local failure or outstanding withdrawal still
  /// matters after expiry because a new token alone would not restore access.
  private func exOSAccess(_ client: MCPClient) -> String? {
    guard case .exos(let access) = client.route else { return nil }
    var text = ""
    switch access.blocked {
    case .readerKey:
      text = "  Macus cannot use its reader key. Restore the key before agents can use instances.\n"
    case .unavailable:
      text = "  Macus cannot verify local access to instances.\n"
    case nil: break
    }
    if access.withdrawalOutstanding {
      text += """
          exOS has not confirmed yet that this agent's earlier access ended. The agent cannot use
          instances until it does.

        """
      if access.blocked == nil { return text }
    }
    guard client.tokenState == "active" else { return text.isEmpty ? nil : text }
    if access.projects.isEmpty {
      return text + "  This agent has no project yet, so there are no instances that it can use.\n"
    }
    if client.allowChanges {
      text += reach(
        access.access, { $0.create }, "ask to create instances",
        working: """
            You approve each one, within 5 minutes. It cannot change, stop or delete instances or run
            commands in them.

          """)
    }
    // An agent that may ask for changes looks in the same projects, unless something is missing.
    if !client.allowChanges || access.access.contains(where: { $0.look != .working }) {
      text += reach(
        access.access, { $0.look }, "look at the instances",
        working: client.allowChanges
          ? ""
          : """
            It can change nothing. It can see the names of their settings, but not a password stored
            there.

          """)
    }
    return text
  }

  /// One sentence for the projects in each state. `working` follows the one that is a promise.
  private func reach(
    _ projects: [MCPClient.ProjectAccess],
    _ state: (MCPClient.ProjectAccess) -> MCPClient.Reach?, _ action: String, working: String
  ) -> String {
    func sentence(_ reach: MCPClient.Reach, _ start: String, _ more: String = "") -> String {
      let names = projects.filter { state($0) == reach }.map(\.project)
      if names.isEmpty { return "" }
      let list = terminalSafe(names.joined(separator: ", "))
      return "  \(start) \(action) in these projects: \(list).\n" + more
    }
    return sentence(.working, "This agent can", working)
      + sentence(.waiting, "exOS has not confirmed yet that this agent can")
      + sentence(.refused, "exOS does not let this agent")
      + sentence(.unknown, "Macus cannot find out now whether this agent can")
      + sentence(.blocked, "Macus blocks this agent locally when it tries to")
  }
}
