import Foundation
import MacusAppCore
import Testing

// add-native-app task 4.1: the Settings choice is the app's own preference and selects the state
// for launches without `--state-dir`.

@MainActor
private final class MemorySettings: StateSettingsStore {
  var stateDirectory: String?
  init(_ stateDirectory: String? = nil) { self.stateDirectory = stateDirectory }
}

@MainActor
@Test func choosingInSettingsSelectsAndRemembersTheDirectory() throws {
  let fallback = StateFixture.missing()
  let settings = MemorySettings()
  let model = StateModel(
    arguments: [], environment: ["MACUS_STATE_DIR": fallback.path], settings: settings)
  #expect(try model.selection.get() == StateSelection(directory: fallback, source: .standard))
  #expect(model.condition == .stateMissing(fallback))

  let state = try StateFixture(endpoint: false)
  try model.choose(state.directory)
  #expect(settings.stateDirectory == state.directory.path)
  #expect(model.settingsDirectory == state.directory.path)
  #expect(try model.selection.get().source == .settings)
  #expect(model.condition == .notSetUp(state.directory))

  try state.write(
    #"{"schema_version":1,"url":"\#(StateFixture.url)","certificate_fingerprint":"\#(StateFixture.fingerprint)"}"#,
    to: state.endpoint)
  model.refresh()
  guard case .published = model.condition else {
    Issue.record("not published after refresh: \(model.condition)")
    return
  }

  // A later launch uses the remembered choice.
  let relaunched = StateModel(arguments: [], environment: [:], settings: settings)
  #expect(try relaunched.selection.get().directory.path == state.directory.path)

  model.useDefault()
  #expect(settings.stateDirectory == nil)
  #expect(model.condition == .stateMissing(fallback))
  #expect(!FileManager.default.fileExists(atPath: fallback.path))
}

@MainActor
@Test func theLaunchArgumentHoldsWhileSettingsChange() throws {
  let state = try StateFixture(server: false, endpoint: false, credential: false)
  let settings = MemorySettings("/private/tmp/elsewhere")
  let model = StateModel(
    arguments: ["--state-dir", state.directory.path], environment: [:], settings: settings)
  #expect(model.selectedByArgument)
  #expect(model.condition == .notSetUp(state.directory))

  try model.choose(URL(fileURLWithPath: "/private/tmp/other"))
  #expect(settings.stateDirectory == "/private/tmp/other")
  #expect(try model.selection.get().directory == state.directory)
  #expect(model.condition == .notSetUp(state.directory))
}

@MainActor
@Test func anUnusableSelectionIsShownAndNothingElseIsUsed() {
  let settings = MemorySettings("relative")
  let model = StateModel(arguments: [], environment: [:], settings: settings)
  #expect(!model.selectedByArgument)
  guard case .invalidSelection(let error) = model.condition else {
    Issue.record("a relative Settings path was used: \(model.condition)")
    return
  }
  #expect(error.kind == .invalidSettings)
  #expect(model.condition.title == "The state directory selection is invalid")

  let argument = StateModel(arguments: ["--state-dir"], environment: [:], settings: settings)
  #expect(
    argument.condition
      == .invalidSelection(
        StateSelectionError(.invalidArgument, "--state-dir requires an absolute path")))
}
