import Darwin
import Foundation

/// The file that holds an agent's bearer token.
struct MCPTokenFile: Sendable {
  static let maximumSize = 4_096

  let path: String

  /// Reads the token. Refuses anything but a regular file of this user with mode 0600, and never
  /// follows a link, so a token that others could read or replace is not used.
  func read() throws(RuntimeError) -> String {
    let name = terminalSafe(path)
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else {
      switch errno {
      case ENOENT: throw RuntimeError(.notFound, "The token file \(name) does not exist")
      case ELOOP:
        throw RuntimeError(
          .invalidConfiguration, "The token file \(name) is a link. Name the file itself")
      default: throw RuntimeError(.io, "Cannot open the token file \(name)")
      }
    }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw RuntimeError(.invalidConfiguration, "The token file \(name) is not a regular file")
    }
    guard info.st_uid == getuid() else {
      throw RuntimeError(.invalidConfiguration, "The token file \(name) belongs to another user")
    }
    let mode = info.st_mode & 0o7777
    guard mode == 0o600 else {
      throw RuntimeError(
        .invalidConfiguration,
        "The token file \(name) has mode \(String(format: "%04o", Int(mode))). It must be 0600, so that only you can read it"
      )
    }
    var bytes = [UInt8](repeating: 0, count: Self.maximumSize + 1)
    var size = 0
    while size < bytes.count {
      let count = bytes.withUnsafeMutableBytes {
        Darwin.read(descriptor, $0.baseAddress! + size, $0.count - size)
      }
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw RuntimeError(.io, "Cannot read the token file \(name)") }
      if count == 0 { break }
      size += count
    }
    let token = String(decoding: bytes[..<size], as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    // Only what a header can carry. The server checks the token itself.
    guard size <= Self.maximumSize, !token.isEmpty,
      token.utf8.allSatisfy({ (33...126).contains($0) })
    else {
      throw RuntimeError(.invalidConfiguration, "The token file \(name) does not hold a token")
    }
    return token
  }
}

/// `macus mcp`: MCP over stdio for an agent, and `POST /mcp` to the gateway for each message.
///
/// It is a transport and nothing more. It adds no tools, changes no message and sends none twice.
/// The endpoint and the token are read again for each message, so a restarted server and a
/// replaced token need no new bridge. Diagnostics never hold a message, a token or an ID.
///
/// MCP cancels in a different way on each transport. On stdio the client sends
/// `notifications/cancelled`; over Streamable HTTP it closes the request's connection. The bridge
/// therefore closes the connection of a request that the agent cancels, and doesn't forward the
/// notification, which the gateway would refuse.
final class MCPBridge: @unchecked Sendable {
  /// How many messages the gateway works on at once.
  static let maximumRequests = 8
  /// How many more are kept until one of those is done. The next is refused: a reader that waited
  /// for room could not see the agent cancel a request.
  static let maximumWaiting = 64
  /// How much of a line is kept to find the ID of a message that is too large to send.
  static let maximumLine = 16 * 1024 * 1024
  /// How much output waits for the agent before the gateway's replies have to wait too.
  static let maximumOutput = 16 * 1024 * 1024
  /// How long the answers already made have to reach an agent that closed its end.
  static let drainTime: TimeInterval = 1

  private let stateDirectory: URL
  private let tokenFile: MCPTokenFile
  private let input: Int32
  private let output: Int32
  private let diagnose: @Sendable (String) -> Void

  // Guarded by `condition`.
  private let condition = NSCondition()
  private var waiting: [MCPMessage] = []
  private var running: [Int: (id: MCPRequestID?, exchange: MCPExchange)] = [:]
  private var next = 0
  private var stopped = false
  private var lastDiagnostic = ""
  private var outgoing: [Data] = []
  private var outgoingSize = 0

  private let wakeRead: Int32
  private let wakeWrite: Int32

  init(
    stateDirectory: URL, tokenFile: MCPTokenFile, input: Int32 = STDIN_FILENO,
    output: Int32 = STDOUT_FILENO, diagnose: @escaping @Sendable (String) -> Void
  ) throws {
    self.stateDirectory = stateDirectory
    self.tokenFile = tokenFile
    self.input = input
    self.output = output
    self.diagnose = diagnose
    var ends: [Int32] = [-1, -1]
    guard pipe(&ends) == 0 else { throw RuntimeError(.io, "Cannot create a pipe") }
    (wakeRead, wakeWrite) = (ends[0], ends[1])
  }

  deinit {
    close(wakeRead)
    close(wakeWrite)
  }

  /// Serves until the agent closes either end. Requests still running are closed then, which
  /// makes the gateway stop them. Returns at most `drainTime` later.
  func run() async {
    // An agent that has gone must end the bridge, not kill it in the middle of its own cleanup.
    _ = fcntl(output, F_SETNOSIGPIPE, 1)
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // Two threads, so that an agent that reads nothing cannot keep its own messages, or the
        // end of its input, from being seen.
        start("macus.mcp.input") { [self] in
          readLines()
          stop()
        }
        start("macus.mcp.output") { [self] in
          writeLines()
          stop()
          continuation.resume()
        }
      }
    } onCancel: {
      stop()
    }
  }

  private func start(_ name: String, _ body: @escaping @Sendable () -> Void) {
    let thread = Thread(block: body)
    thread.name = name
    thread.start()
  }

  private func stop() {
    let exchanges = condition.withLock {
      stopped = true
      waiting = []
      defer { running = [:] }
      condition.broadcast()
      return running.values.map(\.exchange)
    }
    for exchange in exchanges { exchange.cancel() }
    var byte: UInt8 = 0
    _ = Darwin.write(wakeWrite, &byte, 1)
  }

  private var isStopped: Bool { condition.withLock { stopped } }

  // MARK: Input

  private func readLines() {
    var line = Data()
    var size = 0
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while !isStopped {
      var ready = [
        pollfd(fd: input, events: Int16(POLLIN), revents: 0),
        pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
      ]
      if poll(&ready, 2, -1) < 0 {
        if errno == EINTR { continue }
        return
      }
      if ready[1].revents != 0 { return }
      let count = read(input, &buffer, buffer.count)
      if count < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        return
      }
      // A last line without its line break is not a whole message.
      if count == 0 { return }
      var rest = buffer[..<count]
      while let end = rest.firstIndex(of: 10) {
        size += end - rest.startIndex
        if size <= Self.maximumLine { line.append(contentsOf: rest[..<end]) }
        receive(line, size: size)
        line = Data()
        size = 0
        rest = rest[(end + 1)...]
      }
      size += rest.count
      if size <= Self.maximumLine { line.append(contentsOf: rest) } else { line = Data() }
    }
  }

  private func receive(_ line: Data, size: Int) {
    guard size <= Self.maximumLine else {
      write(MCPReply.error(id: nil, Self.tooLarge))
      return
    }
    guard line.contains(where: { $0 != 32 && $0 != 9 && $0 != 13 }) else { return }
    let message: MCPMessage
    do {
      message = try MCPMessage(line: line)
    } catch .notJSON {
      write(
        MCPReply.error(
          id: nil, MCPFailure(kind: .parseError, message: "The line is not JSON in UTF-8.")))
      return
    } catch {
      write(
        MCPReply.error(
          id: nil,
          MCPFailure(kind: .invalidMessage, message: "A message must be one JSON object.")))
      return
    }
    guard line.count <= MCPMessage.maximumBody else {
      finish(message.id, Self.tooLarge)
      return
    }
    if message.method == "notifications/cancelled" {
      if let id = message.cancels { cancel(id) }
      return
    }
    if message.isResponse {
      report("Ignored an answer from the agent: the Macus server asks it nothing.")
      return
    }
    let isKept = condition.withLock {
      guard waiting.count < Self.maximumWaiting else { return false }
      if !stopped { waiting.append(message) }
      return true
    }
    if isKept { sendWaiting() } else { finish(message.id, Self.tooMany) }
  }

  private static let tooLarge = MCPFailure(
    kind: .messageTooLarge, message: "A message can be at most 1 MiB. Nothing was sent.",
    dispatched: false)
  private static let tooMany = MCPFailure(
    kind: .tooManyRequests,
    message:
      "\(maximumRequests) requests are running and \(maximumWaiting) are waiting. Try again when one is done. Nothing was sent.",
    dispatched: false)

  // MARK: Requests

  private func sendWaiting() {
    while let message = startNext() { finish(message.id, message.failure) }
  }

  /// Starts waiting messages while there is room. Returns the first that cannot be sent, and nil
  /// when there is nothing more to start.
  private func startNext() -> (id: MCPRequestID?, failure: MCPFailure)? {
    while true {
      condition.lock()
      guard !stopped, running.count < Self.maximumRequests, !waiting.isEmpty else {
        condition.unlock()
        return nil
      }
      let message = waiting.removeFirst()
      let endpoint: (url: URL, fingerprint: String, credential: URL)
      let token: String
      do {
        (endpoint, token) = try target()
      } catch {
        condition.unlock()
        return (message.id, error)
      }
      let key = next
      next += 1
      let exchange = MCPExchange(
        request: message.id, server: endpoint.url, fingerprint: endpoint.fingerprint,
        reply: { [weak self] in self?.pass($0) },
        finished: { [weak self] in self?.finished(key, message.id, $0) })
      running[key] = (message.id, exchange)
      condition.unlock()
      exchange.start(message, token: token)
    }
  }

  /// Where the next message goes, as the files say now.
  private func target() throws(MCPFailure) -> (
    (url: URL, fingerprint: String, credential: URL), String
  ) {
    let token: String
    do {
      token = try tokenFile.read()
    } catch {
      throw tokenFailure("\(error.message).")
    }
    do {
      return (try GatewayEndpoint.published(stateDirectory: stateDirectory), token)
    } catch {
      throw MCPFailure(
        kind: .macusUnavailable, message: error.error.message, dispatched: false)
    }
  }

  private func finished(_ key: Int, _ id: MCPRequestID?, _ failure: MCPFailure?) {
    condition.withLock {
      running[key] = nil
      // The gateway answered, so the same condition is news if it comes back.
      if failure == nil { lastDiagnostic = "" }
    }
    if let failure {
      finish(
        id,
        failure.kind == .tokenInvalid
          ? tokenFailure(
            "The Macus server refused the token in \(terminalSafe(tokenFile.path)). It is expired, revoked or unknown."
          ) : failure)
    }
    sendWaiting()
  }

  /// Ends a request as closing its connection does over HTTP. It gets no answer.
  private func cancel(_ id: MCPRequestID) {
    let exchanges = condition.withLock {
      waiting.removeAll { $0.id == id }
      return running.values.filter { $0.id == id }.map(\.exchange)
    }
    for exchange in exchanges { exchange.cancel() }
  }

  private func tokenFailure(_ reason: String) -> MCPFailure {
    if let client = MCPClients.name(ofTokenFile: tokenFile.path, stateDirectory: stateDirectory) {
      let command = MCPClients.renewal(client, stateDirectory: stateDirectory)
      return MCPFailure(
        kind: .tokenInvalid,
        message:
          "\(reason) Issue a new token with: \(command). It allows looking only, unless you add --allow-changes. The next request uses it.",
        dispatched: false, command: command)
    }
    let command = shellCommand([
      "macus", "--state-dir", stateDirectory.path, "server", "token", "issue",
      "--principal", "NAME", "--scope", "SCOPE", "--output", tokenFile.path,
    ])
    return MCPFailure(
      kind: .tokenInvalid,
      message:
        "\(reason) Remove that file if it exists, then issue a new token with: \(command). The next request uses it.",
      dispatched: false, command: command)
  }

  // MARK: Output

  /// Says why a message has no answer from the gateway: to the agent if it waits for one, and on
  /// stderr.
  private func finish(_ id: MCPRequestID?, _ failure: MCPFailure) {
    report(failure.message)
    if let id { write(MCPReply.error(id: id, failure)) }
  }

  /// A condition that goes on is reported once.
  private func report(_ text: String) {
    let isNew = condition.withLock {
      defer { lastDiagnostic = text }
      return !stopped && lastDiagnostic != text
    }
    if isNew { diagnose(text) }
  }

  /// A message from the gateway. Waits while the agent is behind with reading, which holds back
  /// only the connection that the message came on.
  private func pass(_ message: Data) {
    condition.withLock {
      while !stopped, outgoingSize > Self.maximumOutput { condition.wait() }
      enqueue(message)
    }
  }

  /// An answer of the bridge itself. Never waits, because the input thread also answers.
  private func write(_ message: Data) {
    let isBehind = condition.withLock {
      enqueue(message)
      return outgoingSize > 4 * Self.maximumOutput
    }
    // Only an agent that goes on sending and never reads gets here.
    if isBehind {
      report("The agent sends messages but reads no answers.")
      stop()
    }
  }

  /// The caller holds `condition`.
  private func enqueue(_ message: Data) {
    guard !stopped else { return }
    outgoing.append(message + Data([10]))
    outgoingSize += message.count + 1
    condition.broadcast()
  }

  /// Writes the lines in order until the bridge stops, and then those that are left while there
  /// is time.
  private func writeLines() {
    var deadline: Date?
    while true {
      let line = condition.withLock {
        while outgoing.isEmpty, !stopped { condition.wait() }
        return outgoing.isEmpty ? nil : outgoing.removeFirst()
      }
      guard let line, write(line, deadline: &deadline) else { return }
      condition.withLock {
        outgoingSize -= line.count
        condition.broadcast()
      }
    }
  }

  /// False when the agent no longer reads, or the time to finish is over.
  private func write(_ line: Data, deadline: inout Date?) -> Bool {
    line.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        if deadline == nil, isStopped { deadline = Date(timeIntervalSinceNow: Self.drainTime) }
        if let deadline, deadline.timeIntervalSinceNow <= 0 { return false }
        var ready = pollfd(fd: output, events: Int16(POLLOUT), revents: 0)
        guard poll(&ready, 1, 100) > 0 else { continue }
        // A pipe that is ready takes this much without blocking. Making it nonblocking instead
        // would also change it for whoever shares it.
        let count = Darwin.write(
          output, bytes.baseAddress! + sent, min(bytes.count - sent, Int(PIPE_BUF)))
        if count >= 0 {
          sent += count
        } else if errno != EINTR, errno != EAGAIN {
          return false
        }
      }
      return true
    }
  }
}

/// The command line of `macus mcp`.
enum MCPBridgeCommand {
  /// Runs the bridge and returns its exit status, or nil when `arguments` name another command.
  static func run(
    arguments: [String], environment: [String: String], streams: MacusStreams
  ) async -> Int32? {
    var values: [String: String] = [:]
    var positionals: [String] = []
    var problem: String?
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      index += 1
      switch argument {
      case "--state-dir", "--token-file":
        guard index < arguments.count, !arguments[index].hasPrefix("-") else {
          problem = problem ?? "\(argument) requires a value"
          continue
        }
        if values[argument] != nil { problem = problem ?? "Duplicate \(argument)" }
        values[argument] = arguments[index]
        index += 1
      case "--timeout":
        problem = problem ?? "mcp does not accept --timeout"
        index += 1
      case _ where argument.hasPrefix("-"):
        // Its value could look like this command.
        if positionals.isEmpty, argument != "--json" { return nil }
        problem = problem ?? "mcp accepts only --token-file and --state-dir"
      default: positionals.append(argument)
      }
      // Another command: its own parser has the say.
      if let first = positionals.first,
        first != "mcp" || ["client", "project"].contains(positionals.dropFirst().first)
      {
        return nil
      }
    }
    guard !positionals.isEmpty else { return nil }

    func fail(_ message: String, status: Int32) -> Int32 {
      streams.writeError("macus mcp: \(message)\n")
      return status
    }
    if positionals.count > 1 { problem = problem ?? "mcp takes no other arguments" }
    if let problem { return fail(problem, status: 2) }
    guard let path = values["--token-file"], path.hasPrefix("/"), !path.utf8.contains(0) else {
      return fail("--token-file requires the absolute path of a file with a token", status: 2)
    }
    let file = MCPTokenFile(path: path)
    do {
      let directory = try MacusCLI.stateDirectory(
        flag: values["--state-dir"], environment: environment)
      // A file that can't be used is no reason to end: the agent then learns only that the server
      // stopped, and may take it for one with an earlier MCP version. Each request is refused
      // with `token_invalid` instead, until the file is right.
      do {
        _ = try file.read()
      } catch {
        streams.writeError("macus mcp: \(terminalSafe(error.message))\n")
      }
      try await MCPBridge(
        stateDirectory: directory, tokenFile: file,
        diagnose: { streams.writeError("macus mcp: \(terminalSafe($0))\n") }
      ).run()
      return 0
    } catch let error as RuntimeError {
      return fail(error.message, status: error.code == .invalidRequest ? 2 : 1)
    } catch {
      return fail("Cannot start", status: 1)
    }
  }
}
