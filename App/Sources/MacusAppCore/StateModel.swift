import Foundation
import Observation

/// Where the app keeps the state directory chosen in Settings: the app's own preference, never
/// anything in a state directory.
@MainActor
public protocol StateSettingsStore: AnyObject {
  var stateDirectory: String? { get set }
}

/// The Settings choice in the app's user defaults.
@MainActor
public final class DefaultsStateSettings: StateSettingsStore {
  public static let key = "stateDirectory"

  private let defaults: UserDefaults

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public var stateDirectory: String? {
    get { defaults.string(forKey: Self.key) }
    set { defaults.set(newValue, forKey: Self.key) }
  }
}

/// The selected state directory and what discovery found there.
@MainActor
@Observable
public final class StateModel {
  /// The selection in use, or why there is none.
  public private(set) var selection: Result<StateSelection, StateSelectionError>
  /// What discovery found in the selected state directory.
  public private(set) var condition: EndpointCondition
  /// The directory chosen in Settings, if any. With `--state-dir` at launch it is kept for later
  /// launches but not used by this one.
  public private(set) var settingsDirectory: String?

  /// Called after every `refresh()`, including those `choose(_:)` and `useDefault()` make, so a
  /// connection can follow the selection and its endpoint.
  @ObservationIgnored public var onChange: (@MainActor () -> Void)?

  @ObservationIgnored private let arguments: [String]
  @ObservationIgnored private let environment: [String: String]
  @ObservationIgnored private let settings: any StateSettingsStore

  /// `arguments` are the launch arguments after the executable.
  public init(
    arguments: [String], environment: [String: String], settings: any StateSettingsStore
  ) {
    self.arguments = arguments
    self.environment = environment
    self.settings = settings
    settingsDirectory = settings.stateDirectory
    let selection = Self.select(arguments, settings.stateDirectory, environment)
    self.selection = selection
    condition = Self.discover(selection)
  }

  /// Whether `--state-dir` chose this launch's directory, so Settings applies to later launches.
  public var selectedByArgument: Bool {
    (try? selection.get().source) == .argument
  }

  /// Uses `directory`, chosen in Settings, and keeps it for later launches.
  public func choose(_ directory: URL) throws(StateSelectionError) {
    let value = try StateSelection.settingsValue(for: directory)
    settings.stateDirectory = value
    settingsDirectory = value
    refresh()
  }

  /// Forgets the Settings choice, returning to the CLI's default.
  public func useDefault() {
    settings.stateDirectory = nil
    settingsDirectory = nil
    refresh()
  }

  /// Resolves the selection again and rediscovers its endpoint.
  public func refresh() {
    selection = Self.select(arguments, settingsDirectory, environment)
    condition = Self.discover(selection)
    onChange?()
  }

  private static func select(
    _ arguments: [String], _ settings: String?, _ environment: [String: String]
  ) -> Result<StateSelection, StateSelectionError> {
    Result { () throws(StateSelectionError) in
      try StateSelection.resolve(
        arguments: arguments, settings: settings, environment: environment)
    }
  }

  private static func discover(
    _ selection: Result<StateSelection, StateSelectionError>
  ) -> EndpointCondition {
    switch selection {
    case .success(let selection): EndpointDiscovery.discover(selection)
    case .failure(let error): .invalidSelection(error)
    }
  }
}
