import Foundation

/// What exOS can use in Incus, as the server tells the owner on its control socket. The gateway
/// publishes none of it. The texts are the server's.
struct ExosAccessReport {
  let state: String
  /// What is wrong, and what the owner can do.
  let problems: [String]
  /// What is good to know if all is well.
  let notes: [String]
  let object: [String: Any]

  /// Nil if this Macus does not let exOS use Incus, or if the server does not know the route.
  static func read(_ control: ControlClient) async throws -> ExosAccessReport? {
    let response: [String: Any]
    do {
      response = try await control.request("GET", "/control/exos-incus-access")
    } catch let error as RuntimeError where error.code == .notFound {
      return nil
    }
    if response["access"] is NSNull { return nil }
    guard let object = response["access"] as? [String: Any],
      let state = jsonString(object["state"]),
      let problems = messages(object["problems"]), let notes = messages(object["notes"])
    else {
      throw RuntimeError(.io, "The Macus server returned a malformed report about exOS and Incus")
    }
    return ExosAccessReport(state: state, problems: problems, notes: notes, object: object)
  }

  private static func messages(_ value: Any?) -> [String]? {
    guard let entries = value as? [[String: Any]] else { return nil }
    let messages = entries.compactMap { jsonString($0["message"]) }
    return messages.count == entries.count ? messages : nil
  }
}

/// The report for `macus runtime status` and `macus doctor`. It never makes them fail.
enum ExosAccessView {
  case nothing
  case report(ExosAccessReport)
  /// The server answers, but not about this.
  case unknown(String)

  static func read(directory: URL, timeout: Int) async throws -> ExosAccessView {
    let control = ControlClient(
      stateDirectory: directory, timeout: min(timeout, MacusCLI.readOnlyTimeout))
    do {
      return try await ExosAccessReport.read(control).map(ExosAccessView.report) ?? .nothing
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
    case .report(let report): object["exos_incus_access"] = report.object
    case .unknown(let message): object["exos_incus_access"] = ["error": message]
    }
    return object
  }

  /// `everything` also gives what is said if all is well.
  func lines(everything: Bool) -> [String] {
    switch self {
    case .nothing: []
    case .report(let report): report.problems + (everything ? report.notes : [])
    case .unknown(let message): ["It is not known whether exOS can use Incus. \(message)"]
    }
  }
}

/// `macus exos incus-certificate replace`: exOS gets another certificate for Incus. The server
/// records the request, and the VM makes the certificate and keeps its key.
enum ExosCertificate {
  /// The server waits a minute for the new certificate before it answers.
  private static let timeout = 90

  static func replace(
    confirmed: Bool, directory: URL, json: Bool, streams: MacusStreams,
    presentation: HumanPresentation, transport: any LocalHTTPTransport = UnixHTTPClient()
  ) async throws {
    guard confirmed else {
      throw RuntimeError(.invalidRequest, try await question(directory, transport: transport))
    }
    let control = ControlClient(
      stateDirectory: directory, transport: transport, timeout: timeout)
    let response: [String: Any]
    do {
      response = try await control.request(
        "POST", "/control/exos-incus-certificate/replace", body: ["confirm": true])
    } catch let error as RuntimeError
      where error.code == .timeout || error.message == control.notRunning.message
    {
      // The server can have recorded the request before its answer was lost.
      throw RuntimeError(
        error.code,
        "The Macus server did not answer, so it is not known whether exOS gets another certificate. See it with \(command(directory, "doctor"))"
      )
    }
    guard let replaced = jsonBool(response["replaced"]), let off = jsonBool(response["runtime_off"])
    else {
      throw RuntimeError(.io, "The Macus server returned a malformed answer about the certificate")
    }
    if json {
      streams.writeOutput(try jsonText(response))
    } else {
      presentation.replacedCertificate(replaced: replaced, off: off, directory: directory)
    }
  }

  /// Why a new one is needed, what it does, and how to confirm it.
  private static func question(
    _ directory: URL, transport: any LocalHTTPTransport
  ) async throws -> String {
    let control = ControlClient(
      stateDirectory: directory, transport: transport, timeout: MacusCLI.readOnlyTimeout)
    guard let report = try await ExosAccessReport.read(control) else {
      throw RuntimeError(
        .conflict,
        "This Macus does not let exOS use Incus yet, so there is no certificate to replace. Nothing was changed."
      )
    }
    if let problems = report.object["problems"] as? [[String: Any]],
      problems.contains(where: { problem in
        guard let code = jsonString(problem["code"]) else { return false }
        return code == "other_host" || code == "host_unverified"
      })
    {
      throw RuntimeError(.conflict, report.problems.joined(separator: " "))
    }
    let reason =
      report.problems.isEmpty
      ? "Macus knows no problem with the certificate of exOS. Replace it if somebody else may have read its key."
      : report.problems.joined(separator: " ")
    return
      "\(reason) A new certificate ends the old one. If exOS is creating an instance at that moment, the result can stay unknown. Nothing was changed. To replace the certificate, run \(command(directory, "exos", "incus-certificate", "replace", "--confirm"))"
  }

  static func command(_ directory: URL, _ arguments: String...) -> String {
    shellCommand(["macus", "--state-dir", directory.standardizedFileURL.path] + arguments)
  }
}

extension HumanPresentation {
  /// One line for each text, as `runtimeFields` has for the other problems of exOS.
  func exosAccess(_ lines: [String]) {
    for line in lines { field("exOS", line) }
  }

  fileprivate func replacedCertificate(replaced: Bool, off: Bool, directory: URL) {
    if replaced {
      heading("exOS has a new certificate for Incus")
      text("  Incus does not accept the old one any more.\n")
      return
    }
    heading("The new certificate of exOS is outstanding")
    text(
      off
        ? "  The runtime is off. The certificate is made after its next start.\n"
        : "  Incus does not use it yet, or still has the old one. Macus keeps trying.\n")
    next([ExosCertificate.command(directory, "doctor")])
  }
}
