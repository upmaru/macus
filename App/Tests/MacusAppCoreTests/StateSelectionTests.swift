import Foundation
import MacusAppCore
import Testing

// add-native-app task 4.1: the state directory is `--state-dir`, else the Settings choice, else
// the CLI's default, each checked by the CLI's own rule.

// A directory URL whether or not the default exists on this machine.
private let home = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
  ".tama/incus-mac", isDirectory: true)

private func resolve(
  _ arguments: [String] = [], settings: String? = nil, environment: [String: String] = [:]
) throws(StateSelectionError) -> StateSelection {
  try StateSelection.resolve(arguments: arguments, settings: settings, environment: environment)
}

private func refusal(
  _ arguments: [String] = [], settings: String? = nil, environment: [String: String] = [:]
) -> StateSelectionError? {
  do {
    _ = try resolve(arguments, settings: settings, environment: environment)
    return nil
  } catch {
    return error
  }
}

@Test func withoutAChoiceTheCLIDefaultIsSelected() throws {
  #expect(try resolve() == StateSelection(directory: home, source: .standard))
  #expect(
    try resolve(environment: ["MACUS_STATE_DIR": "/private/tmp/a"]).directory.path
      == "/private/tmp/a")
  #expect(
    try resolve(environment: ["TIM_STATE_DIR": "/private/tmp/b"]).directory.path
      == "/private/tmp/b")
  #expect(
    try resolve(environment: ["MACUS_STATE_DIR": "/private/tmp/a", "TIM_STATE_DIR": "/private/b"])
      .directory.path == "/private/tmp/a")
  #expect(refusal(environment: ["MACUS_STATE_DIR": "relative"])?.kind == .invalidEnvironment)
  #expect(
    refusal(environment: ["MACUS_STATE_DIR": "relative"])?.message
      == "MACUS_STATE_DIR must be an absolute path")
}

@Test func theLaunchArgumentWinsOverSettingsAndTheEnvironment() throws {
  let environment = ["MACUS_STATE_DIR": "/private/tmp/env"]
  for arguments in [["--state-dir", "/private/tmp/arg"], ["--state-dir=/private/tmp/arg"]] {
    let selection = try resolve(
      arguments, settings: "/private/tmp/settings", environment: environment)
    #expect(selection.source == .argument)
    #expect(selection.directory.path == "/private/tmp/arg")
  }
  // Arguments macOS or Xcode add at launch are left alone.
  let launched = try resolve(
    ["-psn_0_12345", "-NSDocumentRevisionsDebugMode", "YES", "--state-dir", "/private/tmp/arg"])
  #expect(launched.directory.path == "/private/tmp/arg")
  #expect(try resolve(["-psn_0_12345"]).source == .standard)
}

@Test func anUnusableLaunchArgumentIsRefusedWithoutFallingBack() {
  for arguments in [
    ["--state-dir"], ["--state-dir", "relative"], ["--state-dir="], ["--state-dir", "-psn_0_1"],
    ["--state-dir", "/a", "--state-dir", "/b"], ["--state-dir=/a", "--state-dir", "/a"],
    ["--state-dir", "/a\nb"],
  ] {
    let error = refusal(arguments, settings: "/private/tmp/settings")
    #expect(error?.kind == .invalidArgument, "\(arguments)")
  }
  #expect(refusal(["--state-dir", "/a", "--state-dir", "/b"])?.message == "Duplicate --state-dir")
}

@Test func theSettingsChoiceWinsOverTheEnvironment() throws {
  let selection = try resolve(
    settings: "/private/tmp/settings", environment: ["MACUS_STATE_DIR": "/private/tmp/env"])
  #expect(selection == StateSelection(directory: selection.directory, source: .settings))
  #expect(selection.directory.path == "/private/tmp/settings")

  let error = refusal(settings: "relative")
  #expect(error?.kind == .invalidSettings)
  #expect(error?.message == "The state directory in Settings requires an absolute path")
}

@Test func settingsStoreTheChosenFolderAsAnAbsolutePath() throws {
  #expect(
    try StateSelection.settingsValue(for: URL(fileURLWithPath: "/private/tmp/x/../state/"))
      == "/private/tmp/state")
  #expect(throws: StateSelectionError.self) {
    try StateSelection.settingsValue(for: URL(string: "https://example.com/state")!)
  }
}
