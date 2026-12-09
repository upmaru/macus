import Foundation
import os

@MainActor
public final class APIServer {
  private let control: UnixListener
  private let incus: UnixListener
  private let ports: UnixListener?
  private let ingress: UnixListener?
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
        do {
          let incus = try await service.openIncusStream()
          await FlowControlledRelay.relay(client: socket, guest: incus.socket)
          await incus.release()
        } catch { socket.shutdown() }
      }
    } catch {
      control.stop()
      throw error
    }
    do {
      ports = try UnixListener(path: paths.portsSocket) { socket in
        await GuestPortRelay.serve(socket) { try await service.openPortStream() }
      }
    } catch {
      ports = nil
      let logger = Logger(subsystem: "com.upmaru.macus", category: "unix")
      logger.warning("Cannot serve private guest ports: \(error.localizedDescription)")
    }
    do {
      ingress = try UnixListener(path: paths.ingressSocket) { socket in
        await GuestIngressControl.serve(socket) { try await service.openIngressStream() }
      }
    } catch {
      ingress = nil
      let logger = Logger(subsystem: "com.upmaru.macus", category: "unix")
      logger.warning("Cannot serve private guest ingress: \(error.localizedDescription)")
    }
  }
  public func stop() {
    control.stop()
    incus.stop()
    ports?.stop()
    ingress?.stop()
  }
}
