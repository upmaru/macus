import MacusUI
import SwiftUI

struct SetupReview: View {
  @Environment(\.dismiss) private var dismiss
  @State private var stage: ReviewPanel
  @State private var client = "Claude Code"
  init(start: ReviewPanel) { _stage = State(initialValue: start) }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        ForEach([ReviewPanel.welcome, .setup, .connect, .ready]) { step in
          Button(step.rawValue) { stage = step }.buttonStyle(.plain).foregroundStyle(
            stage == step ? Color.accentColor : .secondary)
          if step != .ready {
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
          }
        }
      }
      Divider()
      switch stage {
      case .welcome:
        Text("Welcome to Macus").font(.largeTitle.bold())
        Text("Linux containers and virtual machines on this Mac, run by Incus.")
        Surface("What setup does") {
          Label("Downloads and verifies the exOS appliance.", systemImage: "arrow.down.circle")
          Label("Starts the two background services.", systemImage: "gearshape")
          Label(
            "Uses up to 4 CPUs, 8 GB of memory and 64 GB of disk.", systemImage: "internaldrive")
        }
        Button("Set Up Macus") { stage = .setup }.buttonStyle(.borderedProminent)
      case .setup:
        Text("Setting up Macus").font(.title.bold())
        ProgressView(value: 0.63)
        Text("Preparing the appliance · 63%")
        HStack {
          Button("Preview failure") { stage = .failed }
          Button("Continue") { stage = .connect }.buttonStyle(.borderedProminent)
        }
      case .failed:
        Text("Setup failed").font(.title.bold())
        Label("The appliance download was interrupted.", systemImage: "exclamationmark.triangle")
        Button("Retry") { stage = .setup }.buttonStyle(.borderedProminent)
      case .connect:
        Text("Connect").font(.title.bold())
        Surface("Let this app see your instances") {
          Text("Macus uses its own Incus certificate to read instances and agents.")
          KeyValue("App identity", "Connected")
          KeyValue("Command line tool", "Optional")
          KeyValue("Model server", "Optional")
        }
        Button("Continue") { stage = .ready }.buttonStyle(.borderedProminent)
      default:
        Text("Macus is ready").font(.title.bold())
        Text("Connect the agent you already use over MCP.")
        Picker("Client", selection: $client) {
          ForEach(["Claude Code", "Codex", "Other MCP client"], id: \.self) { Text($0).tag($0) }
        }.pickerStyle(.segmented)
        Surface("Add Macus to \(client)") {
          Text("Use the Macus MCP bridge with this client’s own token file.")
          Text("Delegating a task to pi is optional.").foregroundStyle(.secondary)
        }
        Button("Open workspace") { dismiss() }.buttonStyle(.borderedProminent)
      }
      Spacer()
      HStack {
        Text("Design review · Simulated setup").foregroundStyle(.secondary)
        Spacer()
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }.padding(26).frame(width: 550, height: 465)
  }
}
