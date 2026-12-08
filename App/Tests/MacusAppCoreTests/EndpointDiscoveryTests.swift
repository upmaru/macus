import Darwin
import Foundation
import Macus
import MacusAppCore
import Testing

// add-native-app task 4.1: discovery of the selected state's endpoint, by the CLI's own checks.
// A missing state, a missing endpoint, unsafe ownership and a malformed endpoint each produce
// their own condition, and none creates or changes anything.

private let stateRule =
  "The state directory and its ancestors must belong to this user or root and not be writable by others"

private func discover(_ directory: URL) -> EndpointCondition {
  EndpointDiscovery.discover(StateSelection(directory: directory, source: .argument))
}

/// Discovers twice, checking the state is unchanged and that the CLI's `discover` refuses with
/// the error that names the same condition.
private func condition(_ state: borrowing StateFixture) throws -> EndpointCondition {
  let before = state.snapshot()
  let found = discover(state.directory)
  #expect(discover(state.directory) == found)
  #expect(state.snapshot() == before)
  do {
    _ = try GatewayEndpoint.locate(stateDirectory: state.directory)
  } catch {
    #expect(throws: error.error) { try GatewayEndpoint.discover(stateDirectory: state.directory) }
  }
  return found
}

@Test func aMissingStateDirectoryIsNotCreated() {
  let missing = StateFixture.missing()
  let found = discover(missing)
  #expect(found == .stateMissing(missing))
  #expect(found.title == "Macus is not set up here")
  #expect(found.recovery == "macus --state-dir \(missing.path) start")
  #expect(found.detail.hasSuffix("run: macus --state-dir \(missing.path) start"))
  #expect(!FileManager.default.fileExists(atPath: missing.path))
}

@Test func aStateWithoutAPublishedEndpointIsNotSetUp() throws {
  let bare = try StateFixture(server: false, endpoint: false, credential: false)
  #expect(try condition(bare) == .notSetUp(bare.directory))
  #expect(!FileManager.default.fileExists(atPath: bare.server.path))

  let unpublished = try StateFixture(endpoint: false)
  let found = try condition(unpublished)
  #expect(found == .notSetUp(unpublished.directory))
  #expect(found.title == "Macus is not set up here")
  #expect(found.recovery == "macus --state-dir \(unpublished.directory.path) start")
  #expect(found.detail.contains(found.recovery!))
  #expect(!FileManager.default.fileExists(atPath: unpublished.endpoint.path))
}

@Test func unsafeOwnershipIsRefusedBeforeAnythingIsRead() throws {
  let open = try StateFixture()
  try StateFixture.chmod(open.directory, 0o777)
  #expect(try condition(open) == .unsafeOwnership(stateRule))
  try StateFixture.chmod(open.directory, 0o700)

  let server = try StateFixture()
  try StateFixture.chmod(server.server, 0o755)
  #expect(
    try condition(server)
      == .unsafeOwnership("The gateway directory must be a 0700 directory owned by this user"))

  let readable = try StateFixture()
  try StateFixture.chmod(readable.endpoint, 0o644)
  guard case .unsafeOwnership = try condition(readable) else {
    Issue.record("an endpoint readable by others was not refused")
    return
  }

  // A link is never followed, even to a well-formed endpoint.
  let linked = try StateFixture()
  let target = linked.server.appendingPathComponent("elsewhere.json")
  try FileManager.default.moveItem(at: linked.endpoint, to: target)
  try FileManager.default.createSymbolicLink(at: linked.endpoint, withDestinationURL: target)
  guard case .unsafeOwnership = try condition(linked) else {
    Issue.record("a linked endpoint was not refused")
    return
  }

  // An ancestor others can write is refused too.
  let parent = StateFixture.missing()
  try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: parent) }
  try StateFixture.chmod(parent, 0o777)
  let nested = parent.appendingPathComponent("state")
  try StateFixture.directory(nested)
  #expect(discover(nested) == .unsafeOwnership(stateRule))
}

@Test func aMalformedEndpointIsReportedAsSuch() throws {
  for metadata in [
    "not json",
    #"{"schema_version":2,"url":"https://127.0.0.1:8443","certificate_fingerprint":"\#(StateFixture.fingerprint)"}"#,
    #"{"schema_version":1,"url":"http://127.0.0.1:8443","certificate_fingerprint":"\#(StateFixture.fingerprint)"}"#,
    #"{"schema_version":1,"url":"https://127.0.0.1:8443/path","certificate_fingerprint":"\#(StateFixture.fingerprint)"}"#,
    #"{"schema_version":1,"url":"https://127.0.0.1:8443","certificate_fingerprint":"ABCD"}"#,
  ] {
    let state = try StateFixture()
    try state.write(metadata, to: state.endpoint)
    let found = try condition(state)
    #expect(found == .malformedEndpoint(state.directory), "\(metadata)")
    #expect(found.title == "The server's endpoint is malformed")
  }
}

@Test func aPublishedEndpointWithoutTheLocalCredentialSaysSo() throws {
  let state = try StateFixture(credential: false)
  #expect(try condition(state) == .credentialMissing(state.directory))

  let readable = try StateFixture()
  try StateFixture.chmod(readable.credential, 0o644)
  #expect(try condition(readable) == .credentialMissing(readable.directory))
}

@Test func aPublishedEndpointIsFoundAndNeverShowsTheCredential() throws {
  let state = try StateFixture()
  let found = try condition(state)
  guard case .published(let endpoint) = found else {
    Issue.record("not published: \(found)")
    return
  }
  #expect(endpoint.url.absoluteString == StateFixture.url)
  #expect(endpoint.fingerprint == StateFixture.fingerprint)
  #expect(endpoint.token == StateFixture.token)
  for text in [found.title, found.detail, "\(found)", String(reflecting: found)] {
    #expect(!text.contains(StateFixture.token.suffix(43)), "\(text)")
  }
}

@Test func theFourNamedConditionsAreDistinct() throws {
  let missing = discover(StateFixture.missing())
  let unpublished = try StateFixture(endpoint: false)
  let unsafe = try StateFixture()
  try StateFixture.chmod(unsafe.server, 0o750)
  let malformed = try StateFixture()
  try malformed.write("{}", to: malformed.endpoint)

  let conditions = [
    missing, try condition(unpublished), try condition(unsafe), try condition(malformed),
  ]
  #expect(Set(conditions.map(\.description)).count == 4)
  #expect(Set(conditions.map(\.detail)).count == 4)
}

@Test func recoveryNamesTheSelectedDirectoryQuotedForAShell() throws {
  // A bare `macus start` would set up the terminal's default state, not this one.
  let directory = URL(
    fileURLWithPath: "/private/tmp/macus app 'x' \(UUID().uuidString.prefix(8))", isDirectory: true)
  let quoted = "'" + directory.path.replacingOccurrences(of: "'", with: #"'"'"'"#) + "'"
  let expected = "macus --state-dir \(quoted) start"
  #expect(MacusCLI.command(stateDirectory: directory, ["start"]) == expected)

  let found = discover(directory)
  #expect(found == .stateMissing(directory))
  #expect(found.recovery == expected)
  #expect(found.detail.hasSuffix(expected))
  #expect(!FileManager.default.fileExists(atPath: directory.path))

  for condition in [
    EndpointCondition.notSetUp(directory), .credentialMissing(directory),
    .malformedEndpoint(directory),
  ] {
    #expect(condition.recovery == expected, "\(condition)")
    #expect(condition.detail.hasSuffix(expected), "\(condition)")
  }
  for condition in [
    EndpointCondition.unsafeOwnership("unsafe"), .unreadable("unreadable"),
    .invalidSelection(StateSelectionError(.invalidArgument, "invalid")),
  ] {
    #expect(condition.recovery == nil, "\(condition)")
    #expect(!condition.detail.contains("macus"), "\(condition)")
  }
}
