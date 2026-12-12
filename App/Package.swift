// swift-tools-version: 6.4
import PackageDescription

// The optional macOS client application (add-native-app). It is its own package so that the
// headless `macus` package, its Homebrew formula and install-local.sh never resolve, fetch or
// build the app or its UI dependencies. It depends on the root package by path and uses only
// the public API of `Macus`.
let package = Package(
  name: "macus-app",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "MacusApp", targets: ["MacusApp"])
  ],
  dependencies: [
    .package(name: "macus", path: "..")
  ],
  targets: [
    // Models, gateway clients and log reading. No SwiftUI, AppKit or terminal view, so it is
    // unit-testable.
    .target(name: "MacusAppCore", dependencies: [.product(name: "Macus", package: "macus")]),
    .target(name: "MacusUI"),
    .executableTarget(name: "MacusDesignReview", dependencies: ["MacusUI"]),
    // SwiftTerm joins this target with the terminal (task 6.4), not before: building it needs
    // Xcode's separate Metal Toolchain component.
    .executableTarget(name: "MacusApp", dependencies: ["MacusAppCore", "MacusUI"]),
    .testTarget(
      name: "MacusAppCoreTests",
      dependencies: ["MacusUI", "MacusAppCore", .product(name: "Macus", package: "macus")],
      // Read by path: the frames the server's own test records and checks.
      exclude: ["Fixtures"]),
  ],
  swiftLanguageModes: [.v6]
)
