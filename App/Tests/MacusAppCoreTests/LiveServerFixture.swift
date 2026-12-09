import CryptoKit
import Foundation
import Network
import Security

/// A self-signed RSA identity held in memory only (never in a keychain), and its DER
/// certificate.
struct TestIdentity: @unchecked Sendable {
  let identity: SecIdentity
  let certificate: Data
  var fingerprint: String {
    SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
  }
  var credential: URLCredential {
    URLCredential(identity: identity, certificates: nil, persistence: .none)
  }

  static func make(_ name: String) throws -> TestIdentity {
    let directory = URL(
      fileURLWithPath: "/private/tmp/macus-app-id-\(UUID().uuidString.prefix(8))",
      isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = directory.appendingPathComponent("key.pem").path
    let cert = directory.appendingPathComponent("cert.pem").path
    let p12 = directory.appendingPathComponent("id.p12").path
    try openssl([
      "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "2",
      "-subj", "/CN=\(name)", "-addext", "subjectAltName=IP:127.0.0.1",
    ])
    try openssl([
      "pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12, "-passout", "pass:macus",
      "-certpbe", "PBE-SHA1-3DES", "-keypbe", "PBE-SHA1-3DES", "-macalg", "sha1",
    ])
    var items: CFArray?
    let options: [String: Any] = [
      kSecImportExportPassphrase as String: "macus", kSecImportToMemoryOnly as String: true,
    ]
    guard
      SecPKCS12Import(
        try Data(contentsOf: URL(fileURLWithPath: p12)) as CFData, options as CFDictionary,
        &items) == errSecSuccess,
      let value = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String]
    else { throw CocoaError(.fileReadCorruptFile) }
    let identity = value as! SecIdentity
    var certificate: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate
    else { throw CocoaError(.fileReadCorruptFile) }
    return TestIdentity(
      identity: identity, certificate: SecCertificateCopyData(certificate) as Data)
  }

  private static func openssl(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
  }
}

/// A local TLS 1.3 server standing in for the gateway's `/live` socket.
///
/// In `.channels` mode it accepts the WebSocket upgrade with the `phoenix` subprotocol and plays
/// the server's side of a recording. In `.respond` mode it reads one HTTP request and answers
/// it with fixed bytes. In `.stall` mode it reads the request and never answers. Each way it
/// records what reached it after the TLS handshake.
final class LiveServerFixture: @unchecked Sendable {
  enum Mode {
    case channels(RecordedPeer)
    case respond(String)
    case stall
  }

  struct Upgrade {
    let subprotocols: [String]
    let headers: [String: String]
  }

  let identity: TestIdentity
  private(set) var port: UInt16 = 0
  private var listener: NWListener!
  private let queue = DispatchQueue(label: "macus.app.test.live")
  private let lock = NSLock()
  private var upgradeLog: [Upgrade] = []
  private var requestLog: [String] = []
  private var bytes = 0
  private var clientLog: [String] = []
  private var accepted = 0
  private var ended = 0

  var url: URL { URL(string: "https://127.0.0.1:\(port)")! }
  /// WebSocket upgrades that reached the server.
  var upgrades: [Upgrade] { lock.withLock { upgradeLog } }
  /// Raw HTTP requests read in `.respond` mode.
  var requests: [String] { lock.withLock { requestLog } }
  /// Application bytes received in `.respond` mode.
  var received: Int { lock.withLock { bytes } }
  /// Fingerprints of client certificates presented.
  var clientCertificates: [String] { lock.withLock { clientLog } }
  /// TCP connections accepted.
  var connections: Int { lock.withLock { accepted } }
  /// Connections the client closed while the server was still reading.
  var closed: Int { lock.withLock { ended } }

  init(_ mode: Mode, requestClientCertificate: Bool = false) throws {
    identity = try TestIdentity.make("127.0.0.1")
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_local_identity(options, sec_identity_create(identity.identity)!)
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    if requestClientCertificate {
      sec_protocol_options_set_peer_authentication_required(options, true)
    }
    let lock = self.lock
    sec_protocol_options_set_verify_block(
      options,
      { [weak self] _, peer, completion in
        let trust = sec_trust_copy_ref(peer).takeRetainedValue()
        if let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
          let der = SecCertificateCopyData(leaf) as Data
          let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
          lock.withLock { self?.clientLog.append(fingerprint) }
        }
        completion(true)
      }, queue)

    let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    switch mode {
    case .channels:
      let websocket = NWProtocolWebSocket.Options()
      websocket.autoReplyPing = true
      websocket.setClientRequestHandler(queue) { [weak self] subprotocols, headers in
        var fields: [String: String] = [:]
        for (name, value) in headers { fields[name.lowercased()] = value }
        lock.withLock {
          self?.upgradeLog.append(
            Upgrade(
              subprotocols: subprotocols.map { $0.trimmingCharacters(in: .whitespaces) },
              headers: fields))
        }
        return NWProtocolWebSocket.Response(
          status: .accept, subprotocol: subprotocols.contains("phoenix") ? "phoenix" : nil)
      }
      parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
    case .respond, .stall:
      break
    }
    listener = try NWListener(using: parameters)
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      if case .ready = state { ready.signal() }
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { return }
      self.lock.withLock { self.accepted += 1 }
      connection.start(queue: self.queue)
      switch mode {
      case .channels(let peer): self.serve(connection, peer)
      case .respond(let response): self.respond(connection, response, Data())
      case .stall: self.respond(connection, nil, Data())
      }
    }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
      throw CocoaError(.featureUnsupported)
    }
    self.port = port
  }

  func stop() { listener.cancel() }

  private func serve(_ connection: NWConnection, _ peer: RecordedPeer) {
    connection.receiveMessage { [weak self] content, context, _, error in
      guard let self, error == nil else { return connection.cancel() }
      let metadata =
        context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
        as? NWProtocolWebSocket.Metadata
      if metadata?.opcode == .text, let content {
        for frame in peer.answer(String(decoding: content, as: UTF8.self)) {
          let reply = NWProtocolWebSocket.Metadata(opcode: .text)
          connection.send(
            content: Data(frame.utf8),
            contentContext: NWConnection.ContentContext(identifier: "text", metadata: [reply]),
            isComplete: true, completion: .contentProcessed { _ in })
        }
      }
      if metadata?.opcode == .close { return connection.cancel() }
      self.serve(connection, peer)
    }
  }

  /// Reads one request and sends `response`, or with no response keeps reading until the
  /// client goes away.
  private func respond(
    _ connection: NWConnection, _ response: String?, _ buffer: Data, logged: Bool = false
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
      [weak self] data, _, complete, error in
      guard let self else { return }
      var buffer = buffer
      if let data {
        buffer.append(data)
        self.lock.withLock { self.bytes += data.count }
      }
      var logged = logged
      if !logged, let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        self.lock.withLock { self.requestLog.append(head) }
        logged = true
      }
      if logged, let response {
        connection.send(
          content: Data(response.utf8), isComplete: true,
          completion: .contentProcessed { _ in connection.cancel() })
      } else if complete || error != nil {
        if response == nil { self.lock.withLock { self.ended += 1 } }
        connection.cancel()
      } else {
        self.respond(connection, response, buffer, logged: logged)
      }
    }
  }
}
