import Foundation
import MacusAppCore
import Testing

// add-native-app task 8.1: the Info.plist that Packaging/app/build-app.sh puts in Macus.app
// carries the identity the app reports.

private let plist = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().appendingPathComponent("Packaging/app/Info.plist")

@Test func theBundleInfoMatchesTheAppIdentity() throws {
  let data = try Data(contentsOf: plist)
  let info = try #require(
    PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
  #expect(info["CFBundleIdentifier"] as? String == AppBundle.identifier)
  #expect(info["CFBundleName"] as? String == AppBundle.name)
  #expect(info["LSMinimumSystemVersion"] as? String == AppBundle.minimumSystemVersion)
  #expect(info["CFBundleExecutable"] as? String == "MacusApp")
  #expect(info["CFBundlePackageType"] as? String == "APPL")
}
