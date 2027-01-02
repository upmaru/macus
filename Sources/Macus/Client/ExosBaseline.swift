import Foundation

/// Whether exOS uses the owner's list of projects, images and limits for agents, as the server
/// tells the owner on its control socket. The gateway publishes none of it. The texts are the
/// server's.
struct ExosBaselineReport {
  /// What is wrong, and what the owner can do.
  let problems: [String]
  /// What is good to know if all is well.
  let notes: [String]
  let object: [String: Any]

  /// Nil if this Macus sends exOS no list, or if the server does not know the route.
  static func read(_ control: ControlClient) async throws -> ExosBaselineReport? {
    let response: [String: Any]
    do {
      response = try await control.request("GET", "/control/exos-baseline")
    } catch let error as RuntimeError where error.code == .notFound {
      return nil
    }
    if response["baseline"] is NSNull { return nil }
    guard let object = response["baseline"] as? [String: Any],
      jsonString(object["state"]) != nil,
      let problems = lines(object["problems"]), let notes = lines(object["notes"])
    else {
      throw RuntimeError(.io, "The Macus server returned a malformed report about exOS's list")
    }
    return ExosBaselineReport(problems: problems, notes: notes, object: object)
  }

  /// Each message, followed by the commands for it.
  private static func lines(_ value: Any?) -> [String]? {
    guard let entries = value as? [[String: Any]] else { return nil }
    var lines: [String] = []
    for entry in entries {
      guard let message = jsonString(entry["message"]) else { return nil }
      lines.append(message)
      if let value = entry["commands"] {
        guard let commands = value as? [String] else { return nil }
        lines += commands.map { "Run \($0)" }
      }
    }
    return lines
  }
}

/// The report for `macus runtime status` and `macus doctor`. It never makes them fail.
enum ExosBaselineView {
  case nothing
  case report(ExosBaselineReport)
  /// The server answers, but not about this.
  case unknown(String)

  static func read(directory: URL, timeout: Int) async throws -> ExosBaselineView {
    let control = ControlClient(
      stateDirectory: directory, timeout: min(timeout, MacusCLI.readOnlyTimeout))
    do {
      return try await ExosBaselineReport.read(control).map(ExosBaselineView.report) ?? .nothing
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as RuntimeError where error.message == control.notRunning.message {
      // The commands report a stopped server themselves.
      return .nothing
    } catch {
      return .unknown((error as? RuntimeError)?.message ?? error.localizedDescription)
    }
  }

  /// `object` with the report, or unchanged without one.
  func added(to object: [String: Any]) -> [String: Any] {
    var object = object
    switch self {
    case .nothing: break
    case .report(let report): object["exos_baseline"] = report.object
    case .unknown(let message): object["exos_baseline"] = ["error": message]
    }
    return object
  }

  /// `everything` also gives what is said if all is well.
  func lines(everything: Bool) -> [String] {
    switch self {
    case .nothing: []
    case .report(let report): report.problems + (everything ? report.notes : [])
    case .unknown(let message): ["It is not known whether exOS uses your list. \(message)"]
    }
  }
}
