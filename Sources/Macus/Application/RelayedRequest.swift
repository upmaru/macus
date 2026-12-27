import Darwin
import Foundation

/// One read of the daemon's own over a flow-controlled guest stream: a socket pair whose far
/// end the relay joins to the guest, exactly as it joins a client of a relayed socket. It works
/// while the relay is closed to clients.
enum RelayedRequest {
  static func get(
    _ path: String, open: @escaping @Sendable () async throws -> GuestStream,
    deadline: ContinuousClock.Instant
  ) async throws -> LocalHTTPResponse {
    let stream = try await connect(open, deadline: deadline)
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
      stream.socket.shutdown()
      await stream.release()
      throw RuntimeError(.io, "Cannot create the internal guest stream")
    }
    let local: SocketDescriptor
    let relaySide: SocketDescriptor
    do {
      local = try SocketDescriptor(pair[0])
      relaySide = try SocketDescriptor(pair[1])
    } catch {
      Darwin.close(pair[0])
      Darwin.close(pair[1])
      stream.socket.shutdown()
      await stream.release()
      throw error
    }
    let relay = Task { await FlowControlledRelay.relay(client: relaySide, guest: stream.socket) }
    let result: Result<LocalHTTPResponse, any Error>
    do {
      try local.setNonblocking()
      result = .success(
        try await SocketIO.run {
          try UnixHTTPClient.exchange(on: local, method: "GET", path: path, deadline: deadline)
        })
    } catch {
      result = .failure(error)
    }
    local.shutdown()
    relay.cancel()
    await relay.value
    await stream.release()
    return try result.get()
  }

  /// Cancels a connection attempt at the deadline. One that succeeds all the same is returned,
  /// and the exchange, whose time is up, ends it.
  private static func connect(
    _ open: @escaping @Sendable () async throws -> GuestStream, deadline: ContinuousClock.Instant
  ) async throws -> GuestStream {
    let attempt = Task { try await open() }
    let limit = Task {
      try await Task.sleep(until: deadline, clock: .continuous)
      attempt.cancel()
    }
    defer { limit.cancel() }
    return try await withTaskCancellationHandler {
      try await attempt.value
    } onCancel: {
      attempt.cancel()
    }
  }
}
