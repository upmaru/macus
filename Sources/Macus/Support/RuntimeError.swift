import Foundation

public struct RuntimeError: Error, Sendable, Codable, Equatable, LocalizedError {
  public enum Code: String, Codable, Sendable {
    case conflict
    case invalidConfiguration = "invalid_configuration"
    case notFound = "not_found"
    case unavailable, timeout, io
    case invalidRequest = "invalid_request"
  }
  public let code: Code
  public let message: String
  /// The message without the output of a program that Macus ran, when `message` quotes some.
  /// That output may hold anything, so `start`'s progress records use this text instead. It is
  /// never encoded.
  private(set) var messageWithoutOutput: String?
  public init(_ code: Code, _ message: String) {
    self.code = code
    self.message = message
  }

  /// A failure whose message quotes the output of a program that Macus ran.
  init(_ code: Code, _ message: String, quoting output: String, as quoted: (String) -> String) {
    self.code = code
    self.message = output.isEmpty ? message : message + quoted(output)
    messageWithoutOutput = output.isEmpty ? nil : message
  }

  private enum CodingKeys: String, CodingKey { case code, message }

  /// What may be recorded in a file: the message, never a program's output.
  var recordedMessage: String { messageWithoutOutput ?? message }

  /// The same failure with a longer message.
  func reworded(_ message: (String) -> String) -> RuntimeError {
    var error = RuntimeError(code, message(self.message))
    error.messageWithoutOutput = messageWithoutOutput.map(message)
    return error
  }
  public var errorDescription: String? { message }
  public var httpStatus: Int {
    switch code {
    case .conflict: 409
    case .invalidConfiguration, .invalidRequest: 400
    case .notFound: 404
    case .timeout: 504
    case .unavailable, .io: 503
    }
  }
}

public enum JSON {
  public static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }
  public static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return decoder
  }
}
