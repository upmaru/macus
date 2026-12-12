import Foundation
import MacusAppCore
import MacusUI
import SwiftUI

/// The runtime as the `runtime` topic pushes it (add-native-app, decision 8). No controls: the
/// runtime is started, stopped and upgraded with `macus`.
struct OverviewView: View {
  let connection: ConnectionModel

  var body: some View {
    WorkspacePage {
      PageHeader(
        "Overview",
        actions: {
          Button("Check Again", systemImage: "arrow.clockwise") { connection.refresh() }
            .labelStyle(.iconOnly).buttonStyle(.glass)
            .help("Discover the server again and connect now")
        })
      content
    }
  }

  @ViewBuilder private var content: some View {
    switch connection.overview {
    case .notSetUp(let condition):
      Notice(
        symbol: "shippingbox", title: condition.title, detail: setupDetail(condition),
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
      HStack(alignment: .top, spacing: WorkspaceStyle.spacing) {
        endpointFacts
        IncusFacts(value: value, current: current)
      }.fixedSize(horizontal: false, vertical: true)
    }
    PageNote(
      "Start, stop and upgrade the runtime with `macus` in Terminal. Quitting Macus.app changes nothing."
    )
  }

  // The notice already presents the recovery command in a copyable field.
  private func setupDetail(_ condition: EndpointCondition) -> String {
    switch condition {
    case .stateMissing: "Run this command in Terminal to create the state directory."
    case .notSetUp: "Run this command in Terminal to start the server in the selected directory."
    case .credentialMissing:
      "The local credential is missing or its permissions are too open. Start the server to prepare it."
    case .malformedEndpoint:
      "Macus could not read the endpoint. Restart the server to publish it again."
    default: condition.detail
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
      Surface("Gateway") {
        Field("Endpoint", endpoint.url.absoluteString, mono: true)
        let mcp = endpoint.url.appendingPathComponent("mcp").absoluteString
        Field("MCP", mcp, mono: true, note: "Tools: search, execute · needs a bearer credential") {
          Button("Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(mcp, forType: .string)
          }.controlSize(.small).accessibilityLabel("Copy MCP endpoint")
        }
        Field("Certificate", "SHA-256 " + Self.abbreviate(endpoint.fingerprint), mono: true)
        if case .success(let selection) = connection.state.selection {
          Field("State directory", selection.directory.path, mono: true)
        }
      }.frame(maxHeight: .infinity, alignment: .top)
    }
  }

  /// The first and last two bytes of a certificate fingerprint, as the board shows it.
  static func abbreviate(_ fingerprint: String) -> String {
    let hex = fingerprint.filter(\.isHexDigit).uppercased()
    guard hex.count >= 8 else { return fingerprint }
    let pairs = stride(from: 0, to: hex.count - 1, by: 2).map {
      String(hex[hex.index(hex.startIndex, offsetBy: $0)...].prefix(2))
    }
    return (pairs.prefix(2) + ["…"] + pairs.suffix(2)).joined(separator: ":")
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
    if let receivedAt, current {
      TimelineView(.periodic(from: receivedAt, by: 1)) { context in
        let elapsed = duration(value.elapsed(receivedAt: receivedAt, now: context.date))
        let details = [value.phaseText, elapsed, value.isReady ? "Incus open to clients" : nil]
          .compactMap { $0 }.joined(separator: " · ")
        OverviewHeader(value.headline, detail: details, tone: color)
      }
    } else {
      OverviewHeader(value.headline, detail: "Not current", tone: .secondary)
    }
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
    return value.isReady ? "Running for \(text)" : "for \(text)"
  }
}

private struct IncusFacts: View {
  let value: RuntimeValue
  let current: Bool

  var body: some View {
    Surface("Incus") {
      if !current || !value.incusCurrent { NotCurrent() }
      switch value.incus {
      case .closed:
        Field(
          "Status", value.status.operation == "upgrade" ? "Closed for the upgrade" : "Closed")
      case .reading:
        Field("Status", "Reading…")
      case .open(let version, let resources):
        Field("Version", figure(version) { $0 })
        switch resources {
        case .value(let resources):
          Field("CPUs", "\(resources.cpus)")
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              Text("Memory").font(.caption).foregroundStyle(.secondary)
              Spacer()
              Text("\(gib(resources.memoryUsed)) of \(bytes(resources.memoryTotal))").font(.callout)
            }
            Meter(
              resources.memoryTotal > 0
                ? Double(resources.memoryUsed) / Double(resources.memoryTotal) : 0)
          }
          Field("Disk", bytes(resources.diskTotal))
        case .unavailable(let reason):
          Field("Resources", "Unavailable (\(reason))")
        }
      }
    }.frame(maxHeight: .infinity, alignment: .top)
  }

  private func gib(_ count: Int64) -> String {
    (Double(count) / 1_073_741_824).formatted(.number.precision(.fractionLength(1)))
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
