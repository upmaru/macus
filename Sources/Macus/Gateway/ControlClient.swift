import Darwin
import Foundation

/// The owner's client of the Macus server's control socket, `<state-dir>/server/control.sock`.
///
/// The server owns bearer tokens, trust tokens and the Docker engine record in its store
/// (`server/macus.db`); `macus` administers them only through this socket. The socket is
/// owner-private, the server closes connections from any other user before reading, and
/// `UnixHTTPClient` refuses a socket or peer that does not belong to this user. Responses never
/// carry a secret except a newly issued token, once.
///
/// When no server serves the state, every request fails with the server-not-running message and
/// changes nothing.
public struct ControlClient: Sendable {
  public let stateDirectory: URL
  let transport: any LocalHTTPTransport
  let timeout: Int

  public init(
    stateDirectory: URL, transport: any LocalHTTPTransport = UnixHTTPClient(), timeout: Int = 30
  ) {
    self.stateDirectory = stateDirectory.standardizedFileURL
    self.transport = transport
    self.timeout = timeout
  }

  public var socket: URL {
    stateDirectory.appendingPathComponent("server/control.sock")
  }

  /// What a command says when no server answers on the control socket.
  public var notRunning: RuntimeError {
    RuntimeError(
      .unavailable,
      "The Macus server is not running for \(stateDirectory.path), so its store cannot be changed or read. Start it with macus start, then retry; nothing was changed."
    )
  }

  /// One control request. `body` is sent as JSON; the decoded response object is returned for
  /// a 2xx status, and a `RuntimeError` named by the server's error otherwise.
  func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws
    -> [String: Any]
  {
    let data: Data
    do {
      data =
        try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        ?? Data()
    } catch {
      throw RuntimeError(.invalidRequest, "Cannot encode the control request")
    }
    let response: LocalHTTPResponse
    do {
      response = try await transport.request(
        socket: socket, method: method, path: path, body: data, timeout: timeout)
    } catch let error as RuntimeError where error.code == .unavailable {
      throw notRunning
    } catch let error as RuntimeError where error.code == .io {
      // The server closed the connection without a response.
      throw notRunning
    }
    let object = try? jsonObject(response.body)
    guard (200...299).contains(response.status) else {
      throw Self.failure(status: response.status, object: object)
    }
    guard let object else {
      throw RuntimeError(.io, "The Macus server returned a malformed control response")
    }
    return object
  }

  static func failure(status: Int, object: [String: Any]?) -> RuntimeError {
    let error = object?["error"] as? [String: Any]
    let message = terminalSafe(
      jsonString(error?["message"]) ?? "The control request failed with HTTP \(status)")
    let code: RuntimeError.Code =
      switch jsonString(error?["code"]) {
      case "invalid_request": .invalidRequest
      case "not_found": .notFound
      case "conflict": .conflict
      case "store_unavailable": .unavailable
      default: status == 503 ? .unavailable : .io
      }
    return RuntimeError(code, message)
  }

  /// The Docker engine record the server stores, or nil when none was set up.
  func dockerEngine() async throws -> [String: Any]? {
    try await request("GET", "/control/docker")["engine"] as? [String: Any]
  }
}
