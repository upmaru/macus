import MacusAppCore
import MacusUI
import SwiftUI

struct NetworkView: View {
  let connection: ConnectionModel
  var body: some View {
    Group {
      if case .published(let endpoint) = connection.state.condition {
        let host = MapItem(
          "host", "This Mac", ["Gateway", endpoint.url.absoluteString], column: 0,
          tone: connection.link == .connected ? .green : .gray)
        if case .runtime(let value, _, true) = connection.overview {
          let appliance = MapItem(
            "runtime", "Appliance", [value.headline, "Incus · \(value.status.incusAccess)"],
            column: 1, tone: value.isReady ? .green : .secondary)
          NetworkMap(
            RelationshipMap(
              items: [host, appliance],
              links: [Relationship("host", "runtime", value.isReady ? .network : .stopped)]))
        } else {
          NetworkMap(RelationshipMap(items: [host], links: []))
            .overlay(alignment: .bottomLeading) {
              Text("Runtime observation unavailable").foregroundStyle(.secondary).padding(20)
            }
        }
      } else {
        ContentUnavailableView(
          connection.state.condition.title, systemImage: "network.slash",
          description: Text(connection.state.condition.detail))
      }
    }
  }
}
