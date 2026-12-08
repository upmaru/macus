import Darwin
import Foundation

/// A state directory below `/private/tmp`, laid out by hand as `macus start` would leave it, so
/// discovery is tested without a server.
struct StateFixture: ~Copyable {
  static let url = "https://127.0.0.1:8443"
  static let fingerprint = String(repeating: "ab", count: 32)
  static let token = "macus.0123456789abcdef.\(String(repeating: "s", count: 43))"

  let directory: URL
  var server: URL { directory.appendingPathComponent("server") }
  var endpoint: URL { server.appendingPathComponent("endpoint.json") }
  var credential: URL { server.appendingPathComponent("local-cli.token") }

  /// A path for a state directory that does not exist yet.
  static func missing() -> URL {
    URL(
      fileURLWithPath: "/private/tmp/macus-app-\(UUID().uuidString.prefix(12))", isDirectory: true)
  }

  init(server: Bool = true, endpoint: Bool = true, credential: Bool = true) throws {
    directory = Self.missing()
    try Self.directory(directory)
    if server { try Self.directory(self.server) }
    if endpoint {
      try write(
        #"{"schema_version":1,"url":"\#(Self.url)","certificate_fingerprint":"\#(Self.fingerprint)"}"#,
        to: self.endpoint)
    }
    if credential { try write(Self.token + "\n", to: self.credential) }
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  func write(_ text: String, to url: URL, mode: mode_t = 0o600) throws {
    try Data(text.utf8).write(to: url)
    try Self.chmod(url, mode)
  }

  static func directory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    try chmod(url, 0o700)
  }

  static func chmod(_ url: URL, _ mode: mode_t) throws {
    guard Darwin.chmod(url.path, mode) == 0 else { throw POSIXError(.EPERM) }
  }

  /// Every path below the state directory with its type, mode and size, to show discovery
  /// changed nothing.
  func snapshot() -> [String] {
    var entries: [String] = []
    let manager = FileManager.default
    var stack = [directory.path]
    while let path = stack.popLast() {
      var info = stat()
      guard lstat(path, &info) == 0 else { continue }
      entries.append("\(path) \(String(info.st_mode, radix: 8)) \(info.st_size)")
      if info.st_mode & S_IFMT == S_IFDIR {
        for name in (try? manager.contentsOfDirectory(atPath: path)) ?? [] {
          stack.append(path + "/" + name)
        }
      }
    }
    return entries.sorted()
  }
}
