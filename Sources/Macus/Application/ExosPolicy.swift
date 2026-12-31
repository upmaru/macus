import CryptoKit
import Foundation

/// Which baseline the appliance has, and what exOS says about it. Only the server gets this, on
/// the private socket: exOS's report is not in health, and it is not judged here.
struct GuestExosPolicy: Sendable, Equatable {
  enum State: String, Decodable, Sendable {
    /// The file has the bytes with this hash. Only `report` says whether exOS has read them.
    case installed
    case missing
    /// The appliance has an exOS that reads no baseline, or a guest helper that takes none.
    case unsupported
  }
  let state: State
  /// The helper's own answer. It is passed on as it is, with exOS's report unchanged in it.
  let body: Data

  static let unsupported = GuestExosPolicy(
    state: .unsupported, body: Data(#"{"state":"unsupported","sha256":null,"report":null}"#.utf8))

  private init(state: State, body: Data) {
    self.state = state
    self.body = body
  }

  /// Nil for an answer that does not say what is on the appliance, or that something else than
  /// `sent` is there now.
  init?(_ body: Data, sent: Data?) {
    struct Answer: Decodable {
      let state: State
      let sha256: String?
    }
    guard let answer = try? JSON.decoder().decode(Answer.self, from: body),
      let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let report = object["report"], report is NSNull || report is [String: Any],
      (answer.state == .installed) == (answer.sha256.map(Self.isDigest) == true),
      answer.state == .installed || answer.sha256 == nil
    else { return nil }
    if let sent, answer.state != .unsupported {
      let digest = SHA256.hash(data: sent).map { String(format: "%02x", $0) }.joined()
      guard answer.sha256 == digest else { return nil }
    }
    self.init(state: answer.state, body: body)
  }

  private static func isDigest(_ text: String) -> Bool {
    text.utf8.count == 64
      && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

/// The baseline for exOS, on the guest helper's port for the exOS seed. The daemon passes the
/// bytes on: the server made them and exOS judges them. They name projects, so neither they nor
/// a part of them is kept, logged or named in an error.
enum ExosPolicyDelivery {
  static let path = "/policy"
  /// The most that exOS reads.
  static let maximum = 262_144
  /// The helper writes one small file. A slow disk may need some time to sync it.
  static let timeout = Duration.seconds(30)
  /// More than the longest report that the helper passes on.
  private static let maximumAnswer = 65_536 + 1024
  private static let name = "Baseline for exOS"

  /// Nothing is sent twice. Without an answer it is not known whether the baseline is there, and
  /// the server asks before it sends one again.
  static func send(_ baseline: Data, on stream: GuestStream) async throws -> GuestExosPolicy {
    let (status, body) = try await GuestHelperRequest.send(
      "PUT", path, body: baseline, on: stream, timeout: timeout, maximum: maximumAnswer,
      name: name)
    switch status {
    case 400, 413:
      throw RuntimeError(.invalidRequest, "The appliance refused the baseline for exOS")
    case 503:
      throw RuntimeError(.unavailable, "The appliance could not store the baseline for exOS")
    default: return try answer(status, body, sent: baseline)
    }
  }

  static func read(on stream: GuestStream) async throws -> GuestExosPolicy {
    let (status, body) = try await GuestHelperRequest.get(
      path, on: stream, timeout: timeout, maximum: maximumAnswer, name: name)
    guard status != 503 else {
      throw RuntimeError(.unavailable, "The appliance could not read its baseline for exOS")
    }
    return try answer(status, body, sent: nil)
  }

  private static func answer(_ status: Int, _ body: Data, sent: Data?) throws -> GuestExosPolicy {
    // A helper from before this knows no such route, and has done nothing.
    if status == 404 { return .unsupported }
    guard status == 200, let policy = GuestExosPolicy(body, sent: sent) else {
      throw RuntimeError(
        .unavailable, "The appliance gave no valid answer about the baseline for exOS")
    }
    return policy
  }
}
