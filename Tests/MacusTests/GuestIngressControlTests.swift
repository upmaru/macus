import Foundation
import Testing

@testable import Macus

private func frame(_ body: String) -> Data {
  var length = UInt32(body.utf8.count).bigEndian
  return withUnsafeBytes(of: &length) { Data($0) } + Data(body.utf8)
}

private func readIngressBytes(_ count: Int, from socket: SocketDescriptor) throws -> Data {
  var result = Data()
  while result.count < count {
    let part = try socket.read(maximum: count - result.count)
    if part.isEmpty { break }
    result.append(part)
  }
  return result
}

@Test func ingressControlRelaysOneBoundedFragmentedExchange() async throws {
  let (client, local) = try socketPair()
  let (guest, simulatedGuest) = try socketPair()
  client.timeout(seconds: 5)
  simulatedGuest.timeout(seconds: 5)
  let request = frame(#"{"op":"status"}"#)
  let response = frame(#"{"ok":true,"active":false,"generation":null}"#)
  let control = Task {
    await GuestIngressControl.serve(local) { GuestStream(socket: guest, release: {}) }
  }
  defer {
    client.shutdown()
    simulatedGuest.shutdown()
    control.cancel()
  }
  async let remote: Void = SocketIO.run {
    #expect(try readIngressBytes(request.count, from: simulatedGuest) == request)
    try simulatedGuest.write(response.prefix(1))
    try simulatedGuest.write(response.dropFirst())
    #expect(try simulatedGuest.read(maximum: 1).isEmpty)
  }
  try await SocketIO.run {
    try client.write(request.prefix(2))
    try client.write(request.dropFirst(2) + frame(#"{"op":"stop"}"#))
    #expect(try readIngressBytes(response.count, from: client) == response)
    #expect(try client.read(maximum: 1).isEmpty)
  }
  try await remote
  await control.value
}

@Test func ingressControlRejectsOversizedFrameBeforeOpeningGuestStream() async throws {
  let (client, local) = try socketPair()
  client.timeout(seconds: 5)
  let reply = frame(#"{"ok":false,"error":"invalid"}"#)
  let control = Task {
    await GuestIngressControl.serve(local) {
      Issue.record("An invalid frame unexpectedly opened a guest stream")
      throw RuntimeError(.unavailable, "Unexpected guest dial")
    }
  }
  defer {
    client.shutdown()
    control.cancel()
  }
  try await SocketIO.run {
    try client.write(Data([0, 0, 128, 1]))
    #expect(try readIngressBytes(reply.count, from: client) == reply)
  }
  await control.value
}

@Test func ingressControlTreatsMissingGuestEndpointAsUnavailable() async throws {
  let (client, local) = try socketPair()
  client.timeout(seconds: 5)
  let reply = frame(#"{"ok":false,"error":"unavailable"}"#)
  let control = Task {
    await GuestIngressControl.serve(local) {
      throw RuntimeError(.unavailable, "No control endpoint in older guest")
    }
  }
  defer {
    client.shutdown()
    control.cancel()
  }
  try await SocketIO.run {
    try client.write(frame(#"{"op":"status"}"#))
    #expect(try readIngressBytes(reply.count, from: client) == reply)
  }
  await control.value
}

@Test func ingressControlOpensOnlyTheDedicatedGuestPortWhileReady() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = StreamFakeVM(flowRelayVersion: FlowRelayProtocol.version)
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))
  await #expect(throws: RuntimeError.self) { try await service.openIngressStream() }
  #expect(await driver.ports.isEmpty)
  #expect(try await service.start().state == .ready)
  let stream = try await service.openIngressStream()
  #expect(await driver.ports == [8446])
  await stream.release()
  #expect(try await service.stop().state == .stopped)
  await #expect(throws: RuntimeError.self) { try await service.openIngressStream() }
  #expect(await driver.ports == [8446])
}

@Test @MainActor func ingressControlSocketIsOwnerPrivateAndIndependent() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try RuntimeService(driver: FakeVM(), store: StateStore(paths: fixture.paths))
  let server = try APIServer(service: service, paths: fixture.paths)
  defer { server.stop() }
  let ingressSocket = fixture.paths.ingressSocket
  let attributes = try FileManager.default.attributesOfItem(atPath: ingressSocket.path)
  #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
  server.stop()
  #expect(!FileManager.default.fileExists(atPath: ingressSocket.path))

  let occupant = Data("existing owner file".utf8)
  try occupant.write(to: ingressSocket)
  let second = try APIServer(service: service, paths: fixture.paths)
  defer { second.stop() }
  #expect(FileManager.default.fileExists(atPath: fixture.paths.controlSocket.path))
  #expect(FileManager.default.fileExists(atPath: fixture.paths.incusSocket.path))
  #expect(FileManager.default.fileExists(atPath: fixture.paths.portsSocket.path))
  second.stop()
  #expect(try Data(contentsOf: ingressSocket) == occupant)
}
