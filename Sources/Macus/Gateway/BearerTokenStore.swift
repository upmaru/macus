import Foundation

/// A stored bearer credential, as listed. The secret never appears here: the store keeps only its
/// SHA-256 verifier, and listing omits even that.
public struct BearerTokenSummary: Sendable, Equatable {
  public let id: String
  public let principal: String
  public let scopes: [String]
  public let createdAt: String
  public let expiresAt: String?
  public let revokedAt: String?

  var jsonObject: [String: Any] {
    [
      "id": id, "principal": principal, "scopes": scopes, "created_at": createdAt,
      "expires_at": expiresAt ?? NSNull(), "revoked_at": revokedAt ?? NSNull(),
    ]
  }
}

/// Owner administration of the bearer credentials the Macus server verifies
/// (`Macus.Auth.Bearer`), through the server's control socket (`ControlClient`). The server
/// keeps them in its store; this type keeps no state of its own besides the token files it is
/// asked to write.
///
/// Tokens are `macus.<id>.<secret>`: 8 random bytes as lowercase hex and 32 random bytes as
/// unpadded base64url. The server stores the SHA-256 of the secret, never the secret, and
/// returns a token only in the response that issues it. Listing changes nothing.
public struct BearerTokenStore: Sendable {
  public static let scopes = [
    "incus.read", "incus.write", "incus.exec", "incus.delete",
    "runtime.read", "runtime.write", "runtime.delete",
    "incus.native.read", "incus.native.write", "incus.native.delete", "incus.native.admin",
  ]
  /// The principal of the credential `macus start` prepares for the local CLI. `token issue`
  /// refuses it, so only `prepareLocalCredential` creates such records.
  public static let localPrincipal = "macus-local-cli"
  public static let localScopes = ["runtime.read", "runtime.write", "runtime.delete"]

  public let stateDirectory: URL
  let control: ControlClient

  public init(
    stateDirectory: URL, transport: any LocalHTTPTransport = UnixHTTPClient(), timeout: Int = 30
  ) {
    self.stateDirectory = stateDirectory.standardizedFileURL
    control = ControlClient(
      stateDirectory: self.stateDirectory, transport: transport, timeout: timeout)
  }

  public var gatewayDirectory: URL { stateDirectory.appendingPathComponent("server") }
  /// The local CLI's own token, `<state-dir>/server/local-cli.token` (0600).
  public var localCredentialFile: URL {
    gatewayDirectory.appendingPathComponent("local-cli.token")
  }

  // MARK: Listing

  /// Lists the server's records.
  public func list() async throws -> [BearerTokenSummary] {
    let response = try await control.request("GET", "/control/tokens")
    return (response["tokens"] as? [[String: Any]] ?? []).map(Self.summary)
  }

  // MARK: Issuance

  /// Issues one credential and writes the token, and only the token, to a new 0600 file at
  /// `output`. If the file cannot be written the new credential is revoked again.
  public func issue(
    principal: String, scopes: [String], expiresAt: Date?, output: URL, now: Date = Date()
  ) async throws -> BearerTokenSummary {
    guard GatewayDocument.isName(principal) else {
      throw RuntimeError(
        .invalidRequest,
        "--principal must be 1-128 characters: letters, digits, '.', '_', '@' or '-', starting with a letter or digit"
      )
    }
    guard principal != Self.localPrincipal else {
      throw RuntimeError(
        .invalidRequest,
        "\(Self.localPrincipal) is reserved for the credential macus start prepares; choose another --principal"
      )
    }
    try Self.validateScopes(scopes)
    if let expiresAt, expiresAt <= now {
      throw RuntimeError(.invalidRequest, "The expiry must be in the future")
    }
    try GatewayDocument.validateOutput(output)
    var body: [String: Any] = ["principal": principal, "scopes": scopes]
    if let expiresAt { body["expires_at"] = GatewayDocument.timestamp(expiresAt) }
    return try await GatewayDocument.withReservedOutput(output) {
      let response = try await control.request("POST", "/control/tokens", body: body)
      guard let token = jsonString(response["token"]),
        let record = response["record"] as? [String: Any]
      else { throw RuntimeError(.io, "The Macus server returned a malformed issued token") }
      return (token, Self.summary(record))
    } revoke: { summary in
      _ = try? await revoke(id: summary.id)
    }
  }

  // MARK: Local CLI credential

  /// Prepares the local CLI's credential: a `macus-local-cli` token with the runtime scopes in
  /// `localCredentialFile`. The server keeps a token file whose record is active and scoped as
  /// expected. Otherwise (first start, a missing or unreadable file, or a record the owner
  /// revoked to rotate it) it revokes any other active `macus-local-cli` record and issues a new
  /// token, which replaces the file. Returns whether a token was issued. The token is never
  /// printed. Needs the running server.
  @discardableResult
  public func prepareLocalCredential() async throws -> Bool {
    let current = Self.readLocalToken(localCredentialFile).map { "macus.\($0.id).\($0.secret)" }
    let body: [String: Any] = ["current": current ?? NSNull()]
    let response = try await control.request("POST", "/control/tokens/local", body: body)
    guard jsonBool(response["issued"]) == true else { return false }
    guard let token = jsonString(response["token"]) else {
      throw RuntimeError(.io, "The Macus server returned a malformed local credential")
    }
    // The new token is written beside the old file first, so a failure leaves the old file.
    let staged = gatewayDirectory.appendingPathComponent(
      ".local-cli.\(GatewayDocument.randomHex(bytes: 8)).tmp")
    try GatewayDocument.writeExclusive(Data((token + "\n").utf8), to: staged)
    guard rename(staged.path, localCredentialFile.path) == 0 else {
      unlink(staged.path)
      throw RuntimeError(.io, "Cannot write the local CLI credential")
    }
    try GatewayDocument.syncDirectory(gatewayDirectory)
    return true
  }

  /// The `(id, secret)` of an owner-private local token file, or nil.
  static func readLocalToken(_ url: URL) -> (id: String, secret: String)? {
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_size <= 256,
      let data = FileManager.default.contents(atPath: url.path),
      let text = String(data: data, encoding: .utf8)
    else { return nil }
    let parts = text.trimmingCharacters(in: .newlines).split(
      separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "macus", GatewayDocument.isID(String(parts[1])),
      parts[2].utf8.count == 43
    else { return nil }
    return (String(parts[1]), String(parts[2]))
  }

  // MARK: Revocation

  /// Revokes a record. The server refuses it from the next request. Revoking an already
  /// revoked record keeps its original time and reports `alreadyRevoked`.
  public func revoke(id: String) async throws -> (
    record: BearerTokenSummary, alreadyRevoked: Bool
  ) {
    guard GatewayDocument.isID(id) else {
      throw RuntimeError(.invalidRequest, "A token ID is 16 lowercase hexadecimal characters")
    }
    do {
      let response = try await control.request("POST", "/control/tokens/\(id)/revoke")
      guard let record = response["record"] as? [String: Any] else {
        throw RuntimeError(.io, "The Macus server returned a malformed token record")
      }
      return (Self.summary(record), jsonBool(response["already_revoked"]) == true)
    } catch let error as RuntimeError where error.code == .notFound {
      throw RuntimeError(.notFound, "No bearer token has ID \(id)")
    }
  }

  // MARK: Values

  static func verifier(_ secret: String) -> String { GatewayDocument.sha256Hex(secret) }

  static func validateScopes(_ scopes: [String]) throws {
    guard !scopes.isEmpty else {
      throw RuntimeError(.invalidRequest, "Issue a token with at least one --scope")
    }
    guard Set(scopes).count == scopes.count else {
      throw RuntimeError(.invalidRequest, "Each --scope may be given once")
    }
    for scope in scopes where !Self.scopes.contains(scope) {
      throw RuntimeError(
        .invalidRequest,
        "Unsupported scope \(terminalSafe(scope)). Macus issues only: \(Self.scopes.joined(separator: ", "))"
      )
    }
  }

  static func summary(_ record: [String: Any]) -> BearerTokenSummary {
    BearerTokenSummary(
      id: record["id"] as? String ?? "", principal: record["principal"] as? String ?? "",
      scopes: record["scopes"] as? [String] ?? [], createdAt: record["created_at"] as? String ?? "",
      expiresAt: record["expires_at"] as? String, revokedAt: record["revoked_at"] as? String)
  }
}
