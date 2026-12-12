import MacusUI
import SwiftUI

@main struct DesignReview: App {
  var body: some Scene {
    Window("Macus · Design Review", id: "design") {
      ReviewWorkspace()
    }.defaultSize(width: 1344, height: 824)
  }
}
