import Foundation
import MacusAppCore
import MacusUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct MacusApplication: App {
  @State private var connection = ConnectionModel(
    state: StateModel(
      arguments: Array(CommandLine.arguments.dropFirst()),
      environment: ProcessInfo.processInfo.environment,
      settings: DefaultsStateSettings()))

  var body: some Scene {
    Window(AppBundle.name, id: "main") {
      MainView(connection: connection)
        .onAppear { connection.start() }
    }
    .defaultSize(width: 1240, height: 780)
    MenuBarExtra("Macus", systemImage: "shippingbox") { ServerMenu(connection: connection) }
      .menuBarExtraStyle(.window)
    Settings {
      StateSettingsView(state: connection.state)
    }
  }
}

extension ConnectionModel {
  fileprivate var directoryLabel: String {
    (try? state.selection.get().directory.path) ?? "Invalid state directory"
  }
  fileprivate var statusLabel: String {
    guard case .published = state.condition else { return state.condition.title }
    switch link {
    case .connected: return "Connected"
    case .connecting: return "Connecting"
    case .retrying: return "Reconnecting"
    case .stopped, .idle: return "Disconnected"
    }
  }
}

private struct ServerMenu: View {
  let connection: ConnectionModel
  @Environment(\.openWindow) private var openWindow
  @Environment(\.openSettings) private var openSettings
  var body: some View {
    let runtime = connection.runtime.current ? connection.runtime.lastValue : nil
    StatusMenu(
      headline: "Macus " + (runtime?.headline ?? connection.statusLabel),
      detail: connection.directoryLabel,
      tone: connection.link == .connected
        ? (runtime?.isReady == true ? .green : .orange) : .secondary,
      open: {
        openWindow(id: "main")
        NSApp.activate()
      },
      copy: mcpEndpoint.map { url in
        {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(url, forType: .string)
        }
      },
      settings: {
        openSettings()
        NSApp.activate()
      }
    )
    .onAppear {
      connection.start()
      connection.showRuntime(true, in: .menu)
    }
    .onDisappear { connection.showRuntime(false, in: .menu) }
  }

  private var mcpEndpoint: String? {
    guard case .published(let endpoint) = connection.state.condition else { return nil }
    return endpoint.url.appendingPathComponent("mcp").absoluteString
  }
}

private struct MainView: View {
  let connection: ConnectionModel
  @State private var section: Destination? = .overview

  private var showsMap: Bool {
    guard section == .network, case .published = connection.state.condition else { return false }
    return true
  }

  var body: some View {
    Workspace(
      selection: $section, directory: connection.directoryLabel, connection: connection.statusLabel,
      online: connection.link == .connected, immersive: showsMap
    ) {
      switch section ?? .overview {
      case .overview: OverviewView(connection: connection)
      case .access: AccessView(connection: connection)
      case .network: NetworkView(connection: connection)
      case .instances:
        unavailable(
          .instances, "This version of Macus doesn’t yet support enrollment for instance access.")
      case .agents:
        unavailable(
          .agents, "The gateway does not publish agent relationships or delegation events.")
      case .models: unavailable(.models, "The gateway does not publish model providers or budgets.")
      case .policy:
        unavailable(.policy, "The gateway does not publish owner grants or policy drafts.")
      }
    }
    .onChange(of: section, initial: true) { _, page in
      connection.showRuntime(page == .overview || page == .network || page == nil)
      connection.showAccess(page == .access)
    }
    .onDisappear {
      connection.showRuntime(false)
      connection.showAccess(false)
    }
  }

  private func unavailable(_ page: Destination, _ reason: String) -> some View {
    ContentUnavailableView(
      page.rawValue + " unavailable", systemImage: page.symbol, description: Text(reason))
  }
}

private struct StateSettingsView: View {
  let state: StateModel
  @State private var choosing = false
  @State private var refusal: String?

  var body: some View {
    Form {
      LabeledContent("State directory") {
        Text(state.settingsDirectory ?? "Default").textSelection(.enabled)
      }
      if state.selectedByArgument, case .success(let selection) = state.selection {
        Text(
          "This launch uses --state-dir \(selection.directory.path). The choice here applies when Macus is launched without it."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      if let refusal {
        Text(refusal).font(.caption).foregroundStyle(.red)
      }
      HStack {
        Button("Choose…") { choosing = true }
        Button("Use Default") {
          refusal = nil
          state.useDefault()
        }
        .disabled(state.settingsDirectory == nil)
      }
    }
    .padding()
    .frame(width: 480)
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
      guard case .success(let directory) = result else { return }
      do throws(StateSelectionError) {
        try state.choose(directory)
        refusal = nil
      } catch {
        refusal = error.message
      }
    }
  }
}
