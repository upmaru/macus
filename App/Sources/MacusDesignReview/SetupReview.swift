import MacusUI
import SwiftUI

/// The first-run flow as the board shows it: a full window over the workspace.
struct SetupReview: View {
  @State private var stage: ReviewPanel
  @State private var client = "Claude Code"
  let close: () -> Void
  init(start: ReviewPanel, close: @escaping () -> Void) {
    _stage = State(initialValue: start)
    self.close = close
  }

  private static let steps: [ReviewPanel] = [.welcome, .setup, .connect, .ready]
  private var position: Int {
    Self.steps.firstIndex(of: stage == .failed ? .setup : stage) ?? 0
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 2) {
        ForEach(Self.steps.indices, id: \.self) { index in
          let step = Self.steps[index]
          let title = step == .setup ? "Set up" : step.rawValue
          Button {
            stage = step
          } label: {
            Text(index < position ? "✓ " + title : title)
              .font(.caption.weight(index == position ? .semibold : .regular))
              .foregroundStyle(
                index < position ? Color.green : index == position ? .primary : .secondary
              )
              .padding(.horizontal, 10).frame(height: 22)
              .background {
                if index == position { Capsule().fill(.background) }
              }.contentShape(.capsule)
          }.buttonStyle(.plain)
        }
      }.padding(2).background(Color.secondary.opacity(0.12), in: .capsule).padding(.top, 14)
      ScrollView {
        VStack(alignment: .leading, spacing: 16) { page }
          .frame(width: 560, alignment: .leading).padding(.vertical, 28)
          .frame(maxWidth: .infinity)
      }
      HStack {
        Text("Design review · Simulated setup").font(.caption).foregroundStyle(.tertiary)
        Spacer()
        Button("Close", action: close).keyboardShortcut(.cancelAction)
      }.padding(12)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(WorkspaceStyle.canvas)
  }

  @ViewBuilder private var page: some View {
    switch stage {
    case .welcome:
      VStack(spacing: 10) {
        Image(systemName: "server.rack").font(.system(size: 26)).foregroundStyle(.white)
          .frame(width: 56, height: 56)
          .background(.blue.gradient, in: .rect(cornerRadius: 13))
        Text("Welcome to Macus").font(.largeTitle.bold())
        Text(
          "Linux containers and VMs on this Mac, run by Incus. Your coding agents can use them over MCP and hand work to agents inside them."
        ).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(width: 470)
      }.frame(maxWidth: .infinity)
      Surface("What setup does") {
        point(
          "arrow.down",
          "**Downloads the 412 MB exOS appliance** and checks it against the digest this version of Macus ships with."
        )
        point(
          "gearshape",
          "**Starts two background services** that keep running when you quit the app, so your instances stay up."
        )
        point(
          "internaldrive",
          "**Uses up to 4 CPUs, 8 GB memory and a 64 GB disk** in `~/.tama/incus-mac`. The disk only takes the space it uses."
        )
        Text("Usually about 3 minutes, mostly the download.").font(.caption).foregroundStyle(
          .secondary)
      }
      HStack {
        PageNote("Prefer Terminal? `macus start` does the same.")
        Spacer()
        Button("Set Up") { stage = .setup }.buttonStyle(.borderedProminent)
      }
    case .setup, .failed:
      let failed = stage == .failed
      VStack(alignment: .leading, spacing: 4) {
        Text(failed ? "Setup stopped at First boot" : "Setting up Macus").font(.title.bold())
        Text(
          failed
            ? "Try again picks up from this step. Your download and disk are kept."
            : "You can close this window or quit the app. Setup keeps going, and the app shows where it is when you open it again."
        ).foregroundStyle(.secondary)
      }
      VStack(alignment: .leading, spacing: 4) {
        Meter(failed ? 0.71 : 0.16, tint: failed ? .red : .accentColor)
        HStack {
          Text(failed ? "Step 7 of 8 · 71%" : "Step 2 of 8 · 16%")
          Spacer()
          Text(failed ? "Stopped" : "About 2 min left")
        }.font(.caption).foregroundStyle(.secondary)
      }
      VStack(spacing: 0) {
        ForEach(Self.setupSteps.indices, id: \.self) { index in
          step(index, failed: failed)
          if index < Self.setupSteps.count - 1 { Divider() }
        }
      }.background(.background, in: .rect(cornerRadius: WorkspaceStyle.radius))
        .overlay {
          RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
        }
      if failed {
        HStack {
          PageNote("Diagnostics stay on this Mac unless you copy them.")
          Spacer()
          Button("Copy Diagnostics") {}
          Button("Try Again") { stage = .setup }.buttonStyle(.borderedProminent)
        }
      } else {
        HStack {
          PageNote("Runs this app’s `macus start` · state in `~/.tama/incus-mac`")
          Spacer()
          Button("Preview Failure") { stage = .failed }
          Button("Continue") { stage = .connect }.buttonStyle(.borderedProminent)
        }
      }
    case .connect:
      Text("Connect").font(.title.bold())
      Surface {
        HStack(alignment: .top) {
          VStack(alignment: .leading, spacing: 3) {
            Text("Let this app see your instances").fontWeight(.semibold)
            PageNote(
              "Macus.app gets its own certificate, separate from the `incus` command. It reads instances and agents and never changes them. Revoke it any time with `incus config trust remove`."
            )
          }
          Spacer()
          Text("✓ Connected").font(.callout).foregroundStyle(.green)
        }
      }
      Surface {
        HStack(alignment: .top) {
          VStack(alignment: .leading, spacing: 3) {
            Text("Command line tool").fontWeight(.semibold)
            PageNote(
              "Links this app’s `macus` into `~/.local/bin`, so your agents can start the MCP bridge. An existing `macus` is never replaced."
            )
          }
          Spacer()
          Button("Link") {}
        }
      }
      Surface {
        Text("Add a model server · optional").fontWeight(.semibold)
        PageNote(
          "For agents that run in instances, such as pi. A server on this Mac or your network, like a Mac Studio or DGX Spark. You can add API providers later with `macus models add`."
        )
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
          ForEach(["Name", "URL", "Model"], id: \.self) { label in
            GridRow {
              Text(label).font(.callout)
              TextField(label, text: .constant("")).textFieldStyle(.roundedBorder).labelsHidden()
            }
          }
          GridRow {
            Text("At a time").font(.callout)
            HStack {
              TextField("At a time", text: .constant("1")).textFieldStyle(.roundedBorder)
                .labelsHidden().frame(width: 50)
              Text("requests the server takes at once; more wait in line").font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
        HStack {
          Spacer()
          Button("Skip") {}
          Button("Check and Add") {}
        }
      }
      HStack {
        Spacer()
        Button("Continue") { stage = .ready }.buttonStyle(.borderedProminent)
      }
    default:
      Text("Now connect the agent you already use. It talks to Macus over MCP.").font(
        .title3.weight(.semibold))
      CapsuleTabs(
        selection: $client,
        [
          ("Claude Code", "Claude Code"), ("Codex", "Codex"),
          ("Other MCP client", "Other MCP client"),
        ])
      Surface {
        instruction(
          "1. Add Macus to \(client)",
          "Paste this in Terminal. The token file was just made for \(client); its secret never goes on your clipboard.",
          command: client == "Codex"
            ? "codex mcp add macus -- macus mcp --token-file ~/.tama/incus-mac/clients/codex.token"
            : "claude mcp add macus -- macus mcp --token-file ~/.tama/incus-mac/clients/claude.token"
        )
        Divider()
        instruction(
          "2. Install the delegation skill",
          "Teaches \(client) how to hand a task to pi: prepare a worktree, mount it, start, steer and review.",
          command: "macus skill install " + (client == "Codex" ? "codex" : "claude"))
        Divider()
        VStack(alignment: .leading, spacing: 3) {
          Text("3. Try it").fontWeight(.semibold)
          Text("In a repository inside a shared folder, ask:").font(.callout).foregroundStyle(
            .secondary)
          Text(
            "“Hand the flaky test fix to pi on local-spark, and review its diff before committing.”"
          )
          .font(.callout).italic()
        }
      }
      PageNote(
        "The token lets \(client) search and run operations, mount shared folders into instances and start pi tasks. New instances and writable mounts still ask you first, in Waiting for you. Revoke it in Access Log or with `macus server token revoke`."
      )
      HStack {
        Spacer()
        Button("Open Macus", action: close).buttonStyle(.borderedProminent)
      }
    }
  }

  private func point(_ symbol: String, _ text: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 9) {
      Image(systemName: symbol).foregroundStyle(.blue).frame(width: 16)
      Text(LocalizedStringKey(text)).font(.callout).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func instruction(_ title: String, _ detail: String, command: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).fontWeight(.semibold)
      Text(detail).font(.callout).foregroundStyle(.secondary)
      HStack {
        Text(verbatim: command).font(WorkspaceStyle.mono).textSelection(.enabled).lineLimit(1)
          .truncationMode(.middle)
        Spacer()
        Button("Copy") {}.controlSize(.small)
      }.padding(8).background(WorkspaceStyle.band, in: .rect(cornerRadius: 7))
    }
  }

  private static let setupSteps: [(String, String)] = [
    (
      "Check this Mac",
      "Apple silicon, macOS 26.2 and Apple’s Virtualization framework are available, with 212 GB free."
    ),
    (
      "Download the exOS appliance",
      "exOS is a small NixOS-based system with Incus, ZFS and QEMU, built and published by Upmaru. This is the only large download."
    ),
    (
      "Verify the download",
      "Checks its SHA-256 against the digest built into this version of Macus. Nothing runs until it matches."
    ),
    ("Prepare the disk", "Unpacks the appliance and creates the 64 GB disk in ~/.tama/incus-mac."),
    (
      "Start the background services",
      "Two login services that keep Macus running when you quit this app or restart the Mac."
    ),
    (
      "Create the virtual machine",
      "4 CPUs and 8 GB memory, run by Apple’s Virtualization framework."
    ),
    (
      "First boot",
      "exOS starts for the first time, sets up ZFS storage and the network, and configures Incus."
    ),
    (
      "Open Incus and the gateway",
      "Incus starts accepting clients at https://127.0.0.1:8443, with a certificate made for this Mac."
    ),
  ]
  private static let durations = ["2 s", "48 s", "6 s", "11 s", "1 s", "2 s"]

  private func step(_ index: Int, failed: Bool) -> some View {
    let current = failed ? 6 : 1
    let done = index < current
    let (title, detail) = Self.setupSteps[index]
    return HStack(alignment: .top, spacing: 10) {
      Group {
        if done {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if index == current {
          if failed {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
          } else {
            ProgressView().controlSize(.small)
          }
        } else {
          Text("\(index + 1)").font(.caption).foregroundStyle(.secondary)
        }
      }.frame(width: 18)
      VStack(alignment: .leading, spacing: 3) {
        HStack {
          Text(title).font(.callout.weight(index == current ? .semibold : .regular))
            .foregroundStyle(index > current ? .secondary : .primary)
          Spacer()
          if done {
            Text(failed ? Self.durations[index] : "2 s").font(.caption).foregroundStyle(.secondary)
          } else if index == current {
            Text(failed ? "after 2 min" : "21 s").font(.caption).foregroundStyle(.secondary)
          }
        }
        if !done || !failed {
          Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
        }
        if index == current && !failed {
          Meter(180.0 / 412.0)
          Text("180 MB of 412 MB · 8.6 MB/s · 27 s left").font(
            .system(size: 10.5, design: .monospaced)
          )
          .foregroundStyle(.secondary)
        }
        if index == current && failed {
          Text(
            "exOS didn’t report ready within 120 s. Nothing was deleted: the downloaded appliance and the disk are kept, so trying again skips straight to this step."
          ).font(.caption).fixedSize(horizontal: false, vertical: true)
          Text("guest did not report ready (phase: waiting for agent)")
            .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.red)
        }
      }
    }.padding(.horizontal, 12).padding(.vertical, 9)
      .background(index == current ? (failed ? Color.red : .blue).opacity(0.05) : .clear)
  }
}
