import MacusUI
import SwiftUI

@main struct DesignReview: App {
  @State private var commands = ReviewCommands()
  var body: some Scene {
    Window("Macus · Design Review", id: "design") {
      ReviewWorkspace(commands: commands)
    }.defaultSize(width: 1344, height: 824)
      // Review-only screens open from the menu bar, so the window's toolbar matches Macus.app.
      .commands {
        CommandMenu("Review") {
          ForEach(ReviewPanel.allCases) { item in
            Button(item.rawValue) { commands.panel = item }
          }
          Divider()
          Button("Reset Examples") { commands.resets += 1 }
        }
      }
  }
}

/// Requests from the Review menu to the workspace.
@MainActor @Observable final class ReviewCommands {
  var panel: ReviewPanel?
  var resets = 0
}
