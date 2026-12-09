import Foundation
import Macus

/// Opens the server's `/live` socket on `URLSessionWebSocketTask`, through the CLI's pinning
/// delegate: the server must present the certificate published in `endpoint.json`, or the
/// handshake is cancelled before any request byte, so neither credential is sent.
///
/// The bearer credential travels in `Sec-WebSocket-Protocol` as Phoenix's `auth_token` expects
/// (`phoenix, base64url.bearer.phx.<token in standard base64 without padding>`), never in the
/// URL. A client certificate, when given, answers the server's certificate request.
public struct GatewaySocketConnector: ChannelConnector {
  /// The socket path and the only query the server accepts.
  public static let path = "/live/websocket"
  public static let query = "vsn=2.0.0"
  /// Frames larger than this end the connection. An instance snapshot of 4,096 processes is
  /// the largest payload the server sends.
  public static let maximumMessageSize = 16 * 1024 * 1024

  /// The gateway's base URL, as published.
  public let url: URL
  public let pin: GatewayPin
  public let bearer: String?
  public let clientIdentity: URLCredential?
  /// Bounds the handshake and any wait between frames. Heartbeats keep a healthy socket busier.
  public let timeout: TimeInterval

  public init(
    url: URL, pin: GatewayPin, bearer: String?, clientIdentity: URLCredential? = nil,
    timeout: TimeInterval = 75
  ) {
    self.url = url
    self.pin = pin
    self.bearer = bearer
    self.clientIdentity = clientIdentity
    self.timeout = timeout
  }

  /// The published endpoint, with the local credential as the bearer.
  public init(endpoint: GatewayEndpoint, clientIdentity: URLCredential? = nil) {
    self.init(
      url: endpoint.url, pin: GatewayPin(endpoint), bearer: endpoint.token,
      clientIdentity: clientIdentity)
  }

  /// The upgrade request: no credential in the URL, the bearer only in the subprotocol header.
  public func request() -> URLRequest {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    components.scheme = "wss"
    components.path = Self.path
    components.percentEncodedQuery = Self.query
    var request = URLRequest(url: components.url!)
    if let bearer {
      request.setValue(
        "phoenix, base64url.bearer.phx.\(Self.encoded(bearer))",
        forHTTPHeaderField: "Sec-WebSocket-Protocol")
    }
    return request
  }

  /// Standard base64 without padding, as Phoenix decodes the token despite its prefix.
  static func encoded(_ token: String) -> String {
    var text = Data(token.utf8).base64EncodedString()
    while text.hasSuffix("=") { text.removeLast() }
    return text
  }

  public func connect() async throws(ChannelFailure) -> any ChannelConnection {
    let configuration = HTTPSGatewayClient.sessionConfiguration(timeout: timeout)
    // The socket lives as long as the server keeps it; only the idle bound applies.
    configuration.timeoutIntervalForResource = 365 * 86_400
    let delegate = SocketDelegate(
      pinned: PinnedGatewayDelegate(pin: pin, clientIdentity: clientIdentity))
    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    let task = session.webSocketTask(with: request())
    task.maximumMessageSize = Self.maximumMessageSize
    let socket = GatewaySocket(session: session, task: task)
    do {
      try await delegate.open(task)
    } catch {
      socket.close()
      throw Self.failure(error, task: task, pinned: delegate.pinned)
    }
    return socket
  }

  static func failure(
    _ error: any Error, task: URLSessionTask, pinned: PinnedGatewayDelegate
  ) -> ChannelFailure {
    if error is CancellationError {
      return ChannelFailure(.closed, "The connection attempt was cancelled")
    }
    if pinned.refusedServer {
      return ChannelFailure(
        .certificateMismatch,
        "The server did not present the certificate published in endpoint.json")
    }
    if let response = task.response as? HTTPURLResponse {
      let status = response.statusCode
      if status == 401 || status == 403 {
        return ChannelFailure(.refused, "The server refused the credentials", status: status)
      }
      return ChannelFailure(
        .unavailable, "The server answered the upgrade with HTTP \(status)", status: status)
    }
    return ChannelFailure(.unreachable, error.localizedDescription)
  }
}

/// One open `/live` socket.
final class GatewaySocket: ChannelConnection, @unchecked Sendable {
  // Both are thread-safe; they are only read after initialization.
  private let session: URLSession
  private let task: URLSessionWebSocketTask

  init(session: URLSession, task: URLSessionWebSocketTask) {
    self.session = session
    self.task = task
  }

  func send(_ text: String) async throws(ChannelFailure) {
    do {
      try await task.send(.string(text))
    } catch {
      throw ChannelFailure(.closed, error.localizedDescription)
    }
  }

  func receive() async throws(ChannelFailure) -> String {
    let message: URLSessionWebSocketTask.Message
    do {
      message = try await task.receive()
    } catch {
      throw ChannelFailure(.closed, closeReason(error))
    }
    guard case .string(let text) = message else {
      throw ChannelFailure(.protocolError, "The server sent a binary frame")
    }
    return text
  }

  func close() {
    task.cancel(with: .normalClosure, reason: nil)
    session.invalidateAndCancel()
  }

  private func closeReason(_ error: any Error) -> String {
    task.closeCode == .invalid
      ? error.localizedDescription : "The server closed the socket (\(task.closeCode.rawValue))"
  }
}

/// The pinning delegate's challenge and redirect handling, plus the WebSocket open and close
/// callbacks `connect()` waits on.
final class SocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
  let pinned: PinnedGatewayDelegate
  private let lock = NSLock()
  private var waiter: CheckedContinuation<Void, any Error>?
  private var outcome: Result<Void, any Error>?

  init(pinned: PinnedGatewayDelegate) { self.pinned = pinned }

  /// Resumes `task` and returns once the server has accepted the upgrade. Cancelling the
  /// calling task ends the wait and cancels the upgrade, wherever the handshake has got to.
  func open(_ task: URLSessionWebSocketTask) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let done: Result<Void, any Error>? = lock.withLock {
          if outcome == nil { waiter = continuation }
          return outcome
        }
        if let done { continuation.resume(with: done) } else { task.resume() }
      }
    } onCancel: {
      finish(.failure(CancellationError()))
      task.cancel()
    }
  }

  private func finish(_ result: Result<Void, any Error>) {
    let waiting: CheckedContinuation<Void, any Error>? = lock.withLock {
      guard outcome == nil else { return nil }
      outcome = result
      defer { waiter = nil }
      return waiter
    }
    waiting?.resume(with: result)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    pinned.urlSession(
      session, task: task, didReceive: challenge, completionHandler: completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    finish(.success(()))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    finish(.failure(error ?? URLError(.networkConnectionLost)))
  }
}
