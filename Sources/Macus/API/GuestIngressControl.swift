import Foundation

/// One bounded exchange on the private Caddy control channel.
enum GuestIngressControl {
  static let port: UInt32 = 8446
  private static let limit = 32 * 1024
  private static let invalid = Data(#"{"ok":false,"error":"invalid"}"#.utf8)
  private static let unavailable = Data(#"{"ok":false,"error":"unavailable"}"#.utf8)

  static func serve(
    _ client: SocketDescriptor, openGuest: @Sendable () async throws -> GuestStream
  ) async {
    let clientTimeout = shutdownAfter(.seconds(15), socket: client)
    defer {
      clientTimeout.cancel()
      client.shutdownWrite()
      client.shutdown()
    }

    let request: Data
    do {
      request = try await SocketIO.run {
        client.timeout(seconds: 3)
        return try readFrame(client)
      }
    } catch {
      _ = try? await SocketIO.run { try writeFrame(invalid, to: client) }
      return
    }

    let response = await exchange(request, openGuest: openGuest)
    _ = try? await SocketIO.run { try writeFrame(response, to: client) }
  }

  private static func exchange(
    _ request: Data, openGuest: @Sendable () async throws -> GuestStream
  ) async -> Data {
    guard let stream = try? await openGuest() else { return unavailable }
    let guest = stream.socket
    let guestTimeout = shutdownAfter(.seconds(10), socket: guest)
    let response = try? await SocketIO.run {
      try writeFrame(request, to: guest)
      return try readFrame(guest)
    }
    guestTimeout.cancel()
    guest.shutdown()
    await stream.release()
    return response ?? unavailable
  }

  private static func shutdownAfter(
    _ duration: Duration, socket: SocketDescriptor
  ) -> Task<Void, Never> {
    Task {
      do {
        try await Task.sleep(for: duration)
        socket.shutdown()
      } catch {}
    }
  }

  private static func readFrame(_ socket: SocketDescriptor) throws -> Data {
    let header = try read(4, from: socket)
    let size = header.reduce(0) { ($0 << 8) | Int($1) }
    guard (1...limit).contains(size) else {
      throw RuntimeError(.invalidRequest, "Invalid guest ingress frame length")
    }
    return try read(size, from: socket)
  }

  private static func read(_ size: Int, from socket: SocketDescriptor) throws -> Data {
    var bytes = Data()
    bytes.reserveCapacity(size)
    while bytes.count < size {
      let chunk = try socket.read(maximum: min(4096, size - bytes.count))
      guard !chunk.isEmpty else {
        throw RuntimeError(.invalidRequest, "Incomplete guest ingress frame")
      }
      bytes.append(chunk)
    }
    return bytes
  }

  private static func writeFrame(_ payload: Data, to socket: SocketDescriptor) throws {
    var size = UInt32(payload.count).bigEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }
    frame.append(payload)
    try socket.write(frame)
  }
}
