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
  }

  var jsonObject: [String: Any] {
    [
      "name": name, "allow_changes": allowChanges, "scopes": scopes, "token_id": tokenID,
      "token_state": tokenState, "created_at": createdAt, "expires_at": expiresAt ?? NSNull(),
      "last_used_at": lastUsedAt ?? NSNull(),
    ]
  }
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
  /// the client's file. `replaced` says whether the client had a token.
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

      do {
        // A crash must not bring back the old file once its token is revoked.
        try GatewayDocument.syncDirectory(directory)
        let response = try await control.request(
          "POST", "/control/agent-clients/\(name)/complete", body: ["token_id": client.tokenID])
        return (client, (response["replaced"] as? [Any])?.isEmpty == false)
      } catch let error as RuntimeError {
        throw RuntimeError(
          error.code,
          "The new token is in \(tokenFile(name).path), but an earlier token of \(name) may still be valid. \(sentence(error)) Add the client again to revoke it"
        )
      }
    }
  }

  /// Every client, and whether its file holds the listed token. A client has more than one entry
  /// only when a new token could not be completed.
  func list() async throws -> [(client: MCPClient, inFile: Bool)] {
    let response = try await control.request("GET", "/control/agent-clients")
    guard let records = response["clients"] as? [[String: Any]] else { throw malformed }
    return try records.map { record in
      guard let client = MCPClient(record), Self.isName(client.name) else { throw malformed }
      return (
        client, BearerTokenStore.readLocalToken(tokenFile(client.name))?.id == client.tokenID
      )
    }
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

  private func command(_ verb: String, _ name: String) -> String {
    shellCommand(["macus", "--state-dir", stateDirectory.path, "mcp", "client", verb, name])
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

/// `macus mcp client add|list|remove`, printed for people or as JSON.
enum MCPClientCommand: Sendable {
  case add(name: String, allowChanges: Bool, expiresIn: Int?)
  case list
  case remove(name: String)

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
      }
    case .list:
      let listed = try await clients.list()
      if json {
        let objects = listed.map { entry in
          entry.client.jsonObject.merging([
            "token_file": clients.tokenFile(entry.client.name).path, "in_token_file": entry.inFile,
          ]) { $1 }
        }
        streams.writeOutput(try jsonText(["clients": objects]))
      } else {
        presentation.clients(listed)
      }
    case .remove(let name):
      try await clients.remove(name: name)
      if json {
        streams.writeOutput(try jsonText(["removed": name]))
      } else {
        presentation.removedClient(name)
      }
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
    if client.allowChanges {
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

  func clients(_ clients: [(client: MCPClient, inFile: Bool)]) {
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
        text("  Its token file does not hold this token. Add the client again or remove it.\n")
      }
    }
  }

  func removedClient(_ name: String) {
    heading("Agent client removed")
    field("Name", name)
    text("  Its token is revoked and its token file is deleted.\n")
  }

  private func access(_ client: MCPClient) -> String {
    client.allowChanges ? "Changes allowed" : "Look only"
  }
}
