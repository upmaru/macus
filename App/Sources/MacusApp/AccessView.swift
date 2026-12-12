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
      let status =
        "\(history.records.count.formatted()) most recent · history from files"
        + (history.invalid > 0 ? " · \(history.invalid) unreadable" : "")
      AccessTable(rows: rows(history), status: status, live: history.live)
    }
  }

  private func rows(_ history: AccessHistory) -> [RecordRow] {
    var rows = [RecordRow]()
    rows.reserveCapacity(history.records.count)
    for index in history.records.indices {
      let record = history.records[index]
      let transport = record.transport ?? "Unknown"
      if let loss = record.lossMarker {
        rows.append(RecordRow(note: "loss:\(record.id)", loss, category: transport))
      }
      rows.append(
        RecordRow(record.id, category: transport) {
          let record = history.records[index]
          let parts = record.time.split(separator: "T", maxSplits: 1)
          let time = parts.last.map(String.init) ?? record.time
          let date = parts.count == 2 ? String(parts[0]) : nil
          let refused = (record.status ?? 0) >= 400
          let outcome = [record.outcome, record.reason].compactMap { $0 }.joined(separator: " · ")
          let bytes = [record.requestBytes, record.responseBytes].map { count in
            count.map { $0.formatted(.byteCount(style: .file)) } ?? "—"
          }.joined(separator: " / ")
          return [
            RecordCell(time, detail: date, mono: true),
            RecordCell(history.caller(record), detail: transport),
            RecordCell(record.method ?? "—", mono: true),
            RecordCell(record.route ?? "—", mono: true),
            RecordCell(
              record.status.map(String.init) ?? "—", mono: true, tone: refused ? .red : nil),
            RecordCell(outcome.isEmpty ? "—" : outcome, tone: refused ? .red : nil),
            RecordCell(record.durationMS.map { "\($0) ms" } ?? "—"),
            RecordCell(bytes),
          ]
        })
    }
    return rows
  }
}
