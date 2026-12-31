import Foundation

/// Which exOS belongs to this Macus, and the key with which Macus reads what exOS records, as the
/// server tells the owner on its control socket. The gateway publishes none of it. The texts are
/// the server's.
struct ExosIdentityReport {
  /// Nil until an appliance with exOS has said to which host its data disk belongs.
  let hostID: String?
  let nextReaderKey: String?
  let problem: (code: String, message: String)?
  let object: [String: Any]

  /// Nil if the server does not know the route, or has no exOS to tell about.
  static func read(_ control: ControlClient) async throws -> ExosIdentityReport? {
    let object: [String: Any]
    do {
      object = try await control.request("GET", "/control/exos")
    } catch let error as RuntimeError where error.code == .notFound {
      return nil
    }
    func text(_ name: String) throws -> String? {
      if object[name] is NSNull { return nil }
      guard let value = jsonString(object[name]) else { throw malformed }
      return value
    }
    var problem: (code: String, message: String)?
    if !(object["problem"] is NSNull) {
      guard let entry = object["problem"] as? [String: Any], let code = jsonString(entry["code"]),
        let message = jsonString(entry["message"])
      else { throw malformed }
      problem = (code, message)
    }
    let report = ExosIdentityReport(
      hostID: try text("host_id"), nextReaderKey: try text("next_reader_key"), problem: problem,
      object: object)
    return report.hostID == nil && problem == nil ? nil : report
  }

  private static var malformed: RuntimeError {
    RuntimeError(.io, "The Macus server returned a malformed report about exOS")
  }
}

/// The report for `macus runtime status` and `macus doctor`. It never makes them fail.
enum ExosIdentityView {
  case nothing
  case report(ExosIdentityReport)
  /// The server answers, but not about this.
  case unknown(String)

  static func read(directory: URL, timeout: Int) async throws -> ExosIdentityView {
    let control = ControlClient(
      stateDirectory: directory, timeout: min(timeout, MacusCLI.readOnlyTimeout))
    do {
      return try await ExosIdentityReport.read(control).map(ExosIdentityView.report) ?? .nothing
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
    case .report(let report): object["exos_identity"] = report.object
    case .unknown(let message): object["exos_identity"] = ["error": message]
    }
    return object
  }

  /// `everything` also gives what is said if all is well.
  func lines(everything: Bool) -> [String] {
    switch self {
    case .nothing: return []
    case .report(let report):
      var lines = report.problem.map { [$0.message] } ?? []
      if everything, report.nextReaderKey != nil {
        lines.append("A new key for reading what exOS records waits until exOS uses it.")
      }
      if everything, let id = report.hostID { lines.append("Its host ID is \(id).") }
      return lines
    case .unknown(let message):
      return ["It is not known whether Macus can read what exOS records. \(message)"]
    }
  }
}

/// `macus exos reader-key replace`: Macus makes another key for reading what exOS records. The
/// server makes and keeps it, and sends exOS the public half.
enum ExosReaderKey {
  static func replace(
    confirmed: Bool, losingContent: Bool, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation, transport: any LocalHTTPTransport = UnixHTTPClient()
  ) async throws {
    let control = ControlClient(stateDirectory: directory, transport: transport)
    // Whether something is lost decides what the owner has to say.
    let problem = try await ExosIdentityReport.read(control)?.problem?.code
    let lost = problem == "reader_key_missing" || problem == "reader_key_invalid"
    let response: [String: Any]
    do {
      response = try await control.request(
        "POST", "/control/exos/reader-key",
        body: ["confirm": confirmed, "lose_sealed_content": losingContent])
    } catch let error as RuntimeError where error.code == .invalidRequest && !confirmed {
      let options = (losingContent ? ["--lose-sealed-content"] : []) + ["--confirm"]
      throw RuntimeError(
        error.code, "\(error.message). To do it, run \(command(directory, options))")
    } catch let error as RuntimeError where error.code == .conflict && lost && !losingContent {
      throw RuntimeError(
        error.code,
        "\(error.message). If you have no backup of the file, run \(command(directory, ["--lose-sealed-content", "--confirm"]))"
      )
    } catch let error as RuntimeError
      where error.code == .timeout || error.message == control.notRunning.message
    {
      // The server can have made the key before its answer was lost.
      throw RuntimeError(
        error.code,
        "The Macus server did not answer, so it is not known whether it made a new key. Before you repeat this, run \(doctor(directory)), which says whether a new key waits"
      )
    }
    guard jsonString(response["next_reader_key"]) != nil else {
      throw RuntimeError(.io, "The Macus server returned a malformed answer about the key")
    }
    if json {
      streams.writeOutput(try jsonText(response))
    } else {
      presentation.replacedReaderKey(lost: lost, directory: directory)
    }
  }

  private static func command(_ directory: URL, _ options: [String]) -> String {
    shellCommand(
      ["macus", "--state-dir", directory.standardizedFileURL.path, "exos", "reader-key", "replace"]
        + options)
  }

  fileprivate static func doctor(_ directory: URL) -> String {
    shellCommand(["macus", "--state-dir", directory.standardizedFileURL.path, "doctor"])
  }
}

extension HumanPresentation {
  /// One line for each text, as `runtimeFields` has for the other problems of exOS.
  func exosIdentity(_ lines: [String]) {
    for line in lines { field("exOS", line) }
  }

  fileprivate func replacedReaderKey(lost: Bool, directory: URL) {
    heading("Macus has a new key for reading what exOS records")
    text(
      "  exOS uses it as soon as the appliance has it, or after the next start of the runtime.\n")
    text(
      lost
        ? "  What was sealed to the lost key stays closed.\n"
        : "  Macus keeps the earlier key, so what is recorded already stays readable.\n")
    next([ExosReaderKey.doctor(directory)])
  }
}
