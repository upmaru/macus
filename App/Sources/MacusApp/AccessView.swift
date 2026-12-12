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
        + (history.invalid > 0 ? " · \(history.invalid) unreadable" : "")
      AccessTable(rows: rows(history), status: status)
    }
  }

  private func rows(_ history: AccessHistory) -> [RecordRow] {
    var rows = [RecordRow]()
    rows.reserveCapacity(history.records.count)
    for index in history.records.indices {
      let record = history.records[index]
      let transport = record.transport ?? "Unknown"
      if let loss = record.lossMarker {
        rows.append(
          RecordRow("loss:\(record.id)", [record.time, "", "", loss], category: transport))
      }
      rows.append(
        RecordRow(record.id, category: transport) {
          let record = history.records[index]
          let time = record.time.replacingOccurrences(of: "T", with: " ")
          let caller = history.caller(record)
          let outcome = [record.outcome, record.reason].compactMap { $0 }.joined(separator: " · ")
          let bytes = [record.requestBytes, record.responseBytes].map { count in
            count.map { "\($0) B" } ?? "—"
          }.joined(separator: " / ")
          return [
            time, transport == "docker" ? caller : "\(caller) · \(transport)", record.method ?? "—",
            record.route ?? "—",
            record.status.map(String.init) ?? "—", outcome,
            record.durationMS.map { "\($0) ms" } ?? "—",
            bytes,
          ]
        })
    }
    return rows
  }
}
