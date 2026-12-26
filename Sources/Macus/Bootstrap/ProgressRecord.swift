import Darwin
import Foundation

/// The JSON lines of `macus start --progress json` and its progress file. docs/setup-progress.md
/// describes them for the programs that read them.
enum ProgressRecord {
  static func header(runID: UUID, processID: pid_t, startedAt: Date, build: BuildIdentity)
    -> [String: Any]
  {
    var identity: [String: Any] = [:]
    if let version = build.version { identity["version"] = version }
    if let revision = build.revision { identity["revision"] = revision }
    return [
      "setup": 1, "run_id": runID.uuidString.lowercased(), "pid": Int(processID),
      "started_at": time(startedAt), "build": identity,
    ]
  }

  static func event(_ event: StartupProgressEvent) -> [String: Any] {
    var object: [String: Any] = [
      "operation_id": event.operationID, "stage": event.stage.rawValue,
      "state": event.state.rawValue, "elapsed_seconds": event.elapsedSeconds,
    ]
    if let bytes = event.completedBytes { object["completed_bytes"] = bytes }
    if let bytes = event.totalBytes { object["total_bytes"] = bytes }
    if let detail = event.detail { object["detail"] = detail }
    if let code = event.errorCode { object["error_code"] = code }
    if event.expectedReboot { object["expected_reboot"] = true }
    return object
  }

  /// How `start` ended. The exit status is the one `macus` returns for the same failure.
  static func result(_ failure: (any Error)?, finishedAt: Date = Date()) -> [String: Any] {
    var object: [String: Any] = ["finished_at": time(finishedAt)]
    switch failure {
    case nil:
      object["result"] = "ready"
      object["exit"] = 0
    case let error as StartupInterrupted:
      object["result"] = "interrupted"
      object["exit"] = 130
      object["error_code"] = "interrupted"
      object["message"] = error.message
    case .some(let error):
      let failed = error as? RuntimeError ?? RuntimeError(.io, error.localizedDescription)
      object["result"] = "failed"
      object["exit"] = 1
      object["error_code"] = failed.code.rawValue
      object["message"] = failed.recordedMessage
    }
    return object
  }

  static func line(_ object: [String: Any]) -> String {
    // Every value above is a string, an integer or a Boolean, so encoding cannot fail.
    let data = try? JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return data.map { String(decoding: $0, as: UTF8.self) + "\n" } ?? ""
  }

  /// UTC in whole seconds.
  static func time(_ date: Date) -> String { date.formatted(.iso8601) }

  /// When the kernel says a process started, in whole seconds, so a reader can tell this
  /// process from a later one with the same ID.
  static func processStart(_ processID: pid_t) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
  }
}

/// Writes start's events as JSON lines, without the ones a reader does not need: an event that
/// differs from the last only in its elapsed time is dropped, and byte counts are written at most
/// once a second. Any other change is written at once, after the last byte count held back.
final class JSONProgressSink: StartupProgressSink, @unchecked Sendable {
  private let lock = NSLock()
  private var ledger = ProgressLedger()
  private var last: [StartupStage: (event: StartupProgressEvent, at: ContinuousClock.Instant)] = [:]
  private var held: StartupProgressEvent?
  private let now: @Sendable () -> ContinuousClock.Instant
  private let write: @Sendable (String) -> Void
  private let diagnose: @Sendable (String) -> Void

  init(
    now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    write: @escaping @Sendable (String) -> Void, diagnose: @escaping @Sendable (String) -> Void
  ) {
    self.now = now
    self.write = write
    self.diagnose = diagnose
  }

  func emit(_ event: StartupProgressEvent) {
    lock.withLock {
      // Progress is still read while a stage resolves; a late report never reopens it.
      guard ledger.observe(event) else { return }
      if held?.stage != event.stage { flush() }
      if let previous = last[event.stage], event.differsOnlyInMeasurement(from: previous.event) {
        guard event.completedBytes != previous.event.completedBytes else { return }
        guard now() >= previous.at.advanced(by: .seconds(1)) else {
          held = event
          return
        }
        held = nil
      }
      flush()
      record(event)
    }
  }

  func diagnostic(_ text: String) {
    lock.withLock { diagnose(text) }
  }

  /// Writes the byte count still held back when start ends inside a download.
  func finish() {
    lock.withLock { flush() }
  }

  private func flush() {
    guard let event = held else { return }
    held = nil
    record(event)
  }

  private func record(_ event: StartupProgressEvent) {
    last[event.stage] = (event, now())
    write(ProgressRecord.line(ProgressRecord.event(event)))
  }
}

extension StartupProgressEvent {
  fileprivate func differsOnlyInMeasurement(from other: StartupProgressEvent) -> Bool {
    var same = self
    same.elapsedSeconds = other.elapsedSeconds
    same.completedBytes = other.completedBytes
    same.totalBytes = other.totalBytes
    return same == other
  }
}

/// The progress file of one `start`: a header, the events and, when start ends in a way it handles,
/// a result. The caller holds the state's bootstrap lock from before `init` until after `finish`.
final class ProgressFile: @unchecked Sendable {
  let runID: UUID
  private let lock = NSLock()
  private var descriptor: Int32
  private var length: off_t = 0
  private let warn: @Sendable (String) -> Void
  private let output: Output

  /// `write(2)`, or a test's stand-in for a disk that fills up.
  typealias Output = @Sendable (Int32, UnsafeRawBufferPointer) -> Int

  static func canonical(_ paths: RuntimePaths) -> URL {
    setup(paths).appendingPathComponent("progress.jsonl")
  }
  private static func setup(_ paths: RuntimePaths) -> URL {
    paths.directory.appendingPathComponent("setup", isDirectory: true)
  }

  /// Creates the file and writes its header. The canonical path's previous file is moved aside
  /// first; any other path must not exist yet.
  init(
    _ path: URL, paths: RuntimePaths, build: BuildIdentity, runID: UUID = UUID(),
    output: @escaping Output = { Darwin.write($0, $1.baseAddress, $1.count) },
    warn: @escaping @Sendable (String) -> Void
  ) throws {
    self.runID = runID
    self.output = output
    self.warn = warn
    descriptor = -1
    let file = try Self.prepare(path, paths: paths)
    descriptor = open(
      file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      throw errno == EEXIST
        ? RuntimeError(
          .conflict, "\(file.path) already exists. --progress-file never replaces a file there.")
        : RuntimeError(.io, "Cannot create the progress file \(file.path)")
    }
    let processID = getpid()
    let header = ProgressRecord.header(
      runID: runID, processID: processID,
      startedAt: ProgressRecord.processStart(processID) ?? Date(), build: build)
    guard fchmod(descriptor, 0o600) == 0, store(ProgressRecord.line(header)) else {
      close()
      _ = unlink(file.path)
      throw RuntimeError(.io, "Cannot write the progress file \(file.path)")
    }
  }

  deinit { close() }

  /// A failure to write never stops setup: it is reported once, and nothing more is written.
  func append(_ line: String) {
    lock.withLock {
      guard descriptor >= 0, !store(line) else { return }
      close()
      warn("Warning: the progress file can no longer be written. Setup continues without it.")
    }
  }

  func finish(_ failure: (any Error)?) {
    append(ProgressRecord.line(ProgressRecord.result(failure)))
    lock.withLock {
      if descriptor >= 0 { _ = fsync(descriptor) }
      close()
    }
  }

  private func close() {
    guard descriptor >= 0 else { return }
    Darwin.close(descriptor)
    descriptor = -1
  }

  /// Appends a whole line or nothing, so a full disk leaves no torn line behind.
  private func store(_ line: String) -> Bool {
    let bytes = Array(line.utf8)
    var written = 0
    while written < bytes.count {
      let count = bytes[written...].withUnsafeBytes { output(descriptor, $0) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else {
        if ftruncate(descriptor, length) == 0 { _ = lseek(descriptor, length, SEEK_SET) }
        return false
      }
      written += count
    }
    length += off_t(written)
    return true
  }

  // MARK: The previous file

  private static func prepare(_ path: URL, paths: RuntimePaths) throws -> URL {
    let canonical = canonical(paths)
    guard try names(path, canonical: canonical, setup: setup(paths)) else { return path }
    try privateDirectory(setup(paths))
    try preserve(canonical, setup: setup(paths))
    return canonical
  }

  /// Whether `path` is the canonical file, also when it is spelled through another alias of the
  /// state directory.
  private static func names(_ path: URL, canonical: URL, setup: URL) throws -> Bool {
    if path.standardizedFileURL.path == canonical.path { return true }
    guard path.lastPathComponent == canonical.lastPathComponent else { return false }
    var given = stat()
    var expected = stat()
    return stat(path.deletingLastPathComponent().path, &given) == 0
      && lstat(setup.path, &expected) == 0
      && given.st_dev == expected.st_dev && given.st_ino == expected.st_ino
  }

  /// Moves the previous run's file to where the server collects it, never over another file. One
  /// without a readable header has no run ID to be collected by, and is only kept.
  private static func preserve(_ file: URL, setup: URL) throws {
    do {
      guard try FileIdentity.of(file) != nil else { return }
      let folder: URL
      let name: String
      if let previous = try runID(of: file) {
        folder = setup.appendingPathComponent("pending", isDirectory: true)
        name = previous.uuidString.lowercased()
      } else {
        folder = setup.appendingPathComponent("unreadable", isDirectory: true)
        name = UUID().uuidString.lowercased()
      }
      try privateDirectory(folder)
      try PrivateFile.move(file, to: folder.appendingPathComponent("\(name).jsonl"))
      try PrivateFile.sync(folder)
      try PrivateFile.sync(setup)
    } catch let error as RuntimeError {
      throw error.reworded {
        "The previous setup's progress file could not be kept, so setup was not started. \($0)"
      }
    }
  }

  private static func runID(of file: URL) throws -> UUID? {
    let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw RuntimeError(.io, "Cannot read \(file.path)") }
    defer { Darwin.close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 4_096)
    let count = read(descriptor, &buffer, buffer.count)
    guard count >= 0 else { throw RuntimeError(.io, "Cannot read \(file.path)") }
    guard let end = buffer[..<count].firstIndex(of: UInt8(ascii: "\n")),
      let object = try? JSONSerialization.jsonObject(with: Data(buffer[..<end])) as? [String: Any],
      jsonInt(object["setup"]) == 1, let identifier = object["run_id"] as? String
    else { return nil }
    return UUID(uuidString: identifier)
  }

  private static func privateDirectory(_ url: URL) throws {
    guard try PrivateFile.isOwnedDirectory(url) else { return try PrivateFile.makeDirectory(url) }
    guard chmod(url.path, 0o700) == 0 else { throw RuntimeError(.io, "Cannot secure \(url.path)") }
  }
}
