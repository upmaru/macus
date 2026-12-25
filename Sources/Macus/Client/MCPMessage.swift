import Foundation

/// A JSON-RPC request ID, kept as its JSON text so that `1` and `"1"` stay different.
struct MCPRequestID: Hashable, Sendable {
  let json: String

  /// Nil for anything but a string or a number: such a message has no usable ID.
  init?(_ value: Any?) {
    switch value {
    case let text as String: self.init(encoding: text)
    case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
      self.init(encoding: number)
    default: return nil
    }
  }

  private init?(encoding value: Any) {
    guard
      let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    else { return nil }
    json = String(decoding: data, as: UTF8.self)
  }
}

/// One line an MCP client wrote. The line itself is what the gateway receives, unchanged; the
/// rest is what Streamable HTTP needs beside it.
struct MCPMessage: Sendable {
  static let maximumBody = 1_048_576

  let body: Data
  let method: String?
  let id: MCPRequestID?
  /// The headers Streamable HTTP copies from the message (`MCP-Protocol-Version`, `Mcp-Method`
  /// and `Mcp-Name`). A value the message lacks, or that a header cannot carry, has no header,
  /// and the gateway then says what is wrong with the message.
  let headers: [String: String]
  /// The request a `notifications/cancelled` ends.
  let cancels: MCPRequestID?
  /// A client's answer to a request of the server. Streamable HTTP doesn't accept those.
  let isResponse: Bool

  enum Failure: Error { case notJSON, notObject }

  /// The parameter that `Mcp-Name` repeats, for each method that has one.
  private static let nameSources = [
    "tools/call": "name", "prompts/get": "name", "resources/read": "uri",
    "tasks/get": "taskId", "tasks/update": "taskId", "tasks/cancel": "taskId",
  ]

  init(line: Data) throws(Failure) {
    // JSONSerialization also reads other encodings, which MCP doesn't allow.
    guard String(validating: line, as: UTF8.self) != nil,
      let value = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
    else { throw .notJSON }
    guard let object = value as? [String: Any] else { throw .notObject }
    body = line
    let method = object["method"] as? String
    self.method = method
    id = MCPRequestID(object["id"])
    isResponse = method == nil && (object["result"] != nil || object["error"] != nil)

    let params = object["params"] as? [String: Any] ?? [:]
    let meta = params["_meta"] as? [String: Any] ?? [:]
    var headers: [String: String] = [:]
    // `initialize`, from clients of earlier versions, names its version in another place. The
    // gateway refuses that version and lists the ones it supports.
    let version =
      meta["io.modelcontextprotocol/protocolVersion"] as? String
      ?? (method == "initialize" ? params["protocolVersion"] as? String : nil)
    if let version, Self.isPlain(version) { headers["MCP-Protocol-Version"] = version }
    if let method, Self.isPlain(method) { headers["Mcp-Method"] = method }
    if let method, let source = Self.nameSources[method], let name = params[source] as? String {
      headers["Mcp-Name"] = Self.headerValue(name)
    }
    self.headers = headers
    cancels =
      method == "notifications/cancelled" ? MCPRequestID(params["requestId"]) : nil
  }

  /// Whether a value can be sent in a header as it is.
  private static func isPlain(_ value: String) -> Bool {
    let bytes = value.utf8
    return !bytes.isEmpty && bytes.allSatisfy { (32...126).contains($0) } && bytes.first != 32
      && bytes.last != 32
  }

  /// The value as it is, or MCP's Base64 form for one that a header cannot carry.
  static func headerValue(_ value: String) -> String {
    if isPlain(value), !(value.hasPrefix("=?base64?") && value.hasSuffix("?=")) { return value }
    return "=?base64?\(Data(value.utf8).base64EncodedString())?="
  }
}

/// One message the gateway sent, as the line the MCP client reads.
struct MCPReply {
  let line: Data
  /// It answers the request: a result or an error with the request's ID.
  let answers: Bool

  /// Nil when `data` is not a JSON-RPC message, or answers another request.
  ///
  /// The message keeps its bytes. Only line breaks between its tokens become spaces, because a
  /// line holds one message. An error without an ID gets the request's: over HTTP the response
  /// belongs to its request, but a client on stdio finds the request only by the ID.
  init?(_ data: Data, request: MCPRequestID?) {
    guard String(validating: data, as: UTF8.self) != nil,
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["jsonrpc"] as? String == "2.0"
    else { return nil }
    if object["method"] is String {
      answers = false
    } else {
      let error = object["error"] as? [String: Any]
      guard object["result"] != nil || error?["code"] is NSNumber else { return nil }
      if object["id"] == nil || object["id"] is NSNull {
        guard let request, let error,
          let encoded = try? JSONSerialization.data(
            withJSONObject: error, options: [.withoutEscapingSlashes])
        else { return nil }
        line = Self.error(id: request, encoded: encoded)
        answers = true
        return
      }
      guard let id = MCPRequestID(object["id"]), id == request else { return nil }
      answers = true
    }
    line = Data(data.map { $0 == 10 || $0 == 13 ? 32 : $0 })
  }

  private static func error(id: MCPRequestID?, encoded: Data) -> Data {
    Data(#"{"jsonrpc":"2.0","id":\#(id?.json ?? "null"),"error":"#.utf8) + encoded + Data("}".utf8)
  }

  /// An error the bridge itself answers with. `data` names the condition in `code`.
  static func error(id: MCPRequestID?, _ failure: MCPFailure) -> Data {
    var data: [String: Any] = ["code": failure.kind.rawValue]
    if let dispatched = failure.dispatched { data["dispatched"] = dispatched }
    if let command = failure.command { data["command"] = command }
    let error: [String: Any] = [
      "code": failure.kind.number, "message": failure.message, "data": data,
    ]
    let encoded =
      (try? JSONSerialization.data(
        withJSONObject: error, options: [.withoutEscapingSlashes, .sortedKeys])) ?? Data("{}".utf8)
    return Self.error(id: id, encoded: encoded)
  }
}

/// Why the bridge answers a message itself.
struct MCPFailure: Error, Sendable, Equatable {
  enum Kind: String, Sendable {
    /// The gateway could not be reached, or gave no usable answer.
    case macusUnavailable = "macus_unavailable"
    /// The gateway refused the token, or its file cannot be used.
    case tokenInvalid = "token_invalid"
    case tooManyRequests = "too_many_requests"
    case messageTooLarge = "message_too_large"
    case parseError = "parse_error"
    case invalidMessage = "invalid_message"

    /// MCP asks for codes outside -32768...-32000 for errors it doesn't define.
    var number: Int {
      switch self {
      case .macusUnavailable: -31_000
      case .tokenInvalid: -31_001
      case .tooManyRequests: -31_002
      case .messageTooLarge, .invalidMessage: -32_600
      case .parseError: -32_700
      }
    }
  }

  let kind: Kind
  let message: String
  /// False when nothing reached the gateway, true when the request may have run. The same word,
  /// with the same meaning, as in the errors of `execute`.
  var dispatched: Bool?
  /// A command that repairs it.
  var command: String?
}

/// Splits an event stream into the data of its events, as they arrive.
struct MCPEventStream {
  private var line = Data()
  private var event = Data()
  private var hasData = false
  private var afterReturn = false

  /// The bytes of the event still being read.
  var pending: Int { line.count + event.count }

  mutating func append(_ bytes: Data) -> [Data] {
    var events: [Data] = []
    for byte in bytes {
      // A line ends with CR, LF or both, which may come in different chunks.
      if byte == 10, afterReturn {
        afterReturn = false
        continue
      }
      afterReturn = byte == 13
      guard byte == 10 || byte == 13 else {
        line.append(byte)
        continue
      }
      if line.isEmpty {
        if hasData, !event.isEmpty { events.append(event) }
        event = Data()
        hasData = false
      } else {
        field()
      }
      line = Data()
    }
    return events
  }

  /// Only `data` matters: MCP gives no meaning to event names, IDs or comments.
  private mutating func field() {
    let name = Data("data".utf8)
    guard line.starts(with: name) else { return }
    var value = line.dropFirst(name.count)
    if let first = value.first {
      guard first == 58 else { return }
      value = value.dropFirst()
      if value.first == 32 { value = value.dropFirst() }
    }
    if hasData { event.append(10) }
    event.append(value)
    hasData = true
  }
}
