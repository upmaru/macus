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

  func generate(runner: any LocalCommandRunner, timeout: () throws -> Int) async throws -> (
    identity: URLCredential, fingerprint: String
  ) {
    let result = try await runner.run(
      executable: "/usr/bin/openssl",
      arguments: [
        "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:secp384r1", "-nodes",
        "-pkeyopt", "ec_param_enc:named_curve", "-sha384", "-keyout", key.path, "-out",
        certificate.path, "-days", "3650", "-subj", "/CN=Macus Docker",
        "-addext", "extendedKeyUsage=clientAuth",
      ], environment: ["PATH": "/usr/bin:/bin"], timeout: try timeout(), input: Data())
    guard result.status == 0, chmod(key.path, 0o600) == 0, chmod(certificate.path, 0o600) == 0,
      try GatewayEndpoint.readPrivate(key) != nil,
      let certData = try GatewayEndpoint.readPrivate(certificate),
      let certificate = pemCertificate(String(decoding: certData, as: UTF8.self)),
      SecCertificateCopyKey(certificate) != nil
    else { throw RuntimeError(.io, "Cannot generate the Macus Docker client certificate") }

    // Import an in-memory PKCS#12 envelope. Nothing is persisted in the user's keychain.
    let password = GatewayDocument.randomHex(bytes: 16)
    let bundle = try await runner.run(
      executable: "/usr/bin/openssl",
      arguments: [
        "pkcs12", "-export", "-inkey", key.path, "-in", self.certificate.path, "-passout", "stdin",
        "-certpbe", "PBE-SHA1-3DES", "-keypbe", "PBE-SHA1-3DES", "-macalg", "sha1",
      ], environment: ["PATH": "/usr/bin:/bin"], timeout: try timeout(),
      input: Data((password + "\n").utf8))
    let options: [String: Any] = [
      kSecImportExportPassphrase as String: password,
      kSecImportToMemoryOnly as String: true,
    ]
    var items: CFArray?
    guard bundle.status == 0,
      SecPKCS12Import(bundle.stdout as CFData, options as CFDictionary, &items) == errSecSuccess,
      let item = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String],
      CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID()
    else { throw RuntimeError(.io, "Cannot load the Macus Docker client identity") }
    let identity = item as! SecIdentity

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
