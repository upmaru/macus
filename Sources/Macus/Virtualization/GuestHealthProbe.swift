import Foundation

/// The guest helper's health request on vsock port 8444, shared by every guest driver.
enum GuestHealthProbe {
  static func fetch(_ stream: GuestStream) async throws -> GuestHealth {
    let (status, body) = try await GuestHelperRequest.get(
      "/health", on: stream, timeout: .seconds(2), maximum: 1_048_576, name: "Guest health")
    guard status == 200 else {
      throw RuntimeError(.unavailable, "Incus helper is not healthy")
    }
    return try decode(body)
  }

  /// The exOS side is read apart from the rest, so nothing it reports can fail guest health.
  static func decode(_ body: Data) throws -> GuestHealth {
    struct Envelope: Decodable { let exos: GuestExos? }
    var health = try JSON.decoder().decode(GuestHealth.self, from: body)
    health.exos = (try? JSON.decoder().decode(Envelope.self, from: body))?.exos
    return health
  }
}
