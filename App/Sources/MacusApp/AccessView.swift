import MacusAppCore
import MacusUI
import SwiftUI

struct AccessView: View {
  let connection: ConnectionModel
  var body: some View {
    let history = connection.access
    if let error = history.problem {
      ContentUnavailableView(
        "Access log unavailable", systemImage: "lock.trianglebadge.exclamationmark",
        description: Text(error))
    } else if case .failure(let error) = connection.state.selection {
      ContentUnavailableView(
        "Access log unavailable", systemImage: "folder.badge.questionmark",
        description: Text(error.message))
    } else {
      let source = history.live ? "Live" : "Saved history"
      let status =
        "\(source) · \(history.records.count) records"
        + (history.invalid ? " · Some records were unreadable" : "")
      AccessTable(rows: history.records.map { row($0, history: history) }, status: status)
    }
  }

  private func row(_ record: AccessRecord, history: AccessHistory) -> RecordRow {
    let name = history.caller(record)
    let transport = record.transport ?? "Unknown"
    let time = record.time.split(separator: "T").last.map { String($0.prefix(12)) } ?? record.time
    let loss = record.droppedBefore.map { "\($0) dropped before" }
    let outcome = [record.outcome, record.reason, loss].compactMap { $0 }.joined(separator: " · ")
    let bytes = [record.requestBytes, record.responseBytes].map { count in
      count.map { "\($0) B" } ?? "—"
    }.joined(separator: " / ")
    return RecordRow(
      record.id,
      [
        time, "\(name) · \(transport)", record.method ?? "—", record.path ?? "—",
        record.status.map(String.init) ?? "—", outcome, record.durationMS.map { "\($0) ms" } ?? "—",
        bytes,
      ], category: transport)
  }
}
