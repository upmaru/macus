import Foundation

/// Which client may redeem a token from `macus server trust token issue`.
enum TrustTokenClient: Sendable, Equatable {
  /// Whichever client presents the token first, reaching the server as the owner describes it.
  case any(addresses: [String], serverCertificate: String)
  /// Only the certificate with this SHA-256 (`--client-fingerprint`), reaching the server at the
  /// endpoint the selected state published.
  case certificate(fingerprint: String)
}

/// `macus server config ...`, `macus server token ...` and `macus server trust token ...`:
/// owner-local endpoint configuration, and bearer and enrollment token administration through
/// the server's control socket.
///
/// These commands never contact the runtime, Incus or launchd, never touch runtime disks or
/// gateway trust and never print a token. The only secret output is the file an issue command
/// creates at `--output`.
enum ServerAdministration {
  static func issue(
    principal: String, scopes: [String], expiresIn: Int?, output: String, directory: URL,
    json: Bool, streams: MacusStreams, presentation: HumanPresentation, now: Date = Date()
  ) async throws {
    let store = BearerTokenStore(stateDirectory: directory)
    let outputURL = URL(fileURLWithPath: output)
    let summary = try await store.issue(
      principal: principal, scopes: scopes,
      expiresAt: expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }, output: outputURL,
      now: now)
    if json {
      var object = summary.jsonObject
      object["output"] = outputURL.path
      streams.writeOutput(try jsonText(["token": object]))
    } else {
      presentation.issuedToken(summary, output: outputURL.path, directory: directory)
    }
  }

  static func list(
    directory: URL, json: Bool, streams: MacusStreams, presentation: HumanPresentation,
    now: Date = Date()
  ) async throws {
    let tokens = try await BearerTokenStore(stateDirectory: directory).list()
    if json {
      streams.writeOutput(try jsonText(["tokens": tokens.map(\.jsonObject)]))
    } else {
      presentation.tokens(tokens, now: now)
    }
  }

  static func revoke(
    id: String, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) async throws {
    let result = try await BearerTokenStore(stateDirectory: directory).revoke(id: id)
    if json {
      streams.writeOutput(
        try jsonText(["token": result.record.jsonObject, "already_revoked": result.alreadyRevoked])
      )
    } else {
      presentation.revokedToken(result.record, alreadyRevoked: result.alreadyRevoked)
    }
  }

  static func issueTrustToken(
    name: String, client: TrustTokenClient, expiresIn: Int, output: String, directory: URL,
    json: Bool, streams: MacusStreams, presentation: HumanPresentation, now: Date = Date()
  ) async throws {
    let store = TrustTokenStore(stateDirectory: directory)
    let outputURL = URL(fileURLWithPath: output)
    let expiresAt = now.addingTimeInterval(TimeInterval(expiresIn))
    let summary: TrustTokenSummary
    let reachedAt: [String]
    var clientFingerprint: String?
    switch client {
    case .any(let addresses, let serverCertificate):
      reachedAt = addresses
      summary = try await store.issue(
        name: name, addresses: addresses,
        serverCertificate: URL(fileURLWithPath: serverCertificate), expiresAt: expiresAt,
        output: outputURL, now: now)
    case .certificate(let fingerprint):
      let endpoint = try GatewayEndpoint.discover(stateDirectory: directory)
      guard let server = RemoteServer(endpoint.url) else {
        throw RuntimeError(.invalidConfiguration, "The server endpoint is not an HTTPS address")
      }
      reachedAt = [server.authority]
      clientFingerprint = fingerprint
      summary = try await store.issueBound(
        name: name, addresses: reachedAt, serverFingerprint: endpoint.fingerprint,
        clientFingerprint: fingerprint, expiresAt: expiresAt, output: outputURL, now: now)
    }
    if json {
      var object = summary.jsonObject
      object["output"] = outputURL.path
      object["addresses"] = reachedAt
      if let clientFingerprint {
        object["client_fingerprint"] = clientFingerprint
        object["state_directory"] = directory.path
      }
      streams.writeOutput(try jsonText(["trust_token": object]))
    } else {
      presentation.issuedTrustToken(
        summary, clientFingerprint: clientFingerprint, output: outputURL.path,
        directory: directory)
    }
  }

  static func listTrustTokens(
    directory: URL, json: Bool, streams: MacusStreams, presentation: HumanPresentation,
    now: Date = Date()
  ) async throws {
    let tokens = try await TrustTokenStore(stateDirectory: directory).list()
    if json {
      streams.writeOutput(try jsonText(["trust_tokens": tokens.map(\.jsonObject)]))
    } else {
      presentation.trustTokens(tokens, now: now)
    }
  }

  static func revokeTrustToken(
    id: String, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) async throws {
    let result = try await TrustTokenStore(stateDirectory: directory).revoke(id: id)
    if json {
      streams.writeOutput(
        try jsonText([
          "trust_token": result.record.jsonObject, "already_revoked": result.alreadyRevoked,
          "state_directory": directory.path,
        ]))
    } else {
      presentation.revokedTrustToken(result.record, alreadyRevoked: result.alreadyRevoked)
    }
  }

  static func showConfiguration(
    directory: URL, json: Bool, streams: MacusStreams, presentation: HumanPresentation
  ) throws {
    let store = GatewayConfigurationStore(stateDirectory: directory)
    let (configuration, stored) = try store.show()
    if json {
      var object = configuration.jsonObject
      // A String/NSNull ternary is typed as an optional the JSON writer cannot encode.
      let file: Any = stored ? store.file.path : NSNull()
      object["file"] = file
      streams.writeOutput(try jsonText(["gateway": object]))
    } else {
      presentation.gatewayConfiguration(
        configuration, file: stored ? store.file.path : nil, changed: false)
    }
  }

  static func setConfiguration(
    _ change: GatewayConfigurationChange, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation
  ) throws {
    let store = GatewayConfigurationStore(stateDirectory: directory)
    let configuration = try store.update { change.apply(to: &$0) }
    if json {
      var object = configuration.jsonObject
      object["file"] = store.file.path
      streams.writeOutput(try jsonText(["gateway": object]))
    } else {
      presentation.gatewayConfiguration(configuration, file: store.file.path, changed: true)
    }
  }

  static func resetConfiguration(
    directory: URL, json: Bool, streams: MacusStreams, presentation: HumanPresentation
  ) throws {
    let removed = try GatewayConfigurationStore(stateDirectory: directory).reset()
    if json {
      var object = GatewayConfiguration().jsonObject
      object["file"] = NSNull()
      streams.writeOutput(try jsonText(["gateway": object, "removed": removed]))
    } else {
      presentation.gatewayConfiguration(GatewayConfiguration(), file: nil, changed: removed)
    }
  }

  /// Parses `--expires-in`: a positive count with an `s`, `m`, `h` or `d` suffix, from one
  /// minute to ten years.
  static func expiry(_ raw: String) -> Int? {
    guard let unit = raw.last, let multiplier = ["s": 1, "m": 60, "h": 3_600, "d": 86_400][unit],
      raw.count > 1, raw.count <= 8, raw.dropLast().utf8.allSatisfy({ (48...57).contains($0) }),
      let count = Int(raw.dropLast())
    else { return nil }
    let seconds = count * multiplier
    return (60...(3_650 * 86_400)).contains(seconds) ? seconds : nil
  }
}

/// The fields `macus server config set` changes; others keep their stored values.
struct GatewayConfigurationChange: Sendable, Equatable {
  var bindAddress: String?
  var port: Int?
  var advertisedURL: String?
  var certificateFile: String?
  var keyFile: String?
  var transport: String?

  var isEmpty: Bool { self == GatewayConfigurationChange() }

  func apply(to configuration: inout GatewayConfiguration) {
    if let bindAddress { configuration.bindAddress = bindAddress }
    if let port { configuration.port = port }
    if let advertisedURL { configuration.advertisedURL = advertisedURL }
    if let certificateFile { configuration.certificateFile = certificateFile }
    if let keyFile { configuration.keyFile = keyFile }
    if let transport { configuration.transport = transport }
  }
}

extension HumanPresentation {
  func gatewayConfiguration(_ configuration: GatewayConfiguration, file: String?, changed: Bool) {
    heading(changed ? "Gateway configuration updated" : "Gateway configuration")
    field("Listen", authority(configuration.effectiveBindAddress, configuration.effectivePort))
    field("URL", configuration.effectiveURL)
    if configuration.usesDefaultIdentity {
      field("Identity", "Generated loopback certificate (server/gateway.crt)")
    } else {
      field("Certificate", configuration.certificateFile)
      field("Key", configuration.keyFile)
    }
    field("TLS", configuration.effectiveTransport)
    field("File", file ?? "None (loopback defaults)")
    if changed {
      text("  The Macus server reads this when it next starts; nothing was restarted.\n")
    }
  }

  private func authority(_ host: String, _ port: Int) -> String {
    host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
  }

  func issuedToken(_ token: BearerTokenSummary, output: String, directory: URL) {
    heading("Bearer token issued")
    tokenFields(token)
    field("Token file", output)
    text("  The token was written only to the token file (mode 0600) and is not shown again.\n")
    next([
      shellCommand([
        "macus", "--state-dir", directory.path, "server", "token", "revoke", token.id,
      ])
    ])
  }

  func revokedToken(_ token: BearerTokenSummary, alreadyRevoked: Bool) {
    heading(alreadyRevoked ? "Bearer token was already revoked" : "Bearer token revoked")
    tokenFields(token)
    text("  The Macus server refuses this token from its next request.\n")
  }

  func tokens(_ tokens: [BearerTokenSummary], now: Date) {
    heading("Bearer tokens")
    if tokens.isEmpty {
      text("  No bearer tokens are stored.\n")
      return
    }
    for token in tokens {
      heading("\n" + token.id)
      field("Principal", token.principal)
      field("Scopes", token.scopes.joined(separator: " "))
      field("Status", status(token, now: now))
      field("Created", token.createdAt)
    }
  }

  private func tokenFields(_ token: BearerTokenSummary) {
    heading("\nToken")
    field("ID", token.id)
    field("Principal", token.principal)
    field("Scopes", token.scopes.joined(separator: " "))
    field("Expires", token.expiresAt ?? "Never")
    if let revoked = token.revokedAt { field("Revoked", revoked) }
  }

  private func status(_ token: BearerTokenSummary, now: Date) -> String {
    if let revoked = token.revokedAt { return "Revoked \(revoked)" }
    guard let expires = token.expiresAt else { return "Active, no expiry" }
    let formatter = ISO8601DateFormatter()
    if let date = formatter.date(from: expires), date <= now { return "Expired \(expires)" }
    return "Active until \(expires)"
  }

  func issuedTrustToken(
    _ token: TrustTokenSummary, clientFingerprint: String?, output: String, directory: URL
  ) {
    heading("Trust token issued")
    trustTokenFields(token)
    if let clientFingerprint { field("Client", clientFingerprint) }
    field("Token file", output)
    text("  The token was written only to the token file (mode 0600) and is not shown again.\n")
    if clientFingerprint == nil {
      text("  It enrolls one client certificate once, as an unrestricted gateway client.\n")
    } else {
      text("  It enrolls only that client certificate, once, as an unrestricted gateway client.\n")
    }
    text("  On the client, pass the token from the file to: incus remote add REMOTE TOKEN\n")
    next([
      shellCommand([
        "macus", "--state-dir", directory.path, "server", "trust", "token", "revoke", token.id,
      ])
    ])
  }

  func revokedTrustToken(_ token: TrustTokenSummary, alreadyRevoked: Bool) {
    heading(alreadyRevoked ? "Trust token was already revoked" : "Trust token revoked")
    trustTokenFields(token)
    if token.redeemedAt != nil {
      text(
        "  This token was already redeemed; remove its certificate with incus config trust remove.\n"
      )
    } else {
      text("  The Macus server refuses this token from its next enrollment.\n")
    }
  }

  func trustTokens(_ tokens: [TrustTokenSummary], now: Date) {
    heading("Trust tokens")
    if tokens.isEmpty {
      text("  No trust tokens are stored.\n")
      return
    }
    for token in tokens {
      heading("\n" + token.id)
      field("Name", token.name)
      field("Scope", token.scope.rawValue)
      field("Status", trustStatus(token, now: now))
      field("Created", token.createdAt)
    }
  }

  private func trustTokenFields(_ token: TrustTokenSummary) {
    heading("\nToken")
    field("ID", token.id)
    field("Name", token.name)
    field("Expires", token.expiresAt)
    if let revoked = token.revokedAt { field("Revoked", revoked) }
    if let redeemed = token.redeemedAt { field("Redeemed", redeemed) }
  }

  private func trustStatus(_ token: TrustTokenSummary, now: Date) -> String {
    if let redeemed = token.redeemedAt {
      return "Redeemed \(redeemed) by \(token.redeemedBy ?? "unknown")"
    }
    if let revoked = token.revokedAt { return "Revoked \(revoked)" }
    if let date = GatewayDocument.date(token.expiresAt), date <= now {
      return "Expired \(token.expiresAt)"
    }
    return "Active until \(token.expiresAt)"
  }
}
