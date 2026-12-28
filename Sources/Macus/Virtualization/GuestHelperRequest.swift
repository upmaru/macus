import Foundation

/// One unframed request to a guest helper endpoint. The helper answers once and closes.
enum GuestHelperRequest {
  static func get(
    _ path: String, on stream: GuestStream, timeout: Duration, maximum: Int, name: String
  ) async throws -> (status: Int, body: Data) {
    try await send("GET", path, on: stream, timeout: timeout, maximum: maximum, name: name)
  }

  static func send(
    _ method: String, _ path: String, body: Data? = nil, on stream: GuestStream,
    timeout: Duration, maximum: Int, name: String
  ) async throws -> (status: Int, body: Data) {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    let socket = stream.socket
    let answer: Result<Data, any Error>
    do {
      answer = .success(
        try await SocketIO.run {
          // The socket option counts whole seconds, so a wait can end up to one second late.
          func limit() throws {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw RuntimeError(.timeout, "\(name) timed out") }
            let (seconds, fraction) = left.components
            socket.timeout(seconds: Int(seconds) + (fraction > 0 ? 1 : 0))
          }
          try limit()
          let length = body.map { "Content-Length: \($0.count)\r\n" } ?? ""
          try socket.write(
            Data(
              "\(method) \(path) HTTP/1.1\r\nHost: guest\r\n\(length)Connection: close\r\n\r\n".utf8
            ) + (body ?? Data()))
          var result = Data()
          while true {
            try limit()
            let chunk = try socket.read()
            if chunk.isEmpty { return result }
            result.append(chunk)
            guard result.count < maximum else {
              throw RuntimeError(.unavailable, "\(name) response too large")
            }
          }
        })
    } catch {
      answer = .failure(error)
    }
    socket.shutdown()
    await stream.release()
    let data = try answer.get()
    guard let split = data.range(of: Data("\r\n\r\n".utf8)),
      let head = String(data: data.prefix(upTo: split.lowerBound), encoding: .utf8),
      head.hasPrefix("HTTP/1.1 "), let status = Int(head.dropFirst(9).prefix(3))
    else { throw RuntimeError(.unavailable, "\(name) gave no valid answer") }
    return (status, Data(data.suffix(from: split.upperBound)))
  }
}
