import Foundation
import MacusAppCore
import Testing

// add-native-app task 4.2: the Phoenix Channels V2 client, against the frames the server's own
// test records from `/live` (Fixtures/live-frames.json).

private let unavailable: JSONValue = ["unavailable": "runtime_unavailable", "v": 1]

/// Plays the whole recording through `client`, whose connection answers from `peer`: a heartbeat,
/// a join, two refused joins, two pushes, a channel failure and its rejoin, and a leave. Every
/// frame the client sends must be the recorded one, byte for byte.
func replayRecording(_ client: ChannelClient, _ sleeps: Sleeps, _ peer: RecordedPeer) async {
  await client.start()
  await until("connected") { await client.state == .connected }

  // The heartbeat goes first, so its ref is 1 as recorded.
  await sleeps.release(.seconds(30))
  await until("the heartbeat") { sleeps.requested.filter { $0 == .seconds(30) }.count == 2 }

  let runtime = Collected(await client.join("runtime"))
  #expect(await runtime.first(1) == [.joined(unavailable)])

  let instances = Collected(await client.join("instances"))
  #expect(await instances.first(1) == [.refused(["reason": "unauthorized"])])
  await until("the refused stream to end") { instances.finished }

  // Refused by the socket itself: the reply carries no join_ref and is matched by its ref.
  let nothing = Collected(await client.join("nothing"))
  #expect(await nothing.first(1) == [.refused(["reason": "unmatched topic"])])
  await until("the refused stream to end") { nothing.finished }

  // The pushes that followed, then the channel's failure.
  #expect(
    await runtime.first(4) == [
      .joined(unavailable),
      .message(event: "unavailable", payload: ["reason": "observer_restarted", "v": 1]),
      .message(event: "unavailable", payload: ["reason": "runtime_unavailable", "v": 1]),
      .interrupted("channel_crash"),
    ])

  // The topic is joined again after the first backoff step, with a new join ref.
  await sleeps.release(.seconds(1))
  #expect(await runtime.first(5).last == .joined(unavailable))

  await client.leave("runtime")
  await until("the left stream to end") { runtime.finished }
  await until("the whole recording") { peer.remaining == 0 }
  #expect(peer.mismatches.isEmpty, "unexpected frames: \(peer.mismatches)")
  #expect(runtime.all.count == 5, "the phx_close that follows a leave is not delivered")
  await client.stop()
}

@Test func theRecordedExchangeReplays() async throws {
  let peer = RecordedPeer(try Recording.load())
  let sleeps = Sleeps()
  let client = ChannelClient(
    connector: ScriptedConnector([.success(MemoryConnection(peer: peer))]), sleep: sleeps.sleep)
  await replayRecording(client, sleeps, peer)
}

@Test func everyRecordedFrameParsesAndEverySentFrameEncodesAsRecorded() throws {
  for step in try Recording.load().steps {
    if let send = step.send { #expect(try ChannelMessage(text: send).text == send) }
    for frame in step.receive { _ = try ChannelMessage(text: frame) }
  }
  for text in [
    "", "{}", "[]", #"[null,"1","phoenix","heartbeat"]"#, #"[null,1,"phoenix","heartbeat",{}]"#,
    #"[null,"1","phoenix","heartbeat",[]]"#, #"[null,"1",null,"heartbeat",{}]"#,
  ] {
    #expect(throws: ChannelFailure.self, "\(text)") { try ChannelMessage(text: text) }
  }
}

@Test func anUnansweredHeartbeatReconnectsAndRejoins() async throws {
  let sleeps = Sleeps()
  let first = MemoryConnection()
  let second = MemoryConnection()
  let client = ChannelClient(
    connector: ScriptedConnector([.success(first), .success(second)]), sleep: sleeps.sleep)
  await client.start()
  let runtime = Collected(await client.join("runtime"))
  await until("the join") { first.sent == [#"["1","1","runtime","phx_join",{}]"#] }
  first.deliver(#"["1","1","runtime","phx_reply",{"status":"ok","response":{}}]"#)
  #expect(await runtime.first(1) == [.joined([:])])

  await sleeps.release(.seconds(30))
  await until("the heartbeat") { first.sent.count == 2 }
  #expect(first.sent.last == #"[null,"2","phoenix","heartbeat",{}]"#)
  // The next heartbeat is due with no answer to this one.
  await sleeps.release(.seconds(30))

  #expect(
    await runtime.first(2).last
      == .interrupted("heartbeat_timeout: The server did not answer a heartbeat"))
  #expect(first.closed)
  // The connection had answered, so backoff starts again from its first step.
  await until("retrying") {
    if case .retrying(.seconds(1), let failure) = await client.state {
      return failure.kind == .heartbeatTimeout
    }
    return false
  }
  await sleeps.release(.seconds(1))
  await until("the rejoin") { second.sent == [#"["3","3","runtime","phx_join",{}]"#] }
  second.deliver(#"["3","3","runtime","phx_reply",{"status":"ok","response":{"v":1}}]"#)
  #expect(await runtime.first(3).last == .joined(["v": 1]))
  await client.stop()
}

@Test func backoffDoublesToItsCapAndResetsOnlyAfterTheServerAnswers() async throws {
  let sleeps = Sleeps()
  let unreachable = ChannelFailure(.unreachable, "refused")
  let answering = MemoryConnection()
  let silent = MemoryConnection()
  let connector = ScriptedConnector(
    Array(repeating: .failure(unreachable), count: 7) + [.success(answering), .success(silent)])
  let client = ChannelClient(
    connector: connector, timing: ChannelClient.Timing(heartbeat: .seconds(45)),
    sleep: sleeps.sleep)
  await client.start()
  for step in [1, 2, 4, 8, 16, 30, 30] { await sleeps.release(.seconds(step)) }
  await until("connected") { await client.state == .connected }

  // An answered heartbeat makes the connection healthy, so the next wait is the first step.
  await sleeps.release(.seconds(45))
  await until("the heartbeat") { answering.sent.count == 1 }
  answering.deliver(#"[null,"1","phoenix","phx_reply",{"status":"ok","response":{}}]"#)
  try await Task.sleep(for: .milliseconds(20))
  answering.fail(ChannelFailure(.closed, "gone"))
  await until("the first step") {
    await client.state == .retrying(after: .seconds(1), ChannelFailure(.closed, "gone"))
  }

  // A connection that drops before any answer does not reset it.
  await sleeps.release(.seconds(1))
  await until("connected") { await client.state == .connected }
  silent.fail(ChannelFailure(.closed, "gone"))
  await until("the second step") {
    await client.state == .retrying(after: .seconds(2), ChannelFailure(.closed, "gone"))
  }
  #expect(
    sleeps.requested.filter { $0 != .seconds(45) }
      == [1, 2, 4, 8, 16, 30, 30, 1, 2].map { .seconds($0) })
  await client.stop()
}

@Test func aFailureRetryingCannotFixStopsTheClient() async throws {
  for failure in [
    ChannelFailure(.refused, "The server refused the credentials", status: 403),
    ChannelFailure(.certificateMismatch, "another certificate"),
  ] {
    let sleeps = Sleeps()
    let connection = MemoryConnection()
    let connector = ScriptedConnector([.success(connection), .failure(failure)])
    let client = ChannelClient(connector: connector, sleep: sleeps.sleep)
    await client.start()
    let runtime = Collected(await client.join("runtime"))
    await until("the join") { connection.sent.count == 1 }
    connection.deliver(#"["1","1","runtime","phx_reply",{"status":"ok","response":{}}]"#)
    #expect(await runtime.first(1) == [.joined([:])])

    // The server closes the socket, as revocation does, and refuses the next one.
    connection.fail(ChannelFailure(.closed, "The server closed the socket (1000)"))
    await sleeps.release(.seconds(1))
    await until("stopped") { await client.state == .stopped(failure) }
    #expect(connector.connects == 2)
    #expect(runtime.all.count == 2)
    #expect(!runtime.finished, "the topic stays asked for")
    #expect(!sleeps.waiting(.seconds(2)), "no further attempt is scheduled")
  }
}

@Test func framesOfAnotherJoinOrTopicAndUnmatchedRepliesAreIgnored() async throws {
  let sleeps = Sleeps()
  let connection = MemoryConnection()
  let client = ChannelClient(
    connector: ScriptedConnector([.success(connection)]), sleep: sleeps.sleep)
  await client.start()
  let runtime = Collected(await client.join("runtime"))
  await until("the join") { connection.sent.count == 1 }
  for frame in [
    #"["1","9","runtime","phx_reply",{"status":"error","response":{"reason":"x"}}]"#,
    #"["7",null,"runtime","status",{"stale":true}]"#,
    #"["1",null,"instances","upsert",{}]"#,
    #"["1","1","runtime","phx_reply",{"status":"ok","response":{}}]"#,
    #"["7","7","runtime","phx_error",{}]"#,
    #"["1",null,"runtime","status",{"n":1}]"#,
    #"[null,null,"runtime","status",{"n":2}]"#,
  ] { connection.deliver(frame) }
  #expect(
    await runtime.first(3) == [
      .joined([:]), .message(event: "status", payload: ["n": 1]),
      .message(event: "status", payload: ["n": 2]),
    ])
  try await Task.sleep(for: .milliseconds(20))
  #expect(runtime.all.count == 3)
  await client.stop()
}

@Test func anUnreadableFrameEndsTheConnectionAndIsRetried() async throws {
  let sleeps = Sleeps()
  let connection = MemoryConnection()
  let client = ChannelClient(
    connector: ScriptedConnector([.success(connection)]), sleep: sleeps.sleep)
  await client.start()
  await until("connected") { await client.state == .connected }
  connection.deliver("not json")
  await until("retrying") {
    if case .retrying(_, let failure) = await client.state { return failure.kind == .protocolError }
    return false
  }
  #expect(connection.closed)
  await client.stop()
}

@Test func stoppingInterruptsTopicsAndStartingJoinsThemAgain() async throws {
  let sleeps = Sleeps()
  let first = MemoryConnection()
  let second = MemoryConnection()
  let client = ChannelClient(
    connector: ScriptedConnector([.success(first), .success(second)]), sleep: sleeps.sleep)
  // Asked for before connecting: joined on connect.
  let runtime = Collected(await client.join("runtime"))
  await client.start()
  await until("the join") { first.sent.count == 1 }
  first.deliver(#"["1","1","runtime","phx_reply",{"status":"ok","response":{}}]"#)
  #expect(await runtime.first(1) == [.joined([:])])

  await client.stop()
  #expect(await client.state == .stopped(nil))
  #expect(await runtime.first(2).last == .interrupted("stopped"))
  #expect(first.closed)

  await client.start()
  await until("the rejoin") { second.sent == [#"["2","2","runtime","phx_join",{}]"#] }
  await client.leave("runtime")
  await until("the leave") { second.sent.count == 2 }
  #expect(second.sent.last == #"["2","3","runtime","phx_leave",{}]"#)
  await until("the stream to end") { runtime.finished }
  await client.stop()
}

@Test func jsonValuesRoundTripAndNonFiniteNumbersAreNull() throws {
  let value = try JSONValue(json: Data(#"{"a":[1,2.5,true,null,"x/y"],"b":9007199254740993}"#.utf8))
  #expect(value["b"] == .integer(9_007_199_254_740_993))
  #expect(value["a"] == [1, .double(2.5), true, nil, "x/y"])
  #expect(
    String(decoding: value.json, as: UTF8.self)
      == #"{"a":[1,2.5,true,null,"x/y"],"b":9007199254740993}"#)
  #expect(
    String(decoding: JSONValue.array([.double(.nan), .double(.infinity)]).json, as: UTF8.self)
      == "[null,null]")
}
