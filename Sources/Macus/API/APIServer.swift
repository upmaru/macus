import Foundation
import os

@MainActor
public final class APIServer {
  private let control: UnixListener
  private let incus: UnixListener
  private let exos: UnixListener?
  private let ports: UnixListener?
  public convenience init(service: RuntimeService, paths: RuntimePaths) throws {
    try self.init(service: service, paths: paths, eventsKeepAlive: .seconds(30))
  }
  init(service: RuntimeService, paths: RuntimePaths, eventsKeepAlive: Duration) throws {
    let routes = RuntimeRoutes(service: service)
    control = try UnixListener(path: paths.controlSocket) { socket in
      socket.timeout(seconds: 15)
      let request: HTTPRequest
      do { request = try await SocketIO.run { try HTTPRequest.read(from: socket) } } catch {
        let response = HTTPResponse.error(error)
        _ = try? await SocketIO.run { try response.write(to: socket) }
        return
      }
      if request.method == "GET", request.path == RuntimeEventsResponse.path {
        await RuntimeEventsResponse.serve(
          request, on: socket, service: service, keepAlive: eventsKeepAlive)
        return
      }
      let response = await routes.handle(request)
      _ = try? await SocketIO.run { try response.write(to: socket) }
    }
    do {
      incus = try UnixListener(path: paths.incusSocket) { socket in
        await Self.relay(socket) { try await service.openIncusStream() }
      }
    } catch {
      control.stop()
      throw error
    }
    // Neither may stop the runtime and Incus sockets, which everything depends on today.
    let logger = Logger(subsystem: "com.upmaru.macus", category: "unix")
    do {
      exos = try UnixListener(path: paths.exosSocket) { socket in
        await Self.relay(socket) { try await service.openExosStream() }
      }
    } catch {
      exos = nil
      logger.warning("Cannot serve the private exOS relay: \(error.localizedDescription)")
    }
    do {
      ports = try UnixListener(path: paths.portsSocket) { socket in
        await GuestPortRelay.serve(socket) { try await service.openPortStream() }
      }
    } catch {
      ports = nil
      logger.warning("Cannot serve private guest ports: \(error.localizedDescription)")
    }
  }
  /// Joins one client to a flow-controlled guest stream. A client that gets none is closed
  /// before a byte of its request is read.
  private nonisolated static func relay(
    _ client: SocketDescriptor, openGuest: @Sendable () async throws -> GuestStream
  ) async {
    guard let guest = try? await openGuest() else {
      client.shutdown()
      return
    }
    await FlowControlledRelay.relay(client: client, guest: guest.socket)
    await guest.release()
  }
  public func stop() {
    control.stop()
    incus.stop()
    exos?.stop()
    ports?.stop()
  }
}
