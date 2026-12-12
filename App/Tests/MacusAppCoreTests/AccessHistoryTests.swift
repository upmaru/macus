import Foundation
import Macus
import Testing

@testable import MacusAppCore

@Test func accessLoadsOnlyRecentHistoryThenKeepsFollowing() async throws {
  let state = try StateFixture()
  let log = GatewayAccessLog(stateDirectory: state.directory)
  let reader = AccessFileReader(directory: state.directory)
  var history = AccessHistory()
  history.merge(await reader.read())
  #expect(history.records.isEmpty && history.problem == nil)
  try StateFixture.directory(log.logsDirectory)
  let lines = (1...5001).map { #"{"id":"boot-\#($0)","time":"10:00"}"# }
  try state.write(lines.joined(separator: "\n") + "\n", to: log.file)
  let fresh = AccessFileReader(directory: state.directory)
  history.merge(await fresh.read())
  #expect(history.records.count == 5000)
  #expect(history.records.first?.id == "boot-2")
  history.merge(await fresh.read())
  #expect(history.records.count == 5000)
}

@Test func accessRetainsIdenticalLegacyRowsAndCountsMalformedLines() async throws {
  let state = try StateFixture()
  let log = GatewayAccessLog(stateDirectory: state.directory)
  try StateFixture.directory(log.logsDirectory)
  let legacy = #"{"v":1,"time":"10:01","path":"/1.0"}"#
  try state.write("\(legacy)\ninvalid\n\(legacy)\n", to: log.file)
  let reader = AccessFileReader(directory: state.directory)
  var history = AccessHistory()
  history.merge(await reader.read())
  try FileManager.default.moveItem(at: log.file, to: log.file.appendingPathExtension("0"))
  try state.write("\(legacy)\n", to: log.file)
  history.merge(await reader.read())
  #expect(history.invalid == 1)
  #expect(history.records.map(\.id) == ["file:1", "file:3", "file:4"])
}

@Test func accessNamesBothTrustScopesAndShowsDockerRoutes() async throws {
  let state = try StateFixture()
  let native = String(repeating: "1", count: 64)
  let docker = String(repeating: "2", count: 64)
  for (file, value, name) in [
    ("trusted-certificates", native, "laptop"), ("trusted-docker-certificates", docker, "builder"),
  ] {
    try state.write(
      #"{"schema_version":1,"certificates":[{"name":"\#(name)","fingerprint":"\#(value)","type":"client","certificate":"pem","description":"","created_at":"2026-12-06T10:00:00Z"}]}"#,
      to: state.server.appendingPathComponent(file + ".json"))
  }
  let log = GatewayAccessLog(stateDirectory: state.directory)
  try StateFixture.directory(log.logsDirectory)
  try state.write(
    """
    {"id":"boot-3","time":"10:03","protocol":"docker","admitted_as":"docker","operation":"/containers/{id}/json","certificate":"\(docker)","dropped_before":1}
    {"id":"boot-1","time":"10:01","protocol":"http","certificate":"\(native)","admitted_as":"caller"}
    {"v":5,"id":"boot-4","time":"10:04","protocol":"future","admitted_as":"visitor","new":true}

    """, to: log.file)
  var history = AccessHistory()
  history.merge(await AccessFileReader(directory: state.directory).read())
  #expect(history.records.map(\.id) == ["boot-1", "boot-3", "boot-4"])
  #expect(history.records.map(history.caller) == ["laptop", "builder · Docker client", "visitor"])
  let record = try #require(history.records.first { $0.transport == "docker" })
  #expect(record.route == "/containers/{id}/json")
  #expect(record.lossMarker == "1 earlier record dropped")
  #expect(history.records.last?.transport == "future")
  #expect(history.invalid == 0)
}

@Test func accessWaitsForFileAcrossBootsAndEmptyJoins() throws {
  func batch(_ ids: [String]) throws -> AccessBatch {
    AccessBatch(
      records: try ids.map { id in
        try JSONDecoder().decode(
          AccessRecord.self, from: Data(#"{"id":"\#(id)","time":"10:00"}"#.utf8))
      })
  }
  var history = AccessHistory()
  history.merge(try batch(["old-1"]))
  history.apply(.joined(["records": []]))
  #expect(history.following)
  history.apply(
    .message(event: "records", payload: ["records": [["id": "new-8", "time": "11:00"]]]))
  history.merge(try batch(["old-2", "new-2", "new-1"]))
  #expect(history.following)
  history.merge(try batch(["new-7", "new-8"]))
  #expect(!history.following)
  #expect(history.records.map(\.id) == ["old-1", "old-2", "new-1", "new-2", "new-7", "new-8"])
  history.interrupt()
  #expect(history.following)
  history.apply(.joined(["records": [["id": "new-9", "time": "11:01"]]]))
  #expect(!history.following)
}
