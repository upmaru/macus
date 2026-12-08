import Foundation
import Macus

/// The state directory the app serves: `--state-dir` at launch, else the one chosen in Settings,
/// else the CLI's default (`MACUS_STATE_DIR`, the legacy `TIM_STATE_DIR`, then
/// `~/.tama/incus-mac`). Paths are checked with the CLI's own rule, by the CLI's own function.
///
/// Selecting a state directory only names it. Nothing is created, inspected or repaired here;
/// `EndpointDiscovery` reads it.
public struct StateSelection: Sendable, Equatable {
  public enum Source: String, Sendable, Equatable {
    /// `--state-dir` in the launch arguments. It holds for this launch, whatever Settings says.
    case argument
    /// The directory the owner chose in Settings.
    case settings
    /// The CLI's default.
    case standard
  }

  public static let flag = "--state-dir"

  public let directory: URL
  public let source: Source

  public init(directory: URL, source: Source) {
    self.directory = directory
    self.source = source
  }

  /// Resolves the selection from the launch arguments after the executable, the Settings choice
  /// and the environment.
  ///
  /// Only `--state-dir PATH` and `--state-dir=PATH` are read; other arguments, such as those
  /// macOS adds when it launches an application, are left alone.
  public static func resolve(
    arguments: [String], settings: String?, environment: [String: String]
  ) throws(StateSelectionError) -> StateSelection {
    if let value = try argument(in: arguments) {
      return StateSelection(
        directory: try checked(value, as: .invalidArgument), source: .argument)
    }
    if let settings {
      return StateSelection(
        directory: try checked(settings, as: .invalidSettings), source: .settings)
    }
    do {
      return StateSelection(
        directory: try MacusCLI.stateDirectory(flag: nil, environment: environment),
        source: .standard)
    } catch {
      throw StateSelectionError(.invalidEnvironment, Self.message(error))
    }
  }

  /// The value Settings stores for a chosen directory: its absolute path.
  public static func settingsValue(for directory: URL) throws(StateSelectionError) -> String {
    guard directory.isFileURL else {
      throw StateSelectionError(.invalidSettings, "The state directory must be a local folder")
    }
    let path = directory.standardized.path
    _ = try checked(path, as: .invalidSettings)
    return path
  }

  static func argument(in arguments: [String]) throws(StateSelectionError) -> String? {
    var found: String?
    var index = arguments.startIndex
    while index < arguments.endIndex {
      let argument = arguments[index]
      var value: String?
      if argument == flag {
        let next = arguments.index(after: index)
        guard next < arguments.endIndex else {
          throw StateSelectionError(.invalidArgument, "\(flag) requires an absolute path")
        }
        value = arguments[next]
        index = next
      } else if argument.hasPrefix(flag + "=") {
        value = String(argument.dropFirst(flag.count + 1))
      }
      if let value {
        guard found == nil else {
          throw StateSelectionError(.invalidArgument, "Duplicate \(flag)")
        }
        found = value
      }
      index = arguments.index(after: index)
    }
    return found
  }

  /// The path as a directory URL, by the CLI's own check.
  static func checked(
    _ path: String, as kind: StateSelectionError.Kind
  ) throws(StateSelectionError) -> URL {
    do {
      return try MacusCLI.stateDirectory(flag: path, environment: [:])
    } catch {
      let subject = kind == .invalidSettings ? "The state directory in Settings" : flag
      throw StateSelectionError(kind, "\(subject) requires an absolute path")
    }
  }

  static func message(_ error: any Error) -> String {
    (error as? RuntimeError)?.message ?? "\(error)"
  }
}

/// A state selection that cannot be used. The app shows it and does not fall back to another
/// directory.
public struct StateSelectionError: Error, Sendable, Equatable {
  public enum Kind: String, Sendable, Equatable {
    /// `--state-dir` is repeated, has no value or is not an absolute path.
    case invalidArgument = "invalid_argument"
    /// The Settings choice is not an absolute path.
    case invalidSettings = "invalid_settings"
    /// `MACUS_STATE_DIR` or `TIM_STATE_DIR` is not an absolute path.
    case invalidEnvironment = "invalid_environment"
  }

  public let kind: Kind
  public let message: String

  public init(_ kind: Kind, _ message: String) {
    self.kind = kind
    self.message = message
  }
}
