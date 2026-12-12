import Foundation
import MacusUI
import Testing

@testable import MacusAppCore

@Test func graphUsesStableIdentifiersAndFiltersAncestors() {
  let map = RelationshipMap(
    items: [
      MapItem("mac", "Mac", [], column: 0),
      MapItem("a/web", "web", [], column: 1, project: "a"),
      MapItem("b/web", "web", [], column: 1, project: "b"),
    ], links: [Relationship("mac", "a/web", .network), Relationship("mac", "b/web", .network)])
  let filtered = map.filtered(project: "b")
  #expect(filtered.items.map(\.id) == ["mac", "b/web"])
  #expect(filtered.links.map(\.target) == ["b/web"])
}

@Test func executionPathsCanCoexist() {
  let map = RelationshipMap(
    items: [
      MapItem("caller", "External", [], column: 0),
      MapItem("pi", "pi", [], column: 1),
      MapItem("box", "box", [], column: 2, project: "default"),
    ],
    links: [
      Relationship("caller", "box", .running), Relationship("caller", "pi", .delegated),
      Relationship("pi", "box", .running),
    ])
  let visible = map.filtered(project: "default")
  #expect(visible.links.map(\.source) == ["caller", "caller", "pi"])
  #expect(visible.links.map(\.target) == ["box", "pi", "box"])
}

@Test func accessRejoinMergesRecordsAndHandlesUnknownProtocols() {
  var history = AccessHistory()
  let record: JSONValue = ["id": "boot-1", "time": "10:20", "protocol": "future"]
  let batch: JSONValue = ["records": [record]]
  history.apply(.joined(batch))
  history.apply(.interrupted("lost"))
  #expect(!history.live)
  history.apply(.joined(batch))
  history.apply(
    .message(
      event: "records", payload: ["records": [record, ["id": "boot-2", "time": "10:21"], nil]]))
  #expect(history.live)
  #expect(history.records.map(\.id) == ["boot-1", "boot-2"])
  #expect(history.records.first?.transport == "future")
  #expect(history.invalid == 1)
}

@Test func accessHistoryOrdersBySequenceWithinEachBootAndBoundsMemory() throws {
  var history = AccessHistory()
  let decoder = JSONDecoder()
  let events = try ([2, 1] + Array(3...50_001)).map { number in
    try decoder.decode(
      AccessRecord.self, from: Data("{\"id\":\"session-1-\(number)\",\"time\":\"09:00\"}".utf8))
  }
  history.append(events)
  #expect(history.records.count == 50_000)
  #expect(history.records.first?.id == "session-1-2")
  history.apply(.joined(["records": [["id": "second-1", "time": "09:01"]]]))
  #expect(history.records.last?.id == "second-1")
}

@Test func accessFiltersCombineProtocolWithCaseInsensitiveText() {
  let row = RecordRow(
    "boot-1", ["builder · Docker client", "/containers/{id}/json", "refused"], category: "docker")
  for term in ["Builder", "/containers", "REFUSED", ""] {
    #expect(row.matches(query: term, category: "docker"))
    #expect(!row.matches(query: term, category: "http"))
  }
  #expect(!row.matches(query: "unknown", category: ""))
}
