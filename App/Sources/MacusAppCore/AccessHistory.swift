import Foundation
import Macus

public struct AccessRecord: Decodable, Sendable, Equatable, Identifiable {
  fileprivate let gatewayID: String?
  fileprivate var position = 0
  public var id: String { gatewayID ?? "file:\(position)" }
  public let time: String
  public let method: String?
  public let path: String?
  public let operation: String?
  public var route: String? { transport == "docker" ? operation ?? path : path }
  public let status: Int?
  public let outcome: String?
  public let reason: String?
  public let certificate: String?
  public let admittedAs: String?
  public let durationMS: Int64?
  public let requestBytes: Int64?
  public let responseBytes: Int64?
  public let droppedBefore: Int?
  public let transport: String?
  public let project: String?
  public let target: String?

  // The gateway allocates a monotonic sequence before its concurrent log writers enqueue.
  var sequence: (boot: Substring, index: UInt64)? {
    guard let dash = id.lastIndex(of: "-"), let index = UInt64(id[id.index(after: dash)...]) else {
      return nil
    }
    return (id[..<dash], index)
  }

  enum CodingKeys: String, CodingKey {
    case gatewayID = "id"
    case time, method, path, operation, status, outcome, reason, certificate, project, target
    case admittedAs = "admitted_as"
    case durationMS = "duration_ms"
    case requestBytes = "request_bytes"
    case responseBytes = "response_bytes"
    case droppedBefore = "dropped_before"
    case transport = "protocol"
  }
}

public struct AccessHistory: Sendable {
  public private(set) var records: [AccessRecord] = []
  public private(set) var live = false
  public private(set) var invalid = 0
  public private(set) var problem: String?
  private var names: [String: String] = [:]
  private var seen = Set<String>()
  private var rowCount = 0
  private typealias SequenceNumber = (boot: Substring, index: UInt64)
  private var fileTail: SequenceNumber?
  private var topicStart: SequenceNumber?
  private(set) var following = true

  public init() {}

  public func caller(_ record: AccessRecord) -> String {
    let name = record.certificate.map { names[$0] ?? String($0.prefix(14)) + "…" }
    var labels = [name].compactMap { $0 }
    if record.admittedAs == "docker" || record.transport == "docker" {
      labels.append("Docker client")
    }
    if let role = record.admittedAs, role != "caller" && role != "docker" {
      labels.append(role)
    }
    return labels.isEmpty ? record.admittedAs ?? "—" : labels.joined(separator: " · ")
  }

  mutating func updateNames(_ names: [String: String]) {
    guard problem == nil else { return }
    self.names = names
  }

  mutating func apply(_ event: ChannelEvent) {
    guard problem == nil else { return }
    switch event {
    case .joined(let payload), .message(event: "records", let payload):
      guard case .array(let entries) = payload["records"] else {
        invalid += 1
        return
      }
      live = true
      let incoming = entries.map { try? $0.decode(AccessRecord.self) }
      for case let record? in incoming where following {
        guard let next = record.sequence else { continue }
        if let start = topicStart, start.boot == next.boot, start.index <= next.index { continue }
        topicStart = next
      }
      append(incoming)
      checkOverlap()
    case .interrupted, .refused: interrupt()
    case .message: break
    }
  }

  mutating func interrupt() {
    live = false
    topicStart = nil
    following = true
  }

  /// Only a file observation advances this cursor. A live burst can arrive long before
  /// the writer flushes the lines between our cursor and the 200-record join reply.
  private mutating func checkOverlap() {
    guard let fileTail, let topicStart, fileTail.boot == topicStart.boot else { return }
    if topicStart.index <= fileTail.index || topicStart.index - fileTail.index == 1 {
      following = false
    }
  }

  mutating func merge(_ batch: AccessBatch) {
    if batch.unsafe {
      self = Self()
      problem = "Macus couldn’t safely read the gateway log in this state directory."
      return
    }
    problem = nil
    if let names = batch.names { self.names = names }
    for case let record? in batch.records {
      guard let next = record.sequence else { continue }
      if let tail = fileTail, tail.boot == next.boot, tail.index >= next.index { continue }
      fileTail = next
    }
    append(batch.records, fromFile: true)
    checkOverlap()
  }

  mutating func append(_ incoming: [AccessRecord?], fromFile: Bool = false) {
    for record in incoming {
      guard let record, record.gatewayID?.isEmpty == false || (fromFile && record.gatewayID == nil)
      else {
        invalid += 1
        continue
      }
      guard seen.insert(record.id).inserted else { continue }
      var insertion = records.endIndex
      // Finish the preceding boot before the new server's join reply, even when the
      // new boot was already visible while the old log was being flushed.
      if fromFile, let start = topicStart, record.sequence?.boot != start.boot {
        while insertion > 0, records[insertion - 1].sequence?.boot == start.boot {
          insertion -= 1
        }
      }
      if let next = record.sequence {
        while insertion > 0, let previous = records[insertion - 1].sequence,
          previous.boot == next.boot, previous.index > next.index
        {
          insertion -= 1
        }
      }
      records.insert(record, at: insertion)
      rowCount += record.rowCount
    }
    var remove = 0
    while rowCount > 50_000 {
      let record = records[remove]
      rowCount -= record.rowCount
      seen.remove(record.id)
      remove += 1
    }
    if remove > 0 { records.removeFirst(remove) }
  }
}

extension AccessRecord {
  public var lossMarker: String? {
    guard let count = droppedBefore, count > 0 else { return nil }
    return "\(count) earlier record\(count == 1 ? "" : "s") dropped"
  }
  fileprivate var rowCount: Int { (droppedBefore ?? 0) > 0 ? 2 : 1 }
}

struct AccessBatch: Sendable {
  var records: [AccessRecord?] = []
  var names: [String: String]?
  var unsafe = false
}

/// One rotation cursor per visible state, retained across topic joins and interruptions.
/// Return only new lines so a late file read never replaces live observations.
actor AccessFileReader {
  nonisolated var directory: URL { log.stateDirectory }
  private let log: GatewayAccessLog
  private var reader: GatewayAccessLog.FollowReader
  private var started = false
  private var position = 0

  init(directory: URL) {
    log = GatewayAccessLog(stateDirectory: directory)
    reader = GatewayAccessLog.FollowReader(log: log)
  }

  func trustNames() -> [String: String] {
    let entries = (try? GatewayTrust.entries(stateDirectory: log.stateDirectory)) ?? []
    return Dictionary(uniqueKeysWithValues: entries.map { ($0.fingerprint, $0.name) })
  }

  func read() -> AccessBatch {
    do {
      let present = try log.validate()
      if !present, started {
        reader = GatewayAccessLog.FollowReader(log: log)
        started = false
      }
      let lines: [String]
      let names = started ? nil : trustNames()
      if started {
        lines = try reader.poll()
      } else {
        let current = try reader.start()
        lines = try reader.recentLines(5_000, current: current)
        started = true
      }
      let decoder = JSONDecoder()
      let records = lines.map { line in
        position += 1
        var record = try? decoder.decode(AccessRecord.self, from: Data(line.utf8))
        record?.position = position
        return record
      }
      return AccessBatch(records: records, names: names)
    } catch {
      started = false
      reader = GatewayAccessLog.FollowReader(log: log)
      return AccessBatch(unsafe: true)
    }
  }
}
