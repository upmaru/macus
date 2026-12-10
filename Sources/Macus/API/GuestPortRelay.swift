import Foundation

/// Server-side handshake for the private host-to-guest IPv4 loopback relay.
enum GuestPortRelay {
  static let port: UInt32 = 8445
  private static let acknowledged = Data([0])
  private static let probe = Data([0, 0])
  private static let setupSeconds = 2

  static func serve(
    _ client: SocketDescriptor, openGuest: @Sendable () async throws -> GuestStream
  ) async {
    defer {
      // On Darwin, SHUT_RDWR can return ENOTCONN once the Unix peer has half-closed.
      client.shutdownWrite()
      client.shutdown()
    }
    do {
      let request = try await SocketIO.run {
        client.timeout(seconds: setupSeconds)
        var bytes = try client.read(maximum: 2)
        if bytes.count == 1 {
          bytes.append(try client.read(maximum: 1))
        }
        guard bytes.count == 2 else {
          throw RuntimeError(.invalidRequest, "Expected a two-byte guest port")
        }
        return bytes
      }
      let stream = try await openGuest()
      do {
        try await SocketIO.run {
          let guest = stream.socket
          guest.timeout(seconds: setupSeconds)
          try guest.write(request)
          guard try guest.read(maximum: 1) == acknowledged else {
            throw RuntimeError(.unavailable, "Guest loopback relay unavailable")
          }
          try client.write(acknowledged)
          client.timeout(seconds: 0)
          guest.timeout(seconds: 0)
        }
        if request != probe {
          await FlowControlledRelay.relay(client: client, guest: stream.socket)
        }
      } catch {
        stream.socket.shutdown()
      }
      await stream.release()
    } catch {
      // EOF is the private protocol's refusal. Only the guest can acknowledge a request.
    }
  }
}
