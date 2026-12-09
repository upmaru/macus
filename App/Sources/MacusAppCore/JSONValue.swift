import Foundation

/// A JSON value as it arrived, for channel payloads. Integers and fractions are kept apart so
/// that counts, process ids and byte sizes are never rounded through `Double`.
public enum JSONValue: Sendable, Equatable, Hashable {
  case null
  case bool(Bool)
  case integer(Int64)
  case double(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  /// Parses one JSON document.
  public init(json data: Data) throws {
    self = try Self.value(
      JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
  }

  /// The value as compact JSON with sorted keys and unescaped slashes. JSON has no NaN or
  /// infinity, so a non-finite double is written as `null`.
  public var json: Data {
    // Always valid for `JSONSerialization`: a non-finite double is written as null.
    try! JSONSerialization.data(
      withJSONObject: foundation,
      options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
  }

  /// Decodes the value as `type` with `JSONDecoder`.
  public func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: json)
  }

  /// The member `key` of an object, or `nil`.
  public subscript(key: String) -> JSONValue? {
    if case .object(let members) = self { members[key] } else { nil }
  }

  /// The string, or `nil` for any other value.
  public var string: String? {
    if case .string(let value) = self { value } else { nil }
  }

  var foundation: Any {
    switch self {
    case .null: NSNull()
    case .bool(let value): value
    case .integer(let value): value
    case .double(let value): value.isFinite ? value : NSNull()
    case .string(let value): value
    case .array(let values): values.map(\.foundation)
    case .object(let members): members.mapValues(\.foundation)
    }
  }

  static func value(_ object: Any) throws -> JSONValue {
    switch object {
    case is NSNull: return .null
    case let value as String: return .string(value)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
      if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
      return .integer(number.int64Value)
    case let values as [Any]: return .array(try values.map(value))
    case let members as [String: Any]: return .object(try members.mapValues(value))
    default: throw CocoaError(.propertyListReadCorrupt)
    }
  }
}

extension JSONValue: ExpressibleByDictionaryLiteral, ExpressibleByStringLiteral,
  ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral, ExpressibleByNilLiteral,
  ExpressibleByArrayLiteral
{
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
  public init(stringLiteral value: String) { self = .string(value) }
  public init(integerLiteral value: Int64) { self = .integer(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(nilLiteral: ()) { self = .null }
  public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}
