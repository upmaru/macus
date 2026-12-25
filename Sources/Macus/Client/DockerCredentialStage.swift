import CryptoKit
import Darwin
import Foundation
import Security

struct DockerCredentialStage: Sendable {
  let directory: URL
  var ca: URL { directory.appendingPathComponent("ca.pem") }
  var certificate: URL { directory.appendingPathComponent("cert.pem") }
  var key: URL { directory.appendingPathComponent("key.pem") }
  var previous: URL { directory.appendingPathComponent("previous", isDirectory: true) }

  init() throws {
    // Fixed path components keep the Docker CLI's comma-separated endpoint argument unambiguous.
    let url = URL(
      fileURLWithPath: "/private/tmp/macus-docker-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    directory = url
  }

  /// Creates a self-signed client certificate and its identity, held in memory only.
  ///
  /// The key comes from CryptoKit because macOS's openssl drops the leading zero byte that one
  /// P-384 key in 256 starts with, and SecPKCS12Import then succeeds without an identity.
  func generate(
    key privateKey: P384.Signing.PrivateKey = P384.Signing.PrivateKey(),
    runner: any LocalCommandRunner, timeout: () throws -> Int
  ) async throws -> (identity: URLCredential, fingerprint: String) {
    try GatewayDocument.writeExclusive(Data((privateKey.pemRepresentation + "\n").utf8), to: key)
    let result = try await runner.run(
      executable: "/usr/bin/openssl",
      arguments: [
        "req", "-x509", "-new", "-key", key.path, "-sha384", "-out", certificate.path,
        "-days", "3650", "-subj", "/CN=Macus Docker", "-addext", "extendedKeyUsage=clientAuth",
      ], environment: ["PATH": "/usr/bin:/bin"], timeout: try timeout(), input: Data())
    guard result.status == 0 else {
      throw RuntimeError(
        .io,
        "Cannot generate the Macus Docker client certificate: openssl exited with status \(result.status)"
      )
    }
    guard chmod(certificate.path, 0o600) == 0,
      let certData = try GatewayEndpoint.readPrivate(certificate),
      let certificate = pemCertificate(String(decoding: certData, as: UTF8.self))
    else { throw RuntimeError(.io, "Cannot read the generated Macus Docker client certificate") }

    // Nothing is persisted in the user's keychain.
    var failure: Unmanaged<CFError>?
    guard
      let secKey = SecKeyCreateWithData(
        privateKey.x963Representation as CFData,
        [
          kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
          kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary, &failure)
    else {
      let status = failure.map { CFErrorGetCode($0.takeRetainedValue()) } ?? 0
      throw RuntimeError(.io, "Cannot load the Macus Docker client key: Security error \(status)")
    }
    guard let identity = SecIdentityCreate(nil, certificate, secKey) else {
      throw RuntimeError(.io, "The Macus Docker client certificate does not match its key")
    }

    return (
      URLCredential(identity: identity, certificates: nil, persistence: .none),
      HTTPSGatewayClient.fingerprint(certificate)
    )
  }

  /// Keep the original files outside the staging directory if Docker cannot restore them.
  func retainPrevious() throws -> URL {
    let recovery = URL(
      fileURLWithPath: "/private/tmp/macus-docker-recovery-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.moveItem(at: previous, to: recovery)
    return recovery
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: directory)
  }
}
