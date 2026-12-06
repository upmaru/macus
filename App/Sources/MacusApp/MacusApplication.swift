import MacusAppCore
import SwiftUI

/// The optional Macus client window. Views arrive with tasks 5 to 7 of add-native-app; until
/// then it opens one empty window and changes nothing.
@main
struct MacusApplication: App {
  var body: some Scene {
    WindowGroup(AppBundle.name) {
      Text("Macus")
        .frame(minWidth: 480, minHeight: 320)
    }
  }
}
