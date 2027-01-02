import CryptoKit
import Darwin
import Foundation

@testable import Macus

/// The Macus server's control socket for CLI tests: `<state>/server/control.sock`, served by a
/// `ScriptedSocket` with an in-memory store that follows the server's `/control` routes
/// (`Macus.Control.Router`). Records are the server's string-keyed maps; verifiers are kept so
/// tests can check that only the issuing response carried a secret.
///
/// For the fake `incus` (`writeFakeIncus`), which redeems tokens as the server's enrollment does,
/// trust records are mirrored to `server/trust-tokens.json` in the earlier file shape, and the
/// redemptions it records in `server/trust-token-redemptions.json` are read back.
final class ControlServerFixture: @unchecked Sendable {
  let state: URL
  private let lock = NSLock()
  private var bearer: [[String: Any]] = []
  private var trust: [[String: Any]] = []
  private var clients: [[String: Any]] = []
  private var engine: [String: Any]?
  private var socket: ScriptedSocket!
  /// The path agents use, as the server would report it.
  private var route = "direct"
  private var projects: [String] = []
  /// Projects that Macus made, which naming others does not close.
  private var made: [String] = []
  private var checks: [[String: Any]] = []
  /// Whether Macus still opens a project, when the command reads it and when it closes it.
  private var opening = (read: false, closed: false)
  /// Who has not confirmed a closed project yet.
  private var waitingFor: [String] = []
  private var closing: [[String: Any]] = []
  /// What a switch to exOS lacks, and how many requests a change ends.
  private var missing: [[String: Any]] = []
  private var ended = 0
  private var changingTo: String?
  private var access: [String: [String: Any]] = [:]
  /// Answers as a server from before `project_access` and the access in `complete`.
  private var earlier = false
  /// Runs once a trust token is recorded, before the response carries it to the client.
  var trustTokenIssued: (@Sendable () -> Void)?
  /// Answers a request instead of the store when it returns a response. Empty data closes the
  /// connection, as a server that stopped does.
  var intercept: (@Sendable (_ method: String, _ path: String) -> Data?)?

  init(state: URL) throws {
    self.state = state
    socket = try ScriptedSocket(
      name: "control.sock", directory: state.appendingPathComponent("server", isDirectory: true),
      removesDirectory: false
    ) { [unowned self] method, path, body in
      self.respond(method, path, body)
    }
  }

  func stop() { socket.stop() }

  func requests() -> [(method: String, path: String, body: Data)] { socket.requests() }

  var bearerTokens: [[String: Any]] {
    lock.lock()
    defer { lock.unlock() }
    return bearer
  }

  var trustTokens: [[String: Any]] {
    lock.lock()
    defer { lock.unlock() }
    readRedemptions()
    return trust
  }

  /// Every agent client record, active or not.
  var agentClients: [[String: Any]] {
    lock.lock()
    defer { lock.unlock() }
    return clients
  }

  /// Reports `route` for every client, with other fields for single ones.
  func setRoute(_ route: String, _ access: [String: [String: Any]] = [:]) {
    lock.lock()
    self.route = route
    self.access = access
    lock.unlock()
  }

  func answerAsEarlierServer() {
    lock.lock()
    earlier = true
    lock.unlock()
  }

  /// Opens projects as if Macus had made them for an agent's repository.
  func make(_ names: String...) {
    lock.lock()
    made += names
    lock.unlock()
  }

  func setOpening(read: Bool, closed: Bool) {
    lock.lock()
    opening = (read, closed)
    lock.unlock()
  }

  /// What the answer to naming projects says about them.
  func setChecks(_ checks: [[String: Any]]) {
    lock.lock()
    self.checks = checks
    lock.unlock()
  }

  /// Who does not confirm that a project is closed.
  func setWaiting(for sides: [String]) {
    lock.lock()
    waitingFor = sides
    if sides.isEmpty { closing = [] }
    lock.unlock()
  }

  func setSwitch(missing: [String] = [], ended: Int = 0, changingTo: String? = nil) {
    lock.lock()
    self.changingTo = changingTo
    self.missing = missing.map { ["code": "missing", "message": $0] }
    self.ended = ended
    lock.unlock()
  }

  /// Sets the Docker engine record `GET /control/docker` returns.
  func setDockerEngine(_ record: [String: Any]?) {
    lock.lock()
    engine = record
    lock.unlock()
  }

  /// Marks a trust token redeemed by the certificate with `fingerprint`, as enrollment would.
  func redeemTrustToken(id: String, by fingerprint: String) {
    lock.lock()
    defer { lock.unlock() }
    guard let index = trust.firstIndex(where: { $0["id"] as? String == id }) else { return }
    trust[index]["state"] = "redeemed"
    trust[index]["redeemed_at"] = GatewayDocument.timestamp(Date())
    trust[index]["redeemed_by"] = fingerprint
  }

  private var gatewayDirectory: URL { state.appendingPathComponent("server", isDirectory: true) }

  private func readRedemptions() {
    let file = gatewayDirectory.appendingPathComponent("trust-token-redemptions.json")
    guard let data = try? Data(contentsOf: file),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let redemptions = object["redemptions"] as? [[String: Any]]
    else { return }
    for redemption in redemptions {
      guard
        let index = trust.firstIndex(where: { $0["id"] as? String == redemption["id"] as? String }),
        trust[index]["state"] as? String == "issued"
      else { continue }
      trust[index]["state"] = "redeemed"
      trust[index]["redeemed_at"] = redemption["redeemed_at"]
      trust[index]["redeemed_by"] = redemption["fingerprint"]
    }
  }

  private func mirrorTrust() {
    let records = trust.map { record -> [String: Any] in
      var mirrored: [String: Any] = [
        "id": record["id"] ?? "", "verifier": record["verifier"] ?? "",
        "name": record["name"] ?? "",
        "created_at": record["created_at"] ?? "", "expires_at": record["expires_at"] ?? "",
        "revoked_at": record["revoked_at"] ?? NSNull(),
      ]
      if let client = record["client_fingerprint"] as? String {
        mirrored["client_fingerprint"] = client
      }
      if record["scope"] as? String == "docker" { mirrored["scopes"] = ["docker"] }
      return mirrored
    }
    let file = gatewayDirectory.appendingPathComponent("trust-tokens.json")
    if let data = try? JSONSerialization.data(
      withJSONObject: ["schema_version": 1, "tokens": records], options: [.sortedKeys])
    {
      try? data.write(to: file, options: .atomic)
      _ = chmod(file.path, 0o600)
    }
  }

  // MARK: Routes

  private func respond(_ method: String, _ path: String, _ body: Data) -> Data {
    if let response = intercept?(method, path) { return response }
    lock.lock()
    defer { lock.unlock() }
    readRedemptions()
    defer { if path.hasPrefix("/control/trust-tokens") && method == "POST" { mirrorTrust() } }
    let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    var parts = path.split(separator: "/").map(String.init)
    var id = ""
    if parts.count == 4, ["revoke", "complete", "remove", "close"].contains(parts[3]) {
      id = parts[2]
      parts[2] = ":id"
    }
    switch (method, parts) {
    case ("GET", ["control", "tokens"]):
      return mustJSON(200, ["tokens": bearer.map(Self.public)])
    case ("POST", ["control", "tokens"]):
      guard let principal = request["principal"] as? String, GatewayDocument.isName(principal)
      else { return invalid("A principal is 1-128 characters") }
      guard principal != BearerTokenStore.localPrincipal else {
        return invalid("macus-local-cli is reserved")
      }
      guard let scopes = request["scopes"] as? [String],
        (try? BearerTokenStore.validateScopes(scopes)) != nil
      else { return invalid("Scopes must be distinct and supported") }
      let (token, record) = issueBearer(
        principal: principal, scopes: scopes, expiresAt: request["expires_at"] as? String)
      return mustJSON(201, ["token": token, "record": Self.public(record)])
    case ("POST", ["control", "tokens", "local"]):
      if let current = request["current"] as? String, keepsLocal(current) {
        return mustJSON(200, ["issued": false])
      }
      let stamp = GatewayDocument.timestamp(Date())
      for index in bearer.indices
      where bearer[index]["principal"] as? String == BearerTokenStore.localPrincipal
        && bearer[index]["state"] as? String == "active"
      {
        bearer[index]["state"] = "revoked"
        bearer[index]["revoked_at"] = stamp
      }
      let (token, record) = issueBearer(
        principal: BearerTokenStore.localPrincipal, scopes: BearerTokenStore.localScopes,
        expiresAt: nil)
      return mustJSON(201, ["issued": true, "token": token, "record": Self.public(record)])
    case ("POST", ["control", "tokens", ":id", "revoke"]):
      guard let index = bearer.firstIndex(where: { $0["id"] as? String == id }) else {
        return mustJSON(404, errorObject(code: "not_found", message: "No such record"))
      }
      let already = bearer[index]["state"] as? String == "revoked"
      if !already {
        bearer[index]["state"] = "revoked"
        bearer[index]["revoked_at"] = GatewayDocument.timestamp(Date())
      }
      return mustJSON(
        200, ["record": Self.public(bearer[index]), "already_revoked": already])
    case ("GET", ["control", "trust-tokens"]):
      return mustJSON(200, ["tokens": trust.map(Self.public)])
    case ("POST", ["control", "trust-tokens"]):
      return issueTrust(request)
    case ("POST", ["control", "trust-tokens", ":id", "revoke"]):
      guard let index = trust.firstIndex(where: { $0["id"] as? String == id }) else {
        return mustJSON(404, errorObject(code: "not_found", message: "No such record"))
      }
      switch trust[index]["state"] as? String {
      case "revoked":
        return mustJSON(200, ["record": Self.public(trust[index]), "already_revoked": true])
      case "issued":
        trust[index]["state"] = "revoked"
        trust[index]["revoked_at"] = GatewayDocument.timestamp(Date())
        return mustJSON(200, ["record": Self.public(trust[index]), "already_revoked": false])
      case let state:
        return mustJSON(
          409,
          errorObject(
            code: "conflict",
            message: "The token is \(state ?? "unknown") and can no longer be revoked"))
      }
    case ("GET", ["control", "agent-clients"]):
      var listing: [String: Any] = [
        "clients": clients.filter { $0["state"] as? String == "active" }.map(client),
        "closing": closing,
      ]
      // `none` is the state of a token. The path itself is one of the two.
      if !earlier { listing["workload_route"] = route == "exos" ? "exos" : "direct" }
      return mustJSON(200, listing)
    case ("POST", ["control", "agent-clients"]):
      guard let name = request["name"] as? String, MCPClients.isName(name),
        let allowChanges = jsonBool(request["allow_changes"])
      else { return invalid("The agent client request is invalid") }
      let (token, record) = issueBearer(
        principal: "agent:\(name)",
        scopes: ["runtime.read", "incus.read"]
          + (allowChanges ? ["incus.write", "incus.exec"] : []),
        expiresAt: request["expires_at"] as? String
          ?? GatewayDocument.timestamp(Date(timeIntervalSinceNow: 90 * 86_400)))
      clients.append([
        "name": name, "allow_changes": allowChanges, "state": "active",
        "token_id": record["id"] ?? "",
      ])
      return mustJSON(201, ["token": token, "client": client(clients[clients.count - 1])])
    case ("POST", ["control", "agent-clients", ":id", "complete"]):
      let ended = end(id, to: "rotated") { $0 != request["token_id"] as? String }
      let record = clients.first { $0["token_id"] as? String == request["token_id"] as? String }
      var completed = record.map(client) ?? [:]
      if earlier { completed["workload_route"] = nil }
      return mustJSON(200, ["client": completed, "replaced": ended])
    case ("POST", ["control", "agent-clients", ":id", "remove"]):
      let only = request["token_id"] as? String
      let ended = end(id, to: "removed") { only == nil || $0 == only }
      guard !ended.isEmpty else {
        return mustJSON(404, errorObject(code: "not_found", message: "No such record"))
      }
      return mustJSON(200, ["removed": ended])
    case ("GET", ["control", "agent-projects"]):
      return mustJSON(
        200,
        ["projects": (projects + made).sorted(), "made_by_macus": made, "closing": closing])
    case ("GET", ["control", "agent-projects", parts[parts.count - 1]]):
      let name = parts[2]
      guard let number = (projects + made).firstIndex(of: name) else {
        return mustJSON(404, errorObject(code: "not_found", message: "No such record"))
      }
      return mustJSON(
        200,
        [
          "project": [
            "number": number + 1, "revision": 7, "name": name,
            "state": opening.read ? "opening" : "active",
            "made_by_macus": made.contains(name),
            "agents": made.contains(name) ? ["claude", "codex"] : [String](),
          ] as [String: Any]
        ])
    case ("POST", ["control", "agent-projects", ":id", "close"]):
      let all = projects + made
      guard let number = Int(id), all.indices.contains(number - 1),
        jsonInt(request["revision"]) == 7
      else {
        return mustJSON(409, errorObject(code: "conflict", message: "The project was changed"))
      }
      let name = all[number - 1]
      projects.removeAll { $0 == name }
      made.removeAll { $0 == name }
      closing = waitingFor.isEmpty ? [] : [["project": name, "waiting_for": waitingFor]]
      return mustJSON(
        200,
        [
          "project": name, "cancelled": opening.closed, "closing": closing,
          "workload_route": route,
        ])
    case ("POST", ["control", "agent-projects"]):
      guard let named = request["projects"] as? [String] else { return invalid("Give projects") }
      if !Set(named).isDisjoint(with: made) {
        return mustJSON(
          409,
          errorObject(
            code: "conflict",
            message: "To close one that Macus made, run macus mcp project close PROJECT"))
      }
      if route == "exos", !Set(named).isSubset(of: projects) {
        return mustJSON(
          409,
          errorObject(
            code: "conflict", message: "Agents use exOS already, so you can only close projects"))
      }
      let gone = projects.filter { !named.contains($0) }
      projects = named.sorted()
      closing =
        waitingFor.isEmpty ? [] : gone.map { ["project": $0, "waiting_for": waitingFor] }
      return mustJSON(
        200,
        [
          "projects": (projects + made).sorted(), "made_by_macus": made, "checks": checks,
          "closed": waitingFor.isEmpty && route == "exos" ? gone : [],
          "closing": closing,
        ])
    case ("GET", ["control", "agent-route"]):
      return mustJSON(
        200,
        [
          "route": route, "changes": 0, "missing": missing,
          "changing_to": changingTo.map { $0 as Any } ?? NSNull(),
        ])
    case ("POST", ["control", "agent-route"]):
      guard let wanted = request["route"] as? String, ["exos", "direct"].contains(wanted)
      else { return invalid("route is exos or direct") }
      let changed = wanted != route
      if changingTo == "exos", wanted == "direct", jsonBool(request["confirm"]) == true {
        changingTo = nil
        return mustJSON(
          200, ["route": route, "changed": false, "cancelled": true, "ended": ended])
      }
      if changingTo != nil {
        return mustJSON(409, errorObject(code: "conflict", message: "Another command changes it"))
      }
      if changed, jsonBool(request["confirm"]) != true {
        return invalid("It was not confirmed. Nothing was changed")
      }
      if changed, wanted == "exos", !missing.isEmpty {
        return mustJSON(409, errorObject(code: "conflict", message: "Agents cannot use exOS yet"))
      }
      route = wanted
      return mustJSON(
        200, ["route": route, "changed": changed, "cancelled": false, "ended": changed ? ended : 0])
    case ("GET", ["control", "docker"]):
      return mustJSON(200, ["engine": engine.map { $0 as Any } ?? NSNull()])
    default:
      return mustJSON(404, errorObject(code: "not_found", message: "No control route"))
    }
  }

  /// The client with its token's fields, as the server shows it.
  private func client(_ record: [String: Any]) -> [String: Any] {
    let token = bearer.first { $0["id"] as? String == record["token_id"] as? String } ?? [:]
    var client = record
    for key in ["scopes", "created_at", "expires_at", "last_used_at"] { client[key] = token[key] }
    client["token_state"] = token["state"]
    client["workload_route"] = route
    client["agreement_needed"] = false
    if route == "exos" {
      client["projects"] = ["agents", "builds"]
      client["withdrawal_outstanding"] = false
      client["exos_answers"] = true
    }
    client.merge(access[record["name"] as? String ?? ""] ?? [:]) { $1 }
    if route == "exos", !earlier, client["project_access"] == nil {
      let create: Any = jsonBool(client["allow_changes"]) == true ? "working" : NSNull()
      client["project_access"] = ["agents", "builds"].map {
        ["project": $0, "look": "working", "create": create] as [String: Any]
      }
    }
    return client
  }

  /// Ends the active records of a client whose token ID passes, and revokes those tokens.
  private func end(_ name: String, to state: String, where matches: (String?) -> Bool) -> [[String:
    Any]]
  {
    var ended: [[String: Any]] = []
    for index in clients.indices
    where clients[index]["name"] as? String == name
      && clients[index]["state"] as? String == "active"
      && matches(clients[index]["token_id"] as? String)
    {
      clients[index]["state"] = state
      if let token = bearer.firstIndex(where: {
        $0["id"] as? String == clients[index]["token_id"] as? String
      }) {
        bearer[token]["state"] = "revoked"
      }
      ended.append(client(clients[index]))
    }
    return ended
  }

  private func invalid(_ message: String) -> Data {
    mustJSON(400, errorObject(code: "invalid_request", message: message))
  }

  private func issueBearer(principal: String, scopes: [String], expiresAt: String?) -> (
    String, [String: Any]
  ) {
    let id = GatewayDocument.randomHex(bytes: 8)
    let secret = GatewayDocument.randomBase64URL(bytes: 32)
    let record: [String: Any] = [
      "id": id, "verifier": GatewayDocument.sha256Hex(secret), "principal": principal,
      "scopes": scopes, "state": "active", "created_at": GatewayDocument.timestamp(Date()),
      "expires_at": expiresAt ?? NSNull(), "revoked_at": NSNull(), "last_used_at": NSNull(),
    ]
    bearer.append(record)
    return ("macus.\(id).\(secret)", record)
  }

  private func keepsLocal(_ current: String) -> Bool {
    let parts = current.split(separator: ".").map(String.init)
    guard parts.count == 3 else { return false }
    return bearer.contains {
      $0["id"] as? String == parts[1]
        && $0["verifier"] as? String == GatewayDocument.sha256Hex(parts[2])
        && $0["state"] as? String == "active"
        && $0["scopes"] as? [String] == BearerTokenStore.localScopes
    }
  }

  private func issueTrust(_ request: [String: Any]) -> Data {
    guard let name = request["name"] as? String, GatewayDocument.isName(name),
      let addresses = request["addresses"] as? [String],
      (try? TrustTokenStore.validateAddresses(addresses)) != nil,
      GatewayDocument.isHex64(request["server_fingerprint"]),
      let expires = request["expires_at"] as? String
    else { return invalid("The trust token request is invalid") }
    let scope = request["scope"] as? String ?? "incus"
    let client = request["client_fingerprint"] as? String
    guard scope == "incus" || (scope == "docker" && client != nil) else {
      return invalid("A docker trust token must be bound")
    }
    let id = GatewayDocument.randomHex(bytes: 8)
    let secret = GatewayDocument.randomHex(bytes: 32)
    let record: [String: Any] = [
      "id": id, "verifier": GatewayDocument.sha256Hex(secret), "name": name, "scope": scope,
      "state": "issued", "client_fingerprint": client ?? NSNull(),
      "created_at": GatewayDocument.timestamp(Date()), "expires_at": expires,
      "revoked_at": NSNull(), "redeemed_at": NSNull(), "redeemed_by": NSNull(),
    ]
    trust.append(record)
    trustTokenIssued?()
    let token: [String: Any] = [
      "addresses": addresses, "client_name": name, "expires_at": expires,
      "fingerprint": request["server_fingerprint"] as? String ?? "", "secret": secret,
    ]
    let encoded =
      (try? JSONSerialization.data(
        withJSONObject: token, options: [.sortedKeys, .withoutEscapingSlashes]))?
      .base64EncodedString() ?? ""
    return mustJSON(201, ["token": encoded, "record": Self.public(record)])
  }

  /// A record as the server's responses carry it: without its verifier.
  private static func `public`(_ record: [String: Any]) -> [String: Any] {
    record.filter { $0.key != "verifier" }
  }
}

func sha256Hex(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}
