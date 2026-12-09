import Foundation
import Testing

@testable import Macus

private func relayBytes(_ count: Int, from socket: SocketDescriptor) throws -> Data {
  var accumulated = Data()
  while accumulated.count < count {
    let chunk = try socket.read(maximum: count - accumulated.count)
    if chunk.isEmpty { break }
    accumulated.append(chunk)
  }
  return accumulated
}

@Test func guestPortRelayAcknowledgesThenPreservesBinaryAndHalfClose() async throws {
  let (client, local) = try socketPair()
  let (guest, simulatedGuest) = try socketPair()
  client.timeout(seconds: 5)
  simulatedGuest.timeout(seconds: 5)
  let request = Data([0x1F, 0x90])
  let payload = Data([0, 255, 128, 10, 0, 42])
  let response = Data([1, 0, 3, 0, 5])
  let relay = Task {
    await GuestPortRelay.serve(local) { GuestStream(socket: guest, release: {}) }
  }
  defer {
    client.shutdown()
    simulatedGuest.shutdown()
    relay.cancel()
  }
  async let remote: Void = SocketIO.run {
    #expect(try relayBytes(2, from: simulatedGuest) == request)
    try simulatedGuest.write(Data([0]))
    let expected = FlowRelayProtocol.encode(.data(payload)) + FlowRelayProtocol.encode(.end)
    #expect(try relayBytes(expected.count, from: simulatedGuest) == expected)
    try simulatedGuest.write(
      FlowRelayProtocol.encode(.data(response)) + FlowRelayProtocol.encode(.end))
  }
  try await SocketIO.run {
    try client.write(request.prefix(1))
    try client.write(request.suffix(1) + payload)
    client.shutdownWrite()
    #expect(try relayBytes(1, from: client) == Data([0]))
    #expect(try relayBytes(response.count, from: client) == response)
    #expect(try client.read(maximum: 1).isEmpty)
  }
  try await remote
  await relay.value
}

@Test func guestPortRelayRejectsIncompleteRequests() async throws {
  let (client, local) = try socketPair()
  client.timeout(seconds: 5)
  let relay = Task {
    await GuestPortRelay.serve(local) {
      Issue.record("An invalid request unexpectedly opened a guest stream")
      throw RuntimeError(.unavailable, "Unexpected guest dial")
    }
  }
  defer {
    client.shutdown()
    relay.cancel()
  }
  try await SocketIO.run {
    try client.write(Data([0]))
    client.shutdownWrite()
    #expect(try client.read(maximum: 1).isEmpty)
  }
  await relay.value
}

@Test func guestPortRelayAcknowledgesReadinessWithoutForwardingBytes() async throws {
  let (client, local) = try socketPair()
  let (guest, simulatedGuest) = try socketPair()
  client.timeout(seconds: 5)
  simulatedGuest.timeout(seconds: 5)
  let relay = Task {
    await GuestPortRelay.serve(local) {
      GuestStream(socket: guest) { guest.shutdownWrite() }
    }
  }
  defer {
    client.shutdown()
    simulatedGuest.shutdown()
    relay.cancel()
  }
  try await SocketIO.run {
    let request = Data([0, 0])
    try client.write(request + Data([1, 2, 3]))
    #expect(try relayBytes(2, from: simulatedGuest) == request)
    try simulatedGuest.write(Data([0]))
    #expect(try relayBytes(1, from: client) == Data([0]))
    #expect(try client.read(maximum: 1).isEmpty)
    #expect(try simulatedGuest.read(maximum: 1).isEmpty)
  }
  await relay.value
}

@Test func guestPortRelayRejectsReadinessForAGuestWithoutTheDedicatedEndpoint() async throws {
  let (client, local) = try socketPair()
  client.timeout(seconds: 5)
  let relay = Task {
    await GuestPortRelay.serve(local) {
      throw RuntimeError(.unavailable, "Old guest has no port listener")
    }
  }
  defer {
    client.shutdown()
    relay.cancel()
  }
  try await SocketIO.run {
    try client.write(Data([0, 0]))
    #expect(try client.read(maximum: 1).isEmpty)
  }
  await relay.value
}

@Test func guestPortRelayDeclinesInvalidGuestAcknowledgement() async throws {
  let (client, local) = try socketPair()
  let (guest, simulatedGuest) = try socketPair()
  client.timeout(seconds: 5)
  simulatedGuest.timeout(seconds: 5)
  let relay = Task {
    await GuestPortRelay.serve(local) { GuestStream(socket: guest, release: {}) }
  }
  defer {
    client.shutdown()
    simulatedGuest.shutdown()
    relay.cancel()
  }
  try await SocketIO.run {
    let request = Data([0xD8, 0x88])
    try client.write(request)
    #expect(try relayBytes(2, from: simulatedGuest) == request)
    try simulatedGuest.write(Data([1]))
    #expect(try client.read(maximum: 1).isEmpty)
  }
  await relay.value
}

@Test func guestPortStreamUsesOnlyItsDedicatedVsockPortWhileReady() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = StreamFakeVM(flowRelayVersion: FlowRelayProtocol.version)
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))

  await #expect(throws: RuntimeError.self) { try await service.openPortStream() }
  #expect(await driver.ports.isEmpty)
  #expect(try await service.start().state == .ready)
  let stream = try await service.openPortStream()
  #expect(await driver.ports == [8445])
  await stream.release()
  #expect(try await service.stop().state == .stopped)
  await #expect(throws: RuntimeError.self) { try await service.openPortStream() }
  #expect(await driver.ports == [8445])
}

@Test @MainActor func privateGuestPortSocketUsesOwnerModeAndCleansUp() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try RuntimeService(driver: FakeVM(), store: StateStore(paths: fixture.paths))
  let server = try APIServer(service: service, paths: fixture.paths)
  defer { server.stop() }
  let portSocket = fixture.paths.portsSocket
  let attrs = try FileManager.default.attributesOfItem(atPath: portSocket.path)
  #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
  server.stop()
  #expect(!FileManager.default.fileExists(atPath: portSocket.path))
}

@Test @MainActor func unavailablePrivateGuestPortSocketLeavesRuntimeSocketsAvailable() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let portSocket = fixture.paths.portsSocket
  let occupant = Data("existing owner file".utf8)
  try occupant.write(to: portSocket)
  let service = try RuntimeService(driver: FakeVM(), store: StateStore(paths: fixture.paths))
  let server = try APIServer(service: service, paths: fixture.paths)
  defer { server.stop() }
  #expect(FileManager.default.fileExists(atPath: fixture.paths.controlSocket.path))
  #expect(FileManager.default.fileExists(atPath: fixture.paths.incusSocket.path))
  server.stop()
  #expect(try Data(contentsOf: portSocket) == occupant)
}
