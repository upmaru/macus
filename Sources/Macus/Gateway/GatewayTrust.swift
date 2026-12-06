import Foundation
import Security

/// Read-only view of the gateway's client-certificate trust store, which only the Macus server
/// writes (`Macus.Proxy.Trust`). Each certificate holds one scope, and the scope is the file:
/// `<state-dir>/server/trusted-certificates.json` for `incus` and
/// `trusted-docker-certificates.json` for `docker`. `macus client setup` reads it to choose how
/// to register a client whose certificate the gateway may already trust, and a client such as
/// the Macus app reads it to name callers. Nothing here creates or changes trust.
public struct GatewayTrust: Sendable {
  static let maxEntries = 1_024

  let document: GatewayDocument

  init(stateDirectory: URL, scope: GatewayScope = .incus) {
    document = GatewayDocument(
      stateDirectory: stateDirectory.standardizedFileURL,
      name: scope == .docker ? "trusted-docker-certificates" : "trusted-certificates",
      label: "gateway trust store", collection: "certificates", maxRecords: Self.maxEntries,
      isRecord: Self.isRecord, idKey: "fingerprint")
  }

  /// The server's record check (`Macus.Proxy.Trust.entry?/1`): every field present, a `client`
  /// type, a UTC creation time, bounded strings and no restriction or project. A store with any
  /// other record is malformed, and the server then trusts no certificate at all.
  @Sendable static func isRecord(_ record: [String: Any]) -> Bool {
    func text(_ key: String, max: Int) -> Bool {
      (record[key] as? String).map { $0.utf8.count <= max } ?? false
    }
    return GatewayDocument.isHex64(record["fingerprint"]) && text("name", max: 255)
      && record["type"] as? String == "client" && text("certificate", max: 65_536)
      && text("description", max: 4_096) && GatewayDocument.isTimestamp(record["created_at"])
      && (record["restricted"] == nil || record["restricted"] as? Bool == false)
      && (record["projects"] == nil || (record["projects"] as? [Any])?.isEmpty == true)
  }

  /// Whether the gateway trusts the certificate with SHA-256 `fingerprint`. An absent store
  /// trusts nothing; an unsafe or malformed one is refused, as the server refuses it.
  func trusts(_ fingerprint: String) throws -> Bool {
    try document.existingRecords().contains { $0["fingerprint"] as? String == fingerprint }
  }
}

extension GatewayTrust {
  /// One enrolled client certificate and the scope its trust file grants.
  public struct Entry: Sendable, Equatable {
    /// Lowercase hex SHA-256 of the certificate (DER).
    public let fingerprint: String
    public let name: String
    public let scope: GatewayScope
    public let description: String
    /// ISO 8601 UTC, as the server wrote it.
    public let createdAt: String
  }

  /// Every certificate in both trust files, `incus` first, each with its scope. Absent files
  /// trust nothing. A file that is unsafe or holds a record the server would refuse is refused,
  /// and so is a fingerprint in both files, because the server then trusts no certificate at all.
  /// A caller therefore never sees a list of callers the gateway does not actually accept.
  public static func entries(stateDirectory: URL) throws -> [Entry] {
    var entries: [Entry] = []
    var seen = Set<String>()
    for scope in [GatewayScope.incus, .docker] {
      for record in try GatewayTrust(stateDirectory: stateDirectory, scope: scope).document
        .existingRecords()
      {
        guard let fingerprint = record["fingerprint"] as? String,
          let name = record["name"] as? String, let description = record["description"] as? String,
          let createdAt = record["created_at"] as? String
        else { continue }
        guard seen.insert(fingerprint).inserted else {
          throw RuntimeError(
            .invalidConfiguration,
            "The gateway trust store lists a certificate under both scopes, so the gateway trusts no certificate; nothing was read"
          )
        }
        entries.append(
          Entry(
            fingerprint: fingerprint, name: name, scope: scope, description: description,
            createdAt: createdAt))
      }
    }
    return entries
  }

  /// The trust entry for the certificate with SHA-256 `fingerprint`, with its scope, or `nil`
  /// when neither trust file holds it.
  public static func entry(fingerprint: String, stateDirectory: URL) throws -> Entry? {
    try entries(stateDirectory: stateDirectory).first { $0.fingerprint == fingerprint }
  }
}

/// The lowercase hex SHA-256 of the DER certificate in `pem`, which must hold exactly one valid
/// certificate.
func pemCertificateFingerprint(_ pem: String) -> String? {
  pemCertificate(pem).map(HTTPSGatewayClient.fingerprint)
}

func pemCertificate(_ pem: String) -> SecCertificate? {
  let blocks = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
  guard blocks.count == 1, let block = blocks.first,
    let end = block.range(of: "-----END CERTIFICATE-----"),
    let der = Data(
      base64Encoded: String(block[..<end.lowerBound]), options: .ignoreUnknownCharacters)
  else { return nil }
  return SecCertificateCreateWithData(nil, der as CFData)
}
