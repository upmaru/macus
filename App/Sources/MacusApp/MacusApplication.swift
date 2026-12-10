import Foundation
import MacusAppCore
import SwiftUI
import UniformTypeIdentifiers

/// The optional Macus client window. The Overview shows the selected state's runtime from the
/// gateway's live channel; instances, processes and the access log arrive with tasks 5.2 to 7
/// of add-native-app. The app changes nothing.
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
        .frame(minWidth: 720, minHeight: 440)
        .onAppear { connection.start() }
    }
    Settings {
      StateSettingsView(state: connection.state)
    }
  }
}

private enum Section: String, Hashable, CaseIterable, Identifiable {
  case overview = "Overview"
  var id: Self { self }
  var symbol: String {
    switch self {
    case .overview: "gauge.with.dots.needle.33percent"
    }
  }
}

private struct MainView: View {
  let connection: ConnectionModel
  @State private var section: Section? = .overview

  var body: some View {
    NavigationSplitView {
      List(Section.allCases, selection: $section) { section in
        Label(section.rawValue, systemImage: section.symbol)
      }
      .navigationSplitViewColumnWidth(min: 160, ideal: 180)
    } detail: {
      switch section {
      case .overview?: OverviewView(connection: connection)
      case nil: Text("Select a section").foregroundStyle(.secondary)
      }
    }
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
