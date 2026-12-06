import Foundation

/// `GET /v1/runtime/events` on the private control socket: a chunked response of
/// newline-delimited JSON, one `RuntimeEvent` per line, the first being the current status.
/// An empty line every `keepAlive` lets a dead reader be found and released, since a write to
/// it fails. The route exists only here, never on the public `/runtime` API.
enum RuntimeEventsResponse {
  static let path = "/v1/runtime/events"

  static func serve(
    _ request: HTTPRequest, on socket: SocketDescriptor, service: RuntimeService,
    keepAlive: Duration
  ) async {
    let events: AsyncStream<RuntimeEvent>
    do {
      guard request.body.isEmpty else {
        throw RuntimeError(.invalidRequest, "This request takes no body")
      }
      events = try await service.openEvents()
    } catch {
      let response = HTTPResponse.error(error)
      _ = try? await SocketIO.run { try response.write(to: socket) }
      return
    }
    // One writer: the forwarded events and the keep-alive share one stream.
    let (lines, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
    let forward = Task {
      let encoder = JSON.encoder()
      for await event in events {
        guard let line = try? encoder.encode(event) else { continue }
        sink.yield(line + Data("\n".utf8))
      }
      sink.finish()
    }
    let tick = Task {
      while !Task.isCancelled {
        try? await Task.sleep(for: keepAlive)
        sink.yield(Data("\n".utf8))
      }
    }
    defer {
      forward.cancel()
      tick.cancel()
      sink.finish()
    }
    let head = Data(
      "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        .utf8)
    do {
      try await SocketIO.run { try socket.write(head) }
      for await line in lines {
        let chunk =
          Data(String(line.count, radix: 16).utf8) + Data("\r\n".utf8) + line
          + Data("\r\n".utf8)
        try await SocketIO.run { try socket.write(chunk) }
      }
      // The stream ends only when the daemon stops; end the chunked body cleanly.
      try await SocketIO.run { try socket.write(Data("0\r\n\r\n".utf8)) }
    } catch {
      // A reader that went away or stalled past the send timeout is released by the defer.
    }
  }
}
