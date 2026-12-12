import Foundation
import Macus

public struct AccessRecord: Decodable, Sendable, Equatable, Identifiable {
  public let id: String
  public let time: String
  public let method: String?
  public let path: String?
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
    case id, time, method, path, status, outcome, reason, certificate, project, target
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
  public private(set) var invalid = false
  public private(set) var names: [String: String] = [:]
  public private(set) var problem: String?
  private var seen = Set<String>()

  public init() {}
  public func caller(_ record: AccessRecord) -> String {
    if let fingerprint = record.certificate {
      return names[fingerprint] ?? String(fingerprint.prefix(14)) + "…"
    }
    return record.admittedAs ?? "—"
  }

  mutating func apply(_ event: ChannelEvent) {
    guard problem == nil else { return }
    switch event {
    case .joined(let payload), .message(event: "records", let payload):
      guard case .array(let entries) = payload["records"] else {
        invalid = true
        return
      }
      live = true
      append(entries.map { try? $0.decode(AccessRecord.self) })
    case .interrupted, .refused: live = false
    case .message: break
    }
  }

  mutating func append(_ incoming: [AccessRecord?]) {
    for record in incoming {
      guard let record, !record.id.isEmpty else {
        invalid = true
        continue
      }
      guard seen.insert(record.id).inserted else { continue }
      var insertion = records.endIndex
      if let next = record.sequence {
        while insertion > 0, let previous = records[insertion - 1].sequence,
          previous.boot == next.boot, previous.index > next.index
        {
          insertion -= 1
        }
      }
      records.insert(record, at: insertion)
    }
    if records.count > 5000 {
      let extra = records.count - 5000
      for record in records.prefix(extra) { seen.remove(record.id) }
      records.removeFirst(extra)
    }
  }

  mutating func interrupt() { live = false }

  mutating func load(_ lines: [String], directory: URL) {
    let entries = (try? GatewayTrust.entries(stateDirectory: directory)) ?? []
    names.removeAll(keepingCapacity: true)
    for entry in entries { names[entry.fingerprint] = entry.name }
    let decoder = JSONDecoder()
    append(lines.map { try? decoder.decode(AccessRecord.self, from: Data($0.utf8)) })
  }

  static var unavailable: Self {
    var value = Self()
    value.problem = "Macus couldn’t safely read the gateway log in this state directory."
    return value
  }
}

/// One reader per offline interval. Serial access preserves the rotation cursor and keeps
/// disk reads off the main actor. A replacement directory always gets a fresh reader.
actor AccessFileReader {
  private let log: GatewayAccessLog
  private var reader: GatewayAccessLog.FollowReader
  private var history = AccessHistory()
  private var started = false

  init(directory: URL) {
    log = GatewayAccessLog(stateDirectory: directory)
    reader = GatewayAccessLog.FollowReader(log: log)
  }

  func read() -> AccessHistory {
    do {
      guard try log.validate() else {
        reset()
        return history
      }
      let lines: [String]
      if started {
        lines = try reader.poll()
      } else {
        let current = try reader.start()
        lines = try reader.recentLines(5000, current: current)
        started = true
      }
      history.load(lines, directory: log.stateDirectory)
      return history
    } catch {
      reset()
      return .unavailable
    }
  }

  private func reset() {
    started = false
    history = AccessHistory()
    reader = GatewayAccessLog.FollowReader(log: log)
  }
}
