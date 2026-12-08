import Foundation
import Macus

/// What the selected state directory says about its server, from the CLI's own discovery
/// (`GatewayEndpoint.locate`): its published endpoint, or the one condition that stopped
/// discovery. Discovery only reads; no condition is repaired, and nothing is created.
public enum EndpointCondition: Sendable, Equatable {
  /// The server's published URL and certificate, with the local CLI credential.
  case published(GatewayEndpoint)
  /// The state directory does not exist.
  case stateMissing(URL)
  /// The state directory exists, but no server has published its endpoint there.
  case notSetUp(URL)
  /// The endpoint is published, but the local CLI credential is missing or not owner-private.
  case credentialMissing(URL)
  /// The state directory, an ancestor, its gateway directory or one of its files has an owner,
  /// type or mode the CLI refuses.
  case unsafeOwnership(String)
  /// `endpoint.json` is not the metadata the server publishes.
  case malformedEndpoint(URL)
  /// The file system refused a read discovery needed.
  case unreadable(String)
  /// The selection itself cannot be used.
  case invalidSelection(StateSelectionError)

  /// One line for the window.
  public var title: String {
    switch self {
    case .published: "Macus server found"
    case .stateMissing, .notSetUp: "Macus is not set up here"
    case .credentialMissing: "The local credential is missing"
    case .unsafeOwnership: "The state directory is not safe to use"
    case .malformedEndpoint: "The server's endpoint is malformed"
    case .unreadable: "The state directory cannot be read"
    case .invalidSelection: "The state directory selection is invalid"
    }
  }

  /// What the owner can do about it, naming the command for the selected state directory where
  /// there is one. Never includes the credential.
  public var detail: String {
    switch self {
    case .published(let endpoint):
      "\(endpoint.url.absoluteString), certificate \(endpoint.fingerprint.prefix(16))…"
    case .stateMissing(let directory):
      "\(directory.path) does not exist. To set it up, run: \(Self.start(directory))"
    case .notSetUp(let directory):
      "No server has published its endpoint in \(directory.path). Run: \(Self.start(directory))"
    case .credentialMissing(let directory):
      "\(directory.path)/server/local-cli.token is missing or not owner-private. To prepare it, run: \(Self.start(directory))"
    case .unsafeOwnership(let message), .unreadable(let message): message
    case .malformedEndpoint(let directory):
      "\(directory.path)/server/endpoint.json cannot be read as the server's endpoint. To restart the server, run: \(Self.start(directory))"
    case .invalidSelection(let error): error.message
    }
  }

  /// The command that sets up or restarts the server of the selected state directory, quoted
  /// for a shell. A bare `macus start` would use the terminal's own default, which need not be
  /// this directory.
  public var recovery: String? {
    switch self {
    case .stateMissing(let directory), .notSetUp(let directory),
      .credentialMissing(let directory), .malformedEndpoint(let directory):
      Self.start(directory)
    case .published, .unsafeOwnership, .unreadable, .invalidSelection: nil
    }
  }

  private static func start(_ directory: URL) -> String {
    MacusCLI.command(stateDirectory: directory, ["start"])
  }
}

extension EndpointCondition: CustomStringConvertible, CustomDebugStringConvertible {
  /// Never includes the credential.
  public var description: String {
    switch self {
    case .published(let endpoint): "published(\(endpoint))"
    case .stateMissing: "stateMissing"
    case .notSetUp: "notSetUp"
    case .credentialMissing: "credentialMissing"
    case .unsafeOwnership: "unsafeOwnership"
    case .malformedEndpoint: "malformedEndpoint"
    case .unreadable: "unreadable"
    case .invalidSelection(let error): "invalidSelection(\(error.kind.rawValue))"
    }
  }

  public var debugDescription: String { description }
}

public enum EndpointDiscovery {
  /// Discovers the server of a selected state directory. Only reads.
  public static func discover(_ selection: StateSelection) -> EndpointCondition {
    let directory = selection.directory
    do {
      return .published(try GatewayEndpoint.locate(stateDirectory: directory))
    } catch {
      switch error.kind {
      case .stateMissing: return .stateMissing(directory)
      case .notSetUp: return .notSetUp(directory)
      case .credentialMissing: return .credentialMissing(directory)
      case .unsafeOwnership: return .unsafeOwnership(error.error.message)
      case .malformedEndpoint: return .malformedEndpoint(directory)
      case .unreadable: return .unreadable(error.error.message)
      }
    }
  }
}
