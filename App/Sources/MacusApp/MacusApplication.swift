import Foundation
import MacusAppCore
import SwiftUI
import UniformTypeIdentifiers

/// The optional Macus client window. Views arrive with tasks 5 to 7 of add-native-app; until
/// then the window shows the selected state directory and what discovery found there, and
/// changes nothing.
@main
struct MacusApplication: App {
  @State private var state = StateModel(
    arguments: Array(CommandLine.arguments.dropFirst()),
    environment: ProcessInfo.processInfo.environment,
    settings: DefaultsStateSettings())

  var body: some Scene {
    WindowGroup(AppBundle.name) {
      ConditionView(state: state)
        .frame(minWidth: 480, minHeight: 320)
    }
    Settings {
      StateSettingsView(state: state)
    }
  }
}

private struct ConditionView: View {
  let state: StateModel

  var body: some View {
    VStack(spacing: 8) {
      Text(state.condition.title).font(.title2)
      Text(state.condition.detail)
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      if case .success(let selection) = state.selection {
        Text(selection.directory.path).font(.caption.monospaced()).foregroundStyle(.tertiary)
      }
      Button("Check Again") { state.refresh() }
    }
    .padding()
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
