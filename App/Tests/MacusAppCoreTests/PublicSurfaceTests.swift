import Foundation
import Macus
import MacusAppCore
import Testing

@Test func bundleIdentityMatchesThePlannedBundle() {
  #expect(AppBundle.identifier == "com.upmaru.macus.app")
  #expect(AppBundle.minimumSystemVersion == "15.0")
}

/// Imports `Macus` without `@testable`, so it compiles only while the API add-native-app task
/// 1.3 made public stays public. Uses a state directory that does not exist and checks that
/// nothing is created.
@Test func theMacusSurfaceTheAppReusesIsPublic() throws {
  let state = URL(fileURLWithPath: "/private/tmp/macus-app-\(UUID().uuidString.prefix(8))")
  defer { try? FileManager.default.removeItem(at: state) }

  // Endpoint discovery, including the bearer credential the live channel needs.
  #expect(throws: RuntimeError.self) { try GatewayEndpoint.discover(stateDirectory: state) }
  let credential: KeyPath<GatewayEndpoint, String> = \.token
  _ = credential

  // Pinning for any task, WebSockets included.
  let configuration = HTTPSGatewayClient.sessionConfiguration(timeout: 5)
  #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv13)
  #expect(configuration.connectionProxyDictionary?.isEmpty == true)
  let delegate = PinnedGatewayDelegate(
    pin: GatewayPin(fingerprint: String(repeating: "0", count: 64)))
  #expect(!delegate.refusedServer)
  #expect(delegate.serverCertificate == nil)

  // Bound token issuance (incus scope only) and revocation, through the server's control
  // socket.
  let store = TrustTokenStore(stateDirectory: state)
  let issue = store.issueBound(
    name:addresses:serverFingerprint:clientFingerprint:expiresAt:now:)
  let revoke = store.revoke(id:)
  _ = (issue, revoke)

  // Gateway trust across both scope files.
  let entries: (URL) throws -> [GatewayTrust.Entry] = GatewayTrust.entries(stateDirectory:)
  let scope: KeyPath<GatewayTrust.Entry, GatewayScope> = \.scope
  _ = (entries, scope)

  // Reading and following the access log, driven by the caller.
  let log = GatewayAccessLog(stateDirectory: state)
  #expect(try log.validate() == false)
  #expect(try log.recentLines(10).isEmpty)
  var reader = GatewayAccessLog.FollowReader(log: log)
  #expect(try reader.start() == nil)
  #expect(try reader.recentLines(10, current: nil).isEmpty)
  #expect(try reader.poll().isEmpty)

  #expect(!FileManager.default.fileExists(atPath: state.path))
}
