import Foundation

/// One message on its way to the gateway: one `POST /mcp` on a connection of its own, pinned and
/// limited like every request of the CLI, and never sent again.
///
/// Each reply message goes to `reply` as it arrives. `finished` is called once, after the last
/// one, with why the request has no answer, or nil.
final class MCPExchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  /// The gateway answers or ends every call sooner than this. Its longest is a command's 300
  /// seconds and a little more.
  static let idleTimeout: TimeInterval = 400
  /// The same for `server/discover`, which the gateway answers at once. An agent that gets no
  /// answer to it may take the server for one with an earlier MCP version, and remember that.
  /// Claude Code waits at most 3 seconds.
  static let discoverTimeout: TimeInterval = 2
  static let maximumReply = HTTPSGatewayClient.maximumResponseBody

  private let request: MCPRequestID?
  private let server: String
  private let pinned: PinnedGatewayDelegate
  private let reply: @Sendable (Data) -> Void
  private let finished: @Sendable (MCPFailure?) -> Void
  private let lock = NSLock()
  // Guarded by `lock`: `cancel()` may come from any thread.
  private var task: URLSessionDataTask?
  private var cancelled = false
  // Only the session's serial delegate queue uses the rest.
  private var status = 0
  /// The events of a streamed reply; nil for any other reply, which `body` collects.
  private var events: MCPEventStream?
  private var body = Data()
  private var answered = false
  private var failure: MCPFailure?

  init(
    request: MCPRequestID?, server: URL, fingerprint: String,
    reply: @escaping @Sendable (Data) -> Void,
    finished: @escaping @Sendable (MCPFailure?) -> Void
  ) {
    self.request = request
    self.server = server.absoluteString
    pinned = PinnedGatewayDelegate(pin: GatewayPin(fingerprint: fingerprint))
    self.reply = reply
    self.finished = finished
  }

  func start(_ message: MCPMessage, token: String) {
    guard let url = URL(string: server + "/mcp") else {
      finished(unavailable("The address in endpoint.json is not usable.", dispatched: false))
      return
    }
    var post = URLRequest(url: url)
    post.httpMethod = "POST"
    post.httpBody = message.body
    let timeout = message.method == "server/discover" ? Self.discoverTimeout : Self.idleTimeout
    post.timeoutInterval = timeout
    for (name, value) in message.headers { post.setValue(value, forHTTPHeaderField: name) }
    post.setValue("application/json", forHTTPHeaderField: "Content-Type")
    post.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    post.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

    let configuration = HTTPSGatewayClient.sessionConfiguration(timeout: timeout)
    // A stream may last as long as the agent does. Only silence ends it.
    configuration.timeoutIntervalForResource = 365 * 86_400
    let started = lock.withLock {
      guard !cancelled else { return false }
      let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
      let task = session.dataTask(with: post)
      task.resume()
      session.finishTasksAndInvalidate()
      self.task = task
      return true
    }
    if !started { finished(nil) }
  }

  /// Closes the connection, which tells the gateway to stop working on the request. Nothing more
  /// is passed to `reply`.
  func cancel() {
    let task = lock.withLock {
      cancelled = true
      return self.task
    }
    task?.cancel()
  }

  private var isCancelled: Bool { lock.withLock { cancelled } }

  // MARK: Session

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
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let http = response as? HTTPURLResponse
    status = http?.statusCode ?? 0
    let type = http?.value(forHTTPHeaderField: "Content-Type")?
      .split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
    if type == "text/event-stream", (200...299).contains(status) { events = MCPEventStream() }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard failure == nil, !isCancelled else { return }
    if events != nil {
      for event in events?.append(data) ?? [] { pass(event) }
    } else {
      body.append(data)
    }
    if (events?.pending ?? body.count) > Self.maximumReply {
      failure = unavailable("The Macus server sent a message over 16 MiB.", dispatched: true)
      dataTask.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    if isCancelled {
      finished(nil)
      return
    }
    var failure = self.failure
    if failure == nil, status == 401 {
      failure = MCPFailure(
        kind: .tokenInvalid, message: "The Macus server refused the token.", dispatched: false)
    } else if failure == nil, let error {
      failure = describe(error, sent: task.countOfBytesSent > 0)
    } else if failure == nil, events == nil {
      pass(body)
    }
    if failure == nil, request == nil, !(200...299).contains(status) {
      failure = unavailable(
        "The Macus server refused a notification (HTTP \(status)).", dispatched: false)
    } else if failure == nil, request != nil, !answered {
      failure = unavailable(
        "The Macus server gave no usable answer (HTTP \(status)).", dispatched: true)
    }
    finished(answered ? nil : failure)
  }

  // MARK: Replies

  private func pass(_ data: Data) {
    // Nothing follows an answer, and a cancelled request gets none.
    guard request != nil, !answered, !isCancelled, let message = MCPReply(data, request: request)
    else { return }
    answered = message.answers
    reply(message.line)
  }

  private func describe(_ error: any Error, sent: Bool) -> MCPFailure {
    if pinned.refusedServer {
      return unavailable(
        "The server at \(server) did not present the certificate recorded in endpoint.json. Nothing was sent.",
        dispatched: false)
    }
    switch (error as? URLError)?.code {
    case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .dnsLookupFailed,
      .secureConnectionFailed:
      guard !sent else { break }
      return unavailable(
        "\(HTTPSGatewayClient.cannotConnect) at \(server). Run macus start, then try again.",
        dispatched: false)
    case .timedOut:
      return unavailable(
        "The Macus server at \(server) did not answer in time. The request may have run.",
        dispatched: true)
    default: break
    }
    return unavailable(
      "The connection to the Macus server at \(server) ended before it answered. The request may have run.",
      dispatched: true)
  }

  private func unavailable(_ message: String, dispatched: Bool) -> MCPFailure {
    MCPFailure(kind: .macusUnavailable, message: message, dispatched: dispatched)
  }
}
