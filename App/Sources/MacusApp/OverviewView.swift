import Foundation
import MacusAppCore
import SwiftUI

/// The runtime as the `runtime` topic pushes it (add-native-app, decision 8). No controls: the
/// runtime is started, stopped and upgraded with `macus`.
struct OverviewView: View {
  let connection: ConnectionModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        content
      }
      .frame(maxWidth: 640, alignment: .leading)
      .padding(24)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .navigationTitle("Overview")
    .toolbar {
      ToolbarItem {
        Button("Check Again", systemImage: "arrow.clockwise") { connection.refresh() }
          .help("Discover the server again and connect now")
      }
    }
    .onAppear { connection.showRuntime(true) }
    .onDisappear { connection.showRuntime(false) }
  }

  @ViewBuilder private var content: some View {
    switch connection.overview {
    case .notSetUp(let condition):
      Notice(
        symbol: "shippingbox", title: condition.title, detail: condition.detail,
        command: condition.recovery)
    case .connecting:
      Notice(symbol: "network", title: "Connecting to the Macus server…", progress: true)
      endpointFacts
    case .serverNotRunning(let last):
      Notice(
        symbol: "bolt.horizontal.circle", title: "The Macus server is not running",
        detail:
          "This window connects by itself when the server publishes its endpoint again.",
        command: startCommand)
      if let last { stale(last) }
    case .reconnecting(let failure, let last):
      Notice(
        symbol: "arrow.triangle.2.circlepath", title: "Reconnecting…",
        detail: Overview.explain(failure), progress: true)
      if let last { stale(last) }
    case .refused(let failure):
      Notice(
        symbol: "lock.trianglebadge.exclamationmark", title: "The server refused this app",
        detail: Overview.explain(failure), command: startCommand)
    case .waiting:
      Notice(symbol: "hourglass", title: "Waiting for the runtime's status…", progress: true)
      endpointFacts
    case .runtimeUnavailable(let reason, let current):
      Notice(
        symbol: "exclamationmark.triangle", title: "The runtime cannot be observed",
        detail: Self.explain(reason), command: reason == "runtime_unavailable" ? startCommand : nil)
      if !current { NotCurrent() }
      endpointFacts
    case .unreadable:
      Notice(
        symbol: "questionmark.diamond", title: "The server sent a status this app cannot read",
        detail: "Update the app to match the server's version.")
    case .runtime(let value, let receivedAt, let current):
      RuntimeCard(value: value, receivedAt: receivedAt, current: current)
      if let error = value.status.lastError { LastError(text: error) }
      endpointFacts
      IncusFacts(value: value, current: current)
    }
  }

  private func stale(_ last: RuntimeValue) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Last known").font(.headline).foregroundStyle(.secondary)
      RuntimeCard(value: last, receivedAt: nil, current: false)
    }
  }

  @ViewBuilder private var endpointFacts: some View {
    if case .published(let endpoint) = connection.state.condition {
      Facts(title: "Gateway") {
        Fact("Endpoint", endpoint.url.absoluteString)
        Fact("Certificate", String(endpoint.fingerprint.prefix(16)) + "…")
        if case .success(let selection) = connection.state.selection {
          Fact("State directory", selection.directory.path)
        }
      }
    }
  }

  private var startCommand: String? {
    guard case .success(let selection) = connection.state.selection else { return nil }
    return EndpointCondition.notSetUp(selection.directory).recovery
  }

  static func explain(_ reason: String) -> String {
    switch reason {
    case "runtime_unavailable":
      "The server cannot reach the Macus runtime service. It may not be running."
    case "observer_restarted": "The server is restarting its observer of the runtime."
    default: "The server reports: \(reason)."
    }
  }
}

private struct RuntimeCard: View {
  let value: RuntimeValue
  /// When the status arrived, to count uptime on; `nil` for a status that is no longer current.
  let receivedAt: Date?
  let current: Bool

  var body: some View {
    HStack(alignment: .center, spacing: 14) {
      Circle()
        .fill(current ? color : .secondary)
        .frame(width: 14, height: 14)
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(value.headline).font(.title.weight(.semibold))
          if !current { NotCurrent() }
        }
        HStack(spacing: 6) {
          if let phase = value.phaseText {
            Text(phase)
          }
          if let receivedAt, current {
            TimelineView(.periodic(from: receivedAt, by: 1)) { context in
              Text(duration(value.elapsed(receivedAt: receivedAt, now: context.date)))
                .monospacedDigit()
            }
          }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
  }

  private var color: Color {
    switch value.tone {
    case .ready: .green
    case .busy: .orange
    case .stopped: .gray
    case .failed: .red
    }
  }

  private func duration(_ seconds: Int) -> String {
    let text = Duration.seconds(seconds).formatted(
      .units(
        allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    return value.isReady ? "Up \(text)" : "for \(text)"
  }
}

private struct IncusFacts: View {
  let value: RuntimeValue
  let current: Bool

  var body: some View {
    Facts(title: "Incus", badge: current && value.incusCurrent ? nil : "Not current") {
      switch value.incus {
      case .closed:
        Fact("Status", value.status.operation == "upgrade" ? "Closed for the upgrade" : "Closed")
      case .reading:
        Fact("Status", "Reading…")
      case .open(let version, let resources):
        Fact("Version", figure(version) { $0 })
        switch resources {
        case .value(let resources):
          Fact("CPUs", "\(resources.cpus)")
          Fact(
            "Memory",
            "\(bytes(resources.memoryUsed)) used of \(bytes(resources.memoryTotal))")
          Fact("Disk", bytes(resources.diskTotal))
        case .unavailable(let reason):
          Fact("Resources", "Unavailable (\(reason))")
        }
      }
    }
  }

  private func figure<T>(_ figure: IncusFigure<T>, _ text: (T) -> String) -> String {
    switch figure {
    case .value(let value): text(value)
    case .unavailable(let reason): "Unavailable (\(reason))"
    }
  }

  private func bytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .memory))
  }
}

private struct LastError: View {
  let text: String

  var body: some View {
    Label {
      Text(text).textSelection(.enabled)
    } icon: {
      Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.red.opacity(0.08), in: .rect(cornerRadius: 8))
  }
}

private struct Notice: View {
  let symbol: String
  let title: String
  var detail: String? = nil
  var command: String? = nil
  var progress = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        if progress {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: symbol).font(.title2).foregroundStyle(.secondary)
        }
        Text(title).font(.title2.weight(.semibold))
      }
      if let detail {
        Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if let command {
        HStack {
          Text(command)
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
          Button("Copy", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
          }
          .labelStyle(.iconOnly)
          .help("Copy the command")
        }
      }
    }
  }
}

private struct NotCurrent: View {
  var body: some View {
    Text("Not current")
      .font(.caption.weight(.medium))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(.yellow.opacity(0.25), in: .capsule)
  }
}

private struct Facts<Content: View>: View {
  let title: String
  var badge: String? = nil
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Text(title).font(.headline)
        if badge != nil { NotCurrent() }
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        content
      }
    }
  }
}

private struct Fact: View {
  let label: String
  let value: String

  init(_ label: String, _ value: String) {
    self.label = label
    self.value = value
  }

  var body: some View {
    GridRow {
      Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
      Text(value).textSelection(.enabled)
    }
  }
}
