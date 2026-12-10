import Foundation
import Macus
import MacusAppCore
import Testing

// add-native-app task 5.1: the `runtime` topic reduced to what the Overview shows, with every
// condition the design names presented distinctly.

private let received = Date(timeIntervalSince1970: 1_800_000_000)

private func status(
  _ state: String, ready: Bool = false, operation: String? = nil, phase: String? = nil,
  elapsed: Int64 = 0, lastError: String? = nil, access: String = "closed"
) -> JSONValue {
  var members: [String: JSONValue] = [
    "api_version": 1, "schema_version": 1, "state": .string(state), "ready": .bool(ready),
    "elapsed_seconds": .integer(elapsed), "expected_reboot": false, "detail": nil,
    "incus_access": .string(access),
  ]
  members["operation"] = operation.map(JSONValue.string) ?? .null
  members["phase"] = phase.map(JSONValue.string) ?? .null
  members["last_error"] = lastError.map(JSONValue.string) ?? .null
  return .object(members)
}

private let openIncus: JSONValue = [
  "state": "open", "version": ["value": "7.0.1"],
  "resources": [
    "value": [
      "cpus": 4, "memory": ["total": 4_294_967_296, "used": 1_073_741_824],
      "disk": ["total": 10_737_418_240],
    ]
  ],
]

private func payload(_ status: JSONValue, incus: JSONValue = ["state": "closed"]) -> JSONValue {
  ["status": status, "incus": incus, "v": 1]
}

private func feed(_ events: ChannelEvent...) -> RuntimeFeed {
  var feed = RuntimeFeed()
  for event in events { feed.apply(event, at: received) }
  return feed
}

/// An endpoint discovered from a fixture state, as the app gets one.
private let endpoint: GatewayEndpoint = {
  let state = try! StateFixture()
  return try! GatewayEndpoint.locate(stateDirectory: state.directory)
}()

private func overview(_ feed: RuntimeFeed, failure: ChannelFailure? = nil) -> Overview {
  Overview(
    condition: .published(endpoint), connected: failure == nil, failure: failure, feed: feed)
}

private func runtime(_ payload: JSONValue) throws -> (RuntimeValue, current: Bool) {
  guard case .runtime(let value, let at, let current) = overview(feed(.joined(payload))) else {
    throw Failure("not a runtime value: \(overview(feed(.joined(payload))))")
  }
  #expect(at == received)
  return (value, current)
}

struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

@Test func eachRuntimeConditionIsPresentedDistinctly() throws {
  let cases: [(JSONValue, String, RuntimeValue.Tone, String?)] = [
    (payload(status("absent")), "Not created", .stopped, nil),
    (payload(status("stopped")), "Stopped", .stopped, nil),
    (
      payload(status("starting", operation: "start", phase: "provisioning_storage")), "Starting",
      .busy, "Provisioning storage"
    ),
    (payload(status("stopping")), "Stopping", .busy, nil),
    (payload(status("failed", lastError: "incus_crashed")), "Failed", .failed, nil),
    // An upgrade's staging checks run with Incus still open.
    (
      payload(
        status("ready", ready: true, operation: "upgrade", phase: "staging_checks", access: "open"),
        incus: openIncus), "Upgrading", .busy, "Staging checks"
    ),
    // Then it closes Incus while the state is still ready.
    (
      payload(status("ready", ready: true, operation: "upgrade", phase: "reading_inventory")),
      "Upgrading", .busy, "Reading inventory"
    ),
    (
      payload(status("stopped", operation: "rollback", phase: "restoring_disks")), "Rolling back",
      .busy, "Restoring disks"
    ),
    (
      payload(status("ready", ready: true, elapsed: 120, access: "open"), incus: openIncus),
      "Ready",
      .ready, nil
    ),
  ]
  var headlines: [String] = []
  for (payload, headline, tone, phase) in cases {
    let (value, current) = try runtime(payload)
    #expect(current)
    #expect(value.headline == headline)
    #expect(value.tone == tone)
    #expect(value.phaseText == phase)
    #expect(value.isReady == (headline == "Ready"))
    headlines.append(headline + (phase ?? ""))
  }
  #expect(Set(headlines).count == cases.count)

  let (failed, _) = try runtime(payload(status("failed", lastError: "incus_crashed")))
  #expect(failed.status.lastError == "incus_crashed")
}

@Test func anUpgradeThatClosedIncusIsNotPresentedAsReadyOrCurrent() throws {
  let (value, _) = try runtime(
    payload(status("ready", ready: true, operation: "upgrade", phase: "reading_inventory")))
  #expect(value.status.state == "ready")
  #expect(!value.isReady)
  #expect(!value.incusCurrent)
  #expect(value.incus == .closed)

  let (staging, _) = try runtime(
    payload(
      status("ready", ready: true, operation: "upgrade", phase: "staging_checks", access: "open"),
      incus: openIncus))
  #expect(staging.incusCurrent)
  #expect(!staging.isReady)
}

@Test func readyCarriesTheIncusFiguresAndCountsUptime() throws {
  let (value, _) = try runtime(
    payload(status("ready", ready: true, elapsed: 3_600, access: "open"), incus: openIncus))
  #expect(
    value.incus
      == .open(
        version: .value("7.0.1"),
        resources: .value(
          IncusResources(
            cpus: 4, memoryTotal: 4_294_967_296, memoryUsed: 1_073_741_824,
            diskTotal: 10_737_418_240))))
  #expect(value.elapsed(receivedAt: received, now: received.addingTimeInterval(61)) == 3_661)

  let failed: JSONValue = [
    "state": "open", "version": ["unavailable": "incus_read_failed"],
    "resources": ["unavailable": "incus_read_failed"],
  ]
  let (unread, _) = try runtime(
    payload(status("ready", ready: true, access: "open"), incus: failed))
  #expect(
    unread.incus
      == .open(
        version: .unavailable("incus_read_failed"),
        resources: .unavailable("incus_read_failed")))
}

@Test func pendingUnavailableAndPushesReplaceWhatIsHeld() {
  var held = feed(.joined(["pending": true, "v": 1]))
  #expect(overview(held) == .waiting)

  // The join reply the server's own test records for a runtime that is not running.
  held = feed(.joined(["unavailable": "runtime_unavailable", "v": 1]))
  #expect(overview(held) == .runtimeUnavailable("runtime_unavailable", current: true))

  held.apply(.message(event: "status", payload: payload(status("stopped"))), at: received)
  guard case .runtime(let stopped, _, true) = overview(held) else {
    Issue.record("not a current value: \(overview(held))")
    return
  }
  #expect(stopped.headline == "Stopped")

  held.apply(
    .message(event: "unavailable", payload: ["reason": "observer_restarted", "v": 1]),
    at: received)
  #expect(overview(held) == .runtimeUnavailable("observer_restarted", current: true))
}

@Test func whatIsHeldWhileDisconnectedIsNotCurrent() {
  var held = feed(.joined(payload(status("ready", ready: true, access: "open"), incus: openIncus)))
  held.apply(.interrupted("channel_crash"), at: received)
  guard case .runtime(_, _, false) = overview(held) else {
    Issue.record("still current after an interruption: \(overview(held))")
    return
  }

  // The rejoin's reply makes it current again.
  held.apply(.joined(payload(status("stopping"))), at: received)
  guard case .runtime(let value, _, true) = overview(held) else {
    Issue.record("not current after the rejoin: \(overview(held))")
    return
  }
  #expect(value.headline == "Stopping")
}

@Test func theServerUnreachableIsDistinctFromItsRuntimeState() {
  let last = feed(.joined(payload(status("ready", ready: true, access: "open"), incus: openIncus)))
  let lastValue = last.lastValue
  #expect(lastValue != nil)

  #expect(
    overview(last, failure: ChannelFailure(.unreachable, "refused"))
      == .serverNotRunning(last: lastValue))
  let closed = ChannelFailure(.closed, "ended")
  #expect(overview(last, failure: closed) == .reconnecting(closed, last: lastValue))
  let refused = ChannelFailure(.refused, "403", status: 403)
  #expect(overview(last, failure: refused) == .refused(refused))
  let mismatch = ChannelFailure(.certificateMismatch, "pin")
  #expect(overview(last, failure: mismatch) == .refused(mismatch))

  #expect(
    Overview(condition: .published(endpoint), connected: false, failure: nil, feed: RuntimeFeed())
      == .connecting)
  let directory = URL(fileURLWithPath: "/private/tmp/nowhere")
  #expect(
    Overview(condition: .notSetUp(directory), connected: true, failure: nil, feed: last)
      == .notSetUp(.notSetUp(directory)))
}

@Test func aPayloadThatCannotBeReadIsNotGuessed() {
  #expect(overview(feed(.joined(["status": "ready", "v": 1]))) == .unreadable)
  #expect(overview(feed(.joined(payload(["state": "ready"])))) == .unreadable)
  var wrongType = status("ready")
  if case .object(var members) = wrongType {
    members["ready"] = "yes"
    wrongType = .object(members)
  }
  #expect(overview(feed(.joined(payload(wrongType)))) == .unreadable)
  #expect(overview(feed(.joined(payload(status("ready"), incus: ["state": "new"])))) == .unreadable)

  // Keys this client does not know are ignored.
  var newer = status("stopped")
  if case .object(var members) = newer {
    members["future"] = ["anything": 1]
    newer = .object(members)
  }
  guard case .runtime(let value, _, _) = overview(feed(.joined(payload(newer)))) else {
    Issue.record("an extra key made the payload unreadable")
    return
  }
  #expect(value.headline == "Stopped")
}
