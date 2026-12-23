import Darwin
import Foundation
import Security

/// What a certificate enrolled through gateway trust may use: native Incus, or only the Docker
/// Engine API routes. The server keeps the two apart (`Macus.Proxy.Trust`).
public enum GatewayScope: String, Sendable, Equatable {
  case incus
  case docker
}

/// An issued enrollment token, as listed. Neither the token nor its secret appears here.
public struct TrustTokenSummary: Sendable, Equatable {
  public let id: String
  public let name: String
  /// The scope the certificate that redeems it is enrolled with.
  public let scope: GatewayScope
  public let createdAt: String
  public let expiresAt: String
  public let revokedAt: String?
  /// When the server consumed the token, and the certificate fingerprint that presented it.
  public let redeemedAt: String?
  public let redeemedBy: String?

  var jsonObject: [String: Any] {
    [
      "id": id, "name": name, "scope": scope.rawValue, "created_at": createdAt,
      "expires_at": expiresAt,
      "revoked_at": revokedAt ?? NSNull(), "redeemed_at": redeemedAt ?? NSNull(),
      "redeemed_by": redeemedBy ?? NSNull(),
    ]
  }
}

/// Owner issuance of expiring single-use native certificate enrollment tokens, the tokens the
/// Macus server redeems (`Macus.Proxy.Enrollment`) when an untrusted standard Incus client runs
/// `incus remote add NAME TOKEN`. The server keeps them in its store and is reached through its
/// control socket (`ControlClient`).
///
/// A token is the native `api.CertificateAddToken`: base64 of `{"client_name", "fingerprint",
/// "addresses", "secret", "expires_at"}`, with the gateway certificate's SHA-256 fingerprint,
/// which the client checks before sending the token, and 32 random bytes of secret as hex. The
/// server returns it once, in the issuing response, and stores only the secret's SHA-256. Every
/// token expires, after at most 30 days, and enrolls one client named by the token: an
/// unrestricted owner-admin Incus client, or, for a bound token with the `docker` scope, a
/// certificate for the Docker Engine API only. Nothing here touches gateway trust, runtime
/// disks, Incus or services.
public struct TrustTokenStore: Sendable {
  static let maxAddresses = 8
  /// One minute to thirty days.
  static let lifetimes = 60...(30 * 86_400)
  static let defaultLifetime = 3_600

  public let stateDirectory: URL
  let control: ControlClient

  public init(stateDirectory: URL, transport: any LocalHTTPTransport = UnixHTTPClient()) {
    self.stateDirectory = stateDirectory.standardizedFileURL
    control = ControlClient(stateDirectory: self.stateDirectory, transport: transport)
  }

  // MARK: Listing

  /// Lists issued tokens with their state and redemption.
  public func list() async throws -> [TrustTokenSummary] {
    let response = try await control.request("GET", "/control/trust-tokens")
    return (response["tokens"] as? [[String: Any]] ?? []).map(Self.summary)
  }

  // MARK: Issuance

  /// Issues one token for a client to enroll as `name`, reachable at `addresses`, for the gateway
  /// certificate at `serverCertificate`, and writes the token, and only the token, to a new 0600
  /// file at `output`. If the file cannot be written the token is revoked again.
  public func issue(
    name: String, addresses: [String], serverCertificate: URL, expiresAt: Date, output: URL,
    now: Date = Date()
  ) async throws -> TrustTokenSummary {
    try Self.validateName(name)
    try Self.validateAddresses(addresses)
    try Self.validateLifetime(expiresAt: expiresAt, now: now)
    let fingerprint = try Self.certificateFingerprint(serverCertificate)
    try GatewayDocument.validateOutput(output)
    return try await GatewayDocument.withReservedOutput(output) {
      let issued = try await record(
        name: name, addresses: addresses, serverFingerprint: fingerprint, clientFingerprint: nil,
        scope: .incus, expiresAt: expiresAt)
      return (issued.token, issued.summary)
    } revoke: { summary in
      _ = try? await revoke(id: summary.id)
    }
  }

  /// Issues a token with the `incus` scope that only the certificate with SHA-256
  /// `clientFingerprint` can redeem, for a client enrolling its own certificate through the
  /// gateway (`macus client setup` for the `incus` CLI, or the Macus app). The server refuses
  /// that token from any other certificate without consuming it, so seeing it (on a command
  /// line) cannot enroll another client. Returns the token without writing it anywhere; the
  /// server's record holds only the verifier and the bound fingerprint. Revoke a token the
  /// client could not redeem with `revoke(id:)`.
  public func issueBound(
    name: String, addresses: [String], serverFingerprint: String, clientFingerprint: String,
    expiresAt: Date, now: Date = Date()
  ) async throws -> (summary: TrustTokenSummary, token: String) {
    try await issueBound(
      name: name, addresses: addresses, serverFingerprint: serverFingerprint,
      clientFingerprint: clientFingerprint, expiresAt: expiresAt, scope: .incus, now: now)
  }

  /// `issueBound` with the `incus` scope that writes the token, and only the token, to a new
  /// 0600 file at `output` instead of returning it (`macus server trust token issue
  /// --client-fingerprint`). If the file cannot be written the token is revoked again.
  func issueBound(
    name: String, addresses: [String], serverFingerprint: String, clientFingerprint: String,
    expiresAt: Date, output: URL, now: Date = Date()
  ) async throws -> TrustTokenSummary {
    try GatewayDocument.validateOutput(output)
    return try await GatewayDocument.withReservedOutput(output) {
      let issued = try await issueBound(
        name: name, addresses: addresses, serverFingerprint: serverFingerprint,
        clientFingerprint: clientFingerprint, expiresAt: expiresAt, now: now)
      return (issued.token, issued.summary)
    } revoke: { summary in
      _ = try? await revoke(id: summary.id)
    }
  }

  /// `issueBound` for an explicit `scope`. With `.docker` the certificate is enrolled for the
  /// Docker Engine API only; a Docker token is always bound. Only `macus docker setup` issues
  /// Docker tokens, so this stays internal.
  func issueBound(
    name: String, addresses: [String], serverFingerprint: String, clientFingerprint: String,
    expiresAt: Date, scope: GatewayScope, now: Date = Date()
  ) async throws -> (summary: TrustTokenSummary, token: String) {
    try Self.validateName(name)
    try Self.validateAddresses(addresses)
    try Self.validateLifetime(expiresAt: expiresAt, now: now)
    guard GatewayDocument.isHex64(serverFingerprint), GatewayDocument.isHex64(clientFingerprint)
    else {
      throw RuntimeError(.invalidRequest, "Certificate fingerprints are lowercase SHA-256 hex")
    }
    return try await record(
      name: name, addresses: addresses, serverFingerprint: serverFingerprint,
      clientFingerprint: clientFingerprint, scope: scope, expiresAt: expiresAt)
  }

  private func record(
    name: String, addresses: [String], serverFingerprint: String, clientFingerprint: String?,
    scope: GatewayScope, expiresAt: Date
  ) async throws -> (summary: TrustTokenSummary, token: String) {
    var body: [String: Any] = [
      "name": name, "addresses": addresses, "server_fingerprint": serverFingerprint,
      "scope": scope.rawValue, "expires_at": GatewayDocument.timestamp(expiresAt),
    ]
    if let clientFingerprint { body["client_fingerprint"] = clientFingerprint }
    let response = try await control.request("POST", "/control/trust-tokens", body: body)
    guard let token = jsonString(response["token"]),
      let record = response["record"] as? [String: Any]
    else { throw RuntimeError(.io, "The Macus server returned a malformed trust token") }
    return (Self.summary(record), token)
  }

  static func validateName(_ name: String) throws {
    guard GatewayDocument.isName(name) else {
      throw RuntimeError(
        .invalidRequest,
        "--name must be 1-128 characters: letters, digits, '.', '_', '@' or '-', starting with a letter or digit"
      )
    }
  }

  static func validateLifetime(expiresAt: Date, now: Date) throws {
    let lifetime = expiresAt.timeIntervalSince(now)
    guard lifetime >= TimeInterval(Self.lifetimes.lowerBound),
      lifetime <= TimeInterval(Self.lifetimes.upperBound)
    else {
      throw RuntimeError(.invalidRequest, "A trust token expires in 1 minute to 30 days")
    }
  }

  // MARK: Revocation

  /// Revokes an unredeemed token so the server refuses it. Revoking again keeps the original
  /// time and reports `alreadyRevoked`. A redeemed or expired token cannot be revoked; a
  /// certificate a token already enrolled stays trusted until `incus config trust remove`.
  public func revoke(id: String) async throws -> (
    record: TrustTokenSummary, alreadyRevoked: Bool
  ) {
    guard GatewayDocument.isID(id) else {
      throw RuntimeError(.invalidRequest, "A token ID is 16 lowercase hexadecimal characters")
    }
    do {
      let response = try await control.request("POST", "/control/trust-tokens/\(id)/revoke")
      guard let record = response["record"] as? [String: Any] else {
        throw RuntimeError(.io, "The Macus server returned a malformed trust token record")
      }
      return (Self.summary(record), jsonBool(response["already_revoked"]) == true)
    } catch let error as RuntimeError where error.code == .notFound {
      throw RuntimeError(.notFound, "No trust token has ID \(id)")
    } catch let error as RuntimeError where error.code == .conflict {
      throw RuntimeError(
        .conflict,
        "\(error.message). A certificate it enrolled stays trusted; remove it with incus config trust remove."
      )
    }
  }

  // MARK: Values

  /// The SHA-256 fingerprint of the single certificate in a PEM file owned by this user or root.
  static func certificateFingerprint(_ url: URL) throws -> String {
    let refused = RuntimeError(
      .invalidConfiguration,
      "--server-certificate must be an absolute path to a regular PEM file holding the gateway certificate, owned by this user or root and not writable by others"
    )
    var info = stat()
    guard url.isFileURL, url.path.hasPrefix("/"),
      lstat(GatewayDocument.systemAlias(url.path), &info) == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() || info.st_uid == 0,
      info.st_mode & 0o022 == 0, info.st_size <= 65_536,
      let pem = try? String(contentsOf: url, encoding: .utf8)
    else { throw refused }
    guard let fingerprint = pemCertificateFingerprint(pem) else { throw refused }
    return fingerprint
  }

  static func validateAddresses(_ addresses: [String]) throws {
    guard !addresses.isEmpty, addresses.count <= Self.maxAddresses else {
      throw RuntimeError(
        .invalidRequest, "Give 1 to \(Self.maxAddresses) --address values the client can reach")
    }
    guard Set(addresses).count == addresses.count else {
      throw RuntimeError(.invalidRequest, "Each --address may be given once")
    }
    for address in addresses where !isAddress(address) {
      throw RuntimeError(
        .invalidRequest,
        "Invalid --address \(terminalSafe(address)): use HOST:PORT or [IPv6]:PORT, without a scheme"
      )
    }
  }

  /// `host:port` or `[ipv6]:port` with a port from 1 to 65535.
  static func isAddress(_ value: String) -> Bool {
    guard value.utf8.count <= 255, let colon = value.lastIndex(of: ":") else { return false }
    let host = value[..<colon]
    let port = value[value.index(after: colon)...]
    guard !port.isEmpty, port.count <= 5, port.utf8.allSatisfy({ (48...57).contains($0) }),
      let number = Int(port), (1...65_535).contains(number), !host.isEmpty
    else { return false }
    if host.hasPrefix("[") {
      guard host.hasSuffix("]"), host.count > 2 else { return false }
      return host.dropFirst().dropLast().utf8.allSatisfy {
        (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) || $0 == 58
      }
    }
    return host.utf8.allSatisfy {
      (48...57).contains($0) || (97...122).contains($0) || (65...90).contains($0)
        || $0 == 46 || $0 == 45
    } && !host.hasPrefix("-") && !host.hasPrefix(".")
  }

  static func summary(_ record: [String: Any]) -> TrustTokenSummary {
    TrustTokenSummary(
      id: record["id"] as? String ?? "", name: record["name"] as? String ?? "",
      scope: GatewayScope(rawValue: record["scope"] as? String ?? "") ?? .incus,
      createdAt: record["created_at"] as? String ?? "",
      expiresAt: record["expires_at"] as? String ?? "",
      revokedAt: record["revoked_at"] as? String,
      redeemedAt: record["redeemed_at"] as? String,
      redeemedBy: record["redeemed_by"] as? String)
  }
}
