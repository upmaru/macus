import Darwin
import Foundation
import Testing

@testable import Macus

// `macus start --progress json`, its progress file and `macus start --plan`: the formats that
// another program reads (docs/setup-progress.md).

private let successful = ["--timeout", successDeadline]

private func setup(_ pair: PairFixture) -> URL { pair.state.appendingPathComponent("setup") }
private func canonical(_ pair: PairFixture) -> URL {
  setup(pair).appendingPathComponent("progress.jsonl")
}

private func fileArguments(_ file: URL, _ options: [String] = []) -> [String] {
  successful + ["start", "--progress", "json", "--progress-file", file.path] + options
}

private func lines(_ text: String) throws -> [[String: Any]] {
  #expect(text.isEmpty || text.hasSuffix("\n"))
  return try text.split(separator: "\n").map { try jsonObject(Data($0.utf8)) }
}
private func lines(_ file: URL) throws -> [[String: Any]] {
  try lines(String(contentsOf: file, encoding: .utf8))
}

private func mode(_ url: URL) throws -> UInt16? {
  let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
  return (attributes[.posixPermissions] as? NSNumber)?.uint16Value
}

/// The state each stage ended in, in the order the stages first appeared.
private func outcomes(_ events: [[String: Any]]) -> [String] {
  var order: [String] = []
  var states: [String: String] = [:]
  for event in events {
    guard let stage = event["stage"] as? String, let state = event["state"] as? String else {
      continue
    }
    if states[stage] == nil { order.append(stage) }
    states[stage] = state
  }
  return order.map { "\($0) \(states[$0]!)" }
}

private func unsupported(_ overrides: inout StartupOverrides) {
  overrides.capabilities = { HostCapabilities(supported: false, nestedVirtualization: false) }
}

/// Everything below a directory: each path with its contents, or its type for the rest.
private func tree(_ root: URL) throws -> [String: Data] {
  var found: [String: Data] = [:]
  for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) {
    let url = root.appendingPathComponent(path)
    found[path] = (try? Data(contentsOf: url)) ?? Data("directory".utf8)
  }
  return found
}

/// A small appliance with real checksums, and a downloader that reports it block by block.
private struct SmallAppliance: ApplianceDownloader {
  let archive: Data
  let raw = Data("a very small disk".utf8)
  var entry = ApplianceCatalogEntry.current

  init(in root: URL) async throws {
    let directory = root.appendingPathComponent("appliance")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let disk = directory.appendingPathComponent("disk.raw")
    try raw.write(to: disk)
    let file = directory.appendingPathComponent("disk.tar.gz")
    let packed = try await ProcessCommandRunner().run(
      executable: "/usr/bin/tar",
      arguments: ["--format", "ustar", "-czf", file.path, "-C", directory.path, "disk.raw"],
      environment: ["COPYFILE_DISABLE": "1"], timeout: 30)
    try #require(packed.status == 0)
    archive = try Data(contentsOf: file)
    entry.archiveSHA512 = try sha512(file)
    entry.archiveBytes = Int64(archive.count)
    entry.rawBytes = Int64(raw.count)
    entry.rawSHA256 = try sha256(disk)
  }

  func download(
    url: URL, to destination: URL, maximumBytes: Int64, deadline: ContinuousClock.Instant,
    onBytes: @escaping @Sendable (Int64, Int64?) -> Void
  ) async throws {
    try archive.write(to: destination)
    for count in 1...archive.count { onBytes(Int64(count), Int64(archive.count)) }
  }

  func cache(in state: URL) throws {
    let cache = RuntimePaths(directory: state).applianceCache(entry.id)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try raw.write(to: cache.appendingPathComponent("root.raw"))
  }
}

/// A state without a runtime whose fake service accepts the creation and then boots, restarting
/// Linux on the way.
private func absentPair() throws -> PairFixture {
  let pair = try PairFixture(existing: false)
  let boot = BootScript(state: pair.state)
  pair.launch.responder = { method, path, body in
    switch path {
    case "/runtime/create": return mustJSON(200, [:])
    case "/runtime/progress":
      return mustJSON(
        200,
        [
          "api_version": 1, "ready": false, "state": "starting", "phase": "kernel_transition",
          "expected_reboot": true,
        ])
    case "/runtime/start":
      // Long enough for start to read the progress once.
      usleep(300_000)
      return boot.respond(method, path, body)
    default: return boot.respond(method, path, body)
    }
  }
  return pair
}

/// An existing runtime with both services running.
private func readyPair() throws -> PairFixture {
  let pair = try PairFixture()
  _ = try pair.openRuntime()
  pair.launch.register(pair.runtimeJob(loaded: true))
  pair.launch.register(pair.serverJob(loaded: true))
  pair.probe.serving = true
  return pair
}

// MARK: - The progress file

@Test func firstSetupWritesHeaderEventsAndResult() async throws {
  let pair = try absentPair()
  defer { pair.remove() }
  let appliance = try await SmallAppliance(in: pair.tools.root)
  let capture = StartCapture()
  let status = await pair.run(
    fileArguments(canonical(pair), ["--without-client", "--json"]), capture: capture,
    catalog: appliance.entry
  ) { $0.downloader = appliance }
  try #require(status == 0, "\(capture.error)")
  #expect(try jsonObject(Data(capture.output.utf8))["ready"] as? Bool == true)
  #expect(capture.error.isEmpty)

  let records = try lines(canonical(pair))
  let header = try #require(records.first)
  #expect(Set(header.keys) == ["setup", "run_id", "pid", "started_at", "build"])
  #expect(header["setup"] as? Int == 1)
  #expect(UUID(uuidString: try #require(header["run_id"] as? String)) != nil)
  #expect(header["pid"] as? Int == Int(getpid()))
  let started = try #require(ProgressRecord.processStart(getpid()))
  #expect(header["started_at"] as? String == ProgressRecord.time(started))
  #expect(
    header["build"] as? [String: String]
      == ["version": "0.1.0", "revision": String(repeating: "ab", count: 20)])

  let result = try #require(records.last)
  #expect(Set(result.keys) == ["result", "exit", "finished_at"])
  #expect(result["result"] as? String == "ready" && result["exit"] as? Int == 0)

  let events = Array(records.dropFirst().dropLast())
  #expect(
    outcomes(events) == [
      "preflight complete", "acquisition complete", "verification complete",
      "preparation complete", "service_activation complete", "runtime_creation complete",
      "provisioning complete", "readiness complete", "client_setup skipped",
    ])
  #expect(Set(events.map { $0["operation_id"] as? String }).count == 1)
  // The last byte count is not lost, although its blocks arrived within the same second.
  let acquisition = events.filter { $0["stage"] as? String == "acquisition" }
  #expect(acquisition.last?["detail"] as? String == "verified")
  let bytes = acquisition.compactMap { $0["completed_bytes"] as? Int }
  #expect(bytes.last == appliance.archive.count && bytes.count < 20)
  #expect(
    events.contains {
      $0["detail"] as? String == "kernel_transition" && $0["expected_reboot"] as? Bool == true
    })

  #expect(try mode(setup(pair)) == 0o700)
  #expect(try mode(canonical(pair)) == 0o600)
}

@Test func cachedApplianceCompletesWithTheCachedDetail() async throws {
  let pair = try absentPair()
  defer { pair.remove() }
  let appliance = try await SmallAppliance(in: pair.tools.root)
  try appliance.cache(in: pair.state)
  let capture = StartCapture()
  let status = await pair.run(
    fileArguments(canonical(pair), ["--without-client"]), capture: capture,
    catalog: appliance.entry)
  try #require(status == 0, "\(capture.error)")
  #expect(pair.downloader.calls == 0)
  let done = try lines(canonical(pair)).filter {
    $0["stage"] as? String == "acquisition" && $0["state"] as? String == "complete"
  }
  #expect(done.count == 1 && done.first?["detail"] as? String == "cached")
}

@Test func existingRuntimeReportsSkippedStagesAndRunsHaveTheirOwnIDs() async throws {
  let pair = try readyPair()
  defer { pair.remove() }
  var identifiers: [String] = []
  for _ in 1...2 {
    let capture = StartCapture()
    let status = await pair.run(
      fileArguments(canonical(pair), ["--without-client"]), capture: capture)
    try #require(status == 0, "\(capture.error)")
    let records = try lines(canonical(pair))
    identifiers.append(try #require(records.first?["run_id"] as? String))
    #expect(
      outcomes(records) == [
        "preflight complete", "acquisition skipped", "verification skipped",
        "preparation skipped", "runtime_creation skipped", "service_activation complete",
        "provisioning skipped", "readiness complete", "client_setup skipped",
      ])
  }
  #expect(identifiers[0] != identifiers[1])
  // The first run waits for the server under its own ID.
  let pending = setup(pair).appendingPathComponent("pending")
  #expect(try mode(pending) == 0o700)
  let kept = pending.appendingPathComponent("\(identifiers[0]).jsonl")
  #expect(try lines(kept).last?["result"] as? String == "ready")
  #expect(try mode(kept) == 0o600)
}

@Test func failedStageAndProgramOutputStayOutOfTheFile() async throws {
  let pair = try readyPair()
  defer { pair.remove() }
  pair.environment["MACUS_FIXTURE_LIST_FAIL"] = "1"
  let capture = StartCapture()
  #expect(
    await pair.run(
      fileArguments(canonical(pair), ["--incus", pair.tools.incus]), capture: capture) == 1)
  // Standard error quotes what incus printed; the file says only which command failed.
  #expect(capture.error.contains("connection reset by peer"))
  let text = try String(contentsOf: canonical(pair), encoding: .utf8)
  #expect(!text.contains("connection reset by peer"))
  let records = try lines(text)
  let failed = records.filter { $0["state"] as? String == "failed" }
  #expect(failed.count == 1 && failed.first?["stage"] as? String == "client_setup")
  #expect(failed.first?["error_code"] as? String == "io")
  let result = try #require(records.last)
  #expect(result["result"] as? String == "failed" && result["exit"] as? Int == 1)
  #expect(result["error_code"] as? String == "io")
  let message = try #require(result["message"] as? String)
  #expect(message.contains("incus list could not use the registered remote"))
  #expect(message.contains("Start left both services in place"))
  // Nor the local credential or an enrollment token that this start used.
  let store = BearerTokenStore(stateDirectory: pair.state)
  let credential = try #require(BearerTokenStore.readLocalToken(store.localCredentialFile))
  #expect(!text.contains(credential.secret))
}

@Test func recordedMessagesNeverQuoteAProgram() throws {
  let quoted = RuntimeError(.io, "incus remote add failed", quoting: "token SECRET") { ": \($0)" }
    .reworded { "Docker setup failed. \($0) Try again." }
  #expect(quoted.message == "Docker setup failed. incus remote add failed: token SECRET Try again.")
  #expect(quoted.recordedMessage == "Docker setup failed. incus remote add failed Try again.")
  let encoded = try JSON.encoder().encode(quoted)
  #expect(Set(try jsonObject(encoded).keys) == ["code", "message"])
  let plain = RuntimeError(.io, "failed", quoting: "") { ": \($0)" }
  #expect(plain == RuntimeError(.io, "failed") && plain.recordedMessage == "failed")
}

@Test func failedHostCheckReachesTheFile() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let capture = StartCapture()
  #expect(
    await pair.run(fileArguments(canonical(pair)), capture: capture, configure: unsupported) == 1)
  let records = try lines(canonical(pair))
  #expect(outcomes(records) == ["preflight failed"])
  #expect(records.last?["result"] as? String == "failed")
  #expect(records.last?["error_code"] as? String == "unavailable")
  #expect((records.last?["message"] as? String)?.contains("virtualization") == true)
  #expect(pair.downloader.calls == 0 && pair.launch.printed.isEmpty)
}

@Test func dockerFailureReachesTheFileUnderTheSameLock() async throws {
  let pair = try readyPair()
  defer { pair.remove() }
  pair.probe.dockerEngineResponse = LocalHTTPResponse(
    status: 503, body: Data(#"{"error":"unavailable","message":"No engine image."}"#.utf8))
  #expect(
    await pair.run(fileArguments(canonical(pair), ["--incus", pair.tools.incus, "--docker"])) == 1)
  let records = try lines(canonical(pair))
  #expect(!records.contains { $0["state"] as? String == "failed" })
  #expect(outcomes(records).last == "client_setup complete")
  #expect(records.last?["result"] as? String == "failed")
  #expect((records.last?["message"] as? String)?.hasPrefix("Docker setup failed.") == true)
  // The lock is free again.
  try BootstrapLock(directory: pair.state).release()
}

@Test func interruptionIsRecorded() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  pair.launch.responder = BootScript(state: pair.state, startingReads: 1_000).respond
  pair.probe.drop("POST", "/runtime/start", .interruptAfterDispatch)
  #expect(await pair.run(fileArguments(canonical(pair), ["--without-client"])) == 130)
  let result = try #require(try lines(canonical(pair)).last)
  #expect(result["result"] as? String == "interrupted" && result["exit"] as? Int == 130)
  #expect(result["error_code"] as? String == "interrupted")
  #expect((result["message"] as? String)?.contains("not force-stopped") == true)
}

@Test func aHeldLockLeavesTheOtherRunsFileAlone() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  try FileManager.default.createDirectory(at: setup(pair), withIntermediateDirectories: false)
  try writePrivate(Data("the first run\n".utf8), to: canonical(pair))
  let lock = try BootstrapLock(directory: pair.state)
  defer { lock.release() }
  let before = try tree(pair.state)
  let capture = StartCapture()
  #expect(await pair.run(["--json"] + fileArguments(canonical(pair)), capture: capture) == 1)
  #expect(capture.error.contains(#""code":"conflict""#))
  #expect(try tree(pair.state) == before)
}

@Test func thePreviousFileIsKeptBeforeItIsReplaced() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let file = canonical(pair)
  let folder = setup(pair)
  func start(_ capture: StartCapture = StartCapture()) async -> Int32 {
    await pair.run(fileArguments(file), capture: capture, configure: unsupported)
  }

  // No readable header, so no ID: a torn line, other JSON, and an ID that is not a UUID.
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  let unreadable = [
    #"{"setup":1,"run_id":"0"#, "{\"run\":\"old\"}\n", "{\"setup\":1,\"run_id\":\"../../x\"}\n",
  ]
  for text in unreadable {
    try? FileManager.default.removeItem(at: file)
    try writePrivate(Data(text.utf8), to: file)
    #expect(await start() == 1)
  }
  let kept = folder.appendingPathComponent("unreadable")
  #expect(
    Set(
      try FileManager.default.contentsOfDirectory(at: kept, includingPropertiesForKeys: nil)
        .map { try String(contentsOf: $0, encoding: .utf8) }) == Set(unreadable))

  // A run that ended without a result keeps its ID, and is never put over another file.
  let identifier = UUID().uuidString.lowercased()
  let previous = Data("{\"setup\":1,\"run_id\":\"\(identifier)\"}\n".utf8)
  try FileManager.default.removeItem(at: file)
  try writePrivate(previous, to: file)
  #expect(await start() == 1)
  let pending = folder.appendingPathComponent("pending/\(identifier).jsonl")
  #expect(try Data(contentsOf: pending) == previous)

  let current = try Data(contentsOf: file)
  let run = try #require(try lines(file).first?["run_id"] as? String)
  let taken = folder.appendingPathComponent("pending/\(run).jsonl")
  try writePrivate(Data("taken".utf8), to: taken)
  let refused = StartCapture()
  #expect(await start(refused) == 1)
  #expect(refused.error.contains("setup was not started"))
  #expect(try Data(contentsOf: file) == current)
  #expect(try Data(contentsOf: taken) == Data("taken".utf8))

  // A link is neither followed nor replaced.
  let target = pair.tools.root.appendingPathComponent("target")
  try writePrivate(Data("target".utf8), to: target)
  try FileManager.default.removeItem(at: file)
  try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
  #expect(await start() == 1)
  #expect(try Data(contentsOf: target) == Data("target".utf8))
  #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == target.path)
  #expect(pair.downloader.calls == 0)
}

@Test func anotherPathMustNotExist() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let file = pair.tools.root.appendingPathComponent("progress.jsonl")
  #expect(await pair.run(fileArguments(file), configure: unsupported) == 1)
  let written = try Data(contentsOf: file)
  #expect(try lines(file).last?["result"] as? String == "failed")
  let capture = StartCapture()
  #expect(await pair.run(fileArguments(file), capture: capture, configure: unsupported) == 1)
  #expect(capture.error.contains("already exists"))
  #expect(try Data(contentsOf: file) == written)
  // The canonical file is recognized through another spelling of the state directory.
  #expect(await pair.run(fileArguments(canonical(pair)), configure: unsupported) == 1)
  let alias = URL(fileURLWithPath: "/private" + canonical(pair).path)
  #expect(await pair.run(fileArguments(alias), configure: unsupported) == 1)
  #expect(
    try FileManager.default.contentsOfDirectory(
      atPath: setup(pair).appendingPathComponent("pending").path
    ).count == 1)
}

@Test func aFullDiskStopsTheRecordNotTheSetup() throws {
  let directory = URL(fileURLWithPath: "/tmp/macus-full-\(UUID().uuidString.prefix(8))")
  defer { try? FileManager.default.removeItem(at: directory) }
  let paths = RuntimePaths(directory: directory)
  try paths.prepare()
  let space = Space(left: 400)
  let warnings = StartCapture()
  let file = try ProgressFile(
    ProgressFile.canonical(paths), paths: paths, build: BuildIdentity(),
    output: { descriptor, bytes in space.write(descriptor, bytes) },
    warn: { warnings.streams.writeError($0 + "\n") })
  for index in 0..<100 { file.append("{\"line\":\(index)}\n") }
  file.finish(nil)
  let records = try lines(ProgressFile.canonical(paths))
  #expect(records.first?["setup"] as? Int == 1)
  #expect(records.count > 1 && records.count < 100)
  #expect(records.last?["line"] as? Int == records.count - 2)
  #expect(warnings.error.split(separator: "\n").count == 1)

  // Without room for the header there is no run and no file.
  #expect(throws: RuntimeError.self) {
    _ = try ProgressFile(
      directory.appendingPathComponent("other.jsonl"), paths: paths, build: BuildIdentity(),
      output: { _, _ in -1 }, warn: { _ in })
  }
  #expect(
    !FileManager.default.fileExists(atPath: directory.appendingPathComponent("other.jsonl").path))
}

private final class Space: @unchecked Sendable {
  private var left: Int
  init(left: Int) { self.left = left }
  func write(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) -> Int {
    let count = min(left, bytes.count)
    guard count > 0 else {
      errno = ENOSPC
      return -1
    }
    left -= count
    return Darwin.write(descriptor, bytes.baseAddress, count)
  }
}

// MARK: - Events

private final class ManualClock: @unchecked Sendable {
  private let lock = NSLock()
  private var instant = ContinuousClock.now
  func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
  var now: @Sendable () -> ContinuousClock.Instant { { self.lock.withLock { self.instant } } }
}

@Test func eventsAreWrittenOnlyWhenAReaderNeedsThem() throws {
  let clock = ManualClock()
  let capture = StartCapture()
  let write = capture.streams.writeError
  let sink = JSONProgressSink(now: clock.now, write: write, diagnose: { _ in })
  func emit(
    _ stage: StartupStage, _ state: StartupStageState, bytes: Int64? = nil, detail: String? = nil
  ) {
    sink.emit(
      StartupProgressEvent(
        operationID: "one", stage: stage, state: state, elapsedSeconds: 1, completedBytes: bytes,
        totalBytes: bytes == nil ? nil : 5_000, detail: detail))
  }
  emit(.acquisition, .active)
  for block in 1...5_000 {
    clock.advance(.milliseconds(1))
    emit(.acquisition, .active, bytes: Int64(block))
  }
  emit(.acquisition, .complete, detail: "verified")
  var records = try lines(capture.error)
  let bytes = records.compactMap { $0["completed_bytes"] as? Int }
  #expect((5...6).contains(bytes.count) && bytes == bytes.sorted())
  #expect(bytes.last == 5_000)
  #expect(records.last?["state"] as? String == "complete")

  // Only the time differs, so nothing is written, however long the stage takes.
  let count = records.count
  for _ in 0..<100 {
    clock.advance(.seconds(1))
    emit(.provisioning, .active, detail: "packages")
  }
  emit(.provisioning, .active, detail: "storage")
  emit(.provisioning, .complete)
  // A report that arrives after the stage resolved does not reopen it.
  emit(.provisioning, .active, detail: "storage")
  records = try lines(capture.error)
  #expect(records.count == count + 3)

  // An interrupted download keeps the last count it received.
  let second = StartCapture()
  let interrupted = JSONProgressSink(
    now: clock.now, write: second.streams.writeError, diagnose: { _ in })
  for block in [1, 2, 3] {
    interrupted.emit(
      StartupProgressEvent(
        operationID: "two", stage: .acquisition, state: .active, elapsedSeconds: 0,
        completedBytes: Int64(block)))
  }
  interrupted.finish()
  #expect(try lines(second.error).compactMap { $0["completed_bytes"] as? Int } == [1, 3])
}

@Test func jsonProgressWithoutAFileGoesToStandardError() async throws {
  let pair = try readyPair()
  defer { pair.remove() }
  // Another application's unreadable plist makes start warn.
  try FileManager.default.createDirectory(at: pair.agents, withIntermediateDirectories: true)
  try Data("not a plist".utf8).write(
    to: pair.agents.appendingPathComponent("com.example.other.plist"))
  let capture = StartCapture()
  let status = await pair.run(
    successful + ["--json", "start", "--without-client", "--progress", "json"], capture: capture)
  try #require(status == 0, "\(capture.error)")
  let records = try lines(capture.error)
  #expect(outcomes(records).count == 9)
  #expect(!records.contains { $0["setup"] != nil || $0["result"] != nil })
  #expect(!FileManager.default.fileExists(atPath: setup(pair).path))
}

@Test func ordinaryStartWritesNoProgressFile() async throws {
  let pair = try readyPair()
  defer { pair.remove() }
  let capture = StartCapture()
  let status = await pair.run(
    successful + ["start", "--without-client", "--progress", "plain"], capture: capture)
  try #require(status == 0, "\(capture.error)")
  #expect(capture.error.contains("9/9 stages resolved"))
  #expect(!capture.error.contains("operation_id"))
  #expect(!FileManager.default.fileExists(atPath: setup(pair).path))
}

@Test func progressAndPlanOptionsAreCheckedBeforeAnythingRuns() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let file = canonical(pair).path
  let invalid = [
    ["runtime", "upgrade", "--progress", "json"], ["runtime", "status", "--plan"],
    ["start", "--progress-file", file], ["start", "--progress", "plain", "--progress-file", file],
    ["start", "--progress", "json", "--progress-file", "relative"],
    ["start", "--progress", "json", "--progress-file"],
    ["runtime", "upgrade", "--progress", "plain", "--progress-file", file],
    ["start", "--plan", "--progress", "plain"], ["start", "--plan", "--docker"],
    ["start", "--plan", "--progress", "json", "--progress-file", file],
    ["start", "--plan", "--plan"], ["start", "--plan", "--without-client", "--remote", "other"],
  ]
  for arguments in invalid {
    #expect(await pair.run(arguments) == 2, "\(arguments)")
  }
  #expect(try tree(pair.state).isEmpty)
}

// MARK: - The plan

private func plan(
  _ pair: PairFixture, _ options: [String] = ["--without-client"],
  catalog: ApplianceCatalogEntry? = nil
) async throws -> [String: Any] {
  let capture = StartCapture()
  let status = await pair.run(
    ["start", "--plan", "--json"] + options, capture: capture, catalog: catalog)
  try #require(status == 0, "\(capture.error)")
  #expect(capture.error.isEmpty)
  // Neither launchd nor the gateway was asked.
  #expect(pair.launch.printed.isEmpty && pair.probe.requests.isEmpty && pair.probe.asks == 0)
  #expect(pair.downloader.calls == 0)
  return try jsonObject(Data(capture.output.utf8))
}

private func skipped(_ plan: [String: Any]) -> [String] {
  (plan["stages"] as? [[String: Any]] ?? []).filter { $0["skip"] as? Bool == true }
    .compactMap { $0["stage"] as? String }
}

@Test func planOfAFreshStateReportsTheDownloadAndWritesNothing() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let fresh = try await plan(pair, ["--incus", pair.tools.incus])
  #expect(try tree(pair.state).isEmpty)
  #expect(fresh["plan"] as? Int == 1 && fresh["runtime"] as? String == "absent")
  #expect(fresh["state_directory"] as? String == pair.state.path)
  let appliance = try #require(fresh["appliance"] as? [String: Any])
  #expect(appliance["id"] as? String == ApplianceCatalogEntry.current.id)
  #expect(appliance["cached"] as? Bool == false)
  #expect(appliance["download_required"] as? Bool == true)
  #expect(
    appliance["download_bytes"] as? Int64 == ApplianceCatalogEntry.current.archiveBytes)
  #expect(
    fresh["configuration"] as? [String: Int]
      == ["cpu_count": 4, "memory_mib": 4096, "data_disk_gib": 32])
  #expect((fresh["stages"] as? [[String: Any]])?.count == ProgressOperation.startup.stages)
  #expect(skipped(fresh).isEmpty)

  // The same without the directory, which is not created.
  try FileManager.default.removeItem(at: pair.state)
  let missing = try await plan(pair, ["--incus", pair.tools.incus])
  #expect(missing as NSDictionary == fresh as NSDictionary)
  #expect(!FileManager.default.fileExists(atPath: pair.state.path))
}

@Test func planTakesNoLockAndSeesACachedAppliance() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let small = try await SmallAppliance(in: pair.tools.root)
  try small.cache(in: pair.state)
  // Another start is running.
  let lock = try BootstrapLock(directory: pair.state)
  defer { lock.release() }
  let before = try tree(pair.state)
  var appliance = try #require(
    try await plan(pair, catalog: small.entry)["appliance"] as? [String: Any])
  #expect(appliance["cached"] as? Bool == true)
  #expect(appliance["download_required"] as? Bool == false)
  #expect(appliance["download_bytes"] as? Int == 0)
  #expect(try tree(pair.state) == before)

  // Another size is not the catalog's appliance.
  appliance = try #require(try await plan(pair)["appliance"] as? [String: Any])
  #expect(appliance["cached"] as? Bool == false)
}

@Test func planOfAnExistingRuntimeReportsItsOwnResources() async throws {
  let pair = try PairFixture()
  defer { pair.remove() }
  var configuration = RuntimeConfiguration(applianceManifestPath: "/tmp/manifest.json")
  configuration.cpuCount = 6
  configuration.memoryMib = 8_192
  configuration.dataDiskGib = 64
  let file = pair.state.appendingPathComponent("config.json")
  try JSON.encoder().encode(configuration).write(to: file)
  let before = try tree(pair.state)
  let existing = try await plan(pair)
  #expect(existing["runtime"] as? String == "existing")
  let appliance = try #require(existing["appliance"] as? [String: Any])
  #expect(appliance["id"] == nil && appliance["download_required"] as? Bool == false)
  #expect(
    existing["configuration"] as? [String: Int]
      == ["cpu_count": 6, "memory_mib": 8_192, "data_disk_gib": 64])
  #expect(
    skipped(existing) == [
      "acquisition", "verification", "preparation", "runtime_creation", "client_setup",
    ])
  #expect(try tree(pair.state) == before)

  // Start refuses incomplete disks, and so does the plan.
  try FileManager.default.removeItem(at: pair.state.appendingPathComponent("runtime/data.raw"))
  let capture = StartCapture()
  #expect(await pair.run(["start", "--plan", "--without-client"], capture: capture) == 1)
  #expect(capture.error.contains("Incomplete runtime"))
}

@Test func planFailsWhereStartWould() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let changes: [(String, @Sendable (inout StartupOverrides) -> Void)] = [
    ("virtualization is unavailable", { unsupported(&$0) }),
    ("missing the virtualization entitlement", { $0.hasEntitlement = { false } }),
    ("Incus CLI was not found", { _ in }),
  ]
  for (message, change) in changes {
    var errors: [String] = []
    for options in [["start", "--plan"], ["start"]] {
      let capture = StartCapture()
      #expect(
        await pair.run(["--json"] + options, capture: capture, configure: change) == 1, "\(message)"
      )
      #expect(capture.error.contains(message), "\(capture.error)")
      errors.append(try #require(capture.error.split(separator: "\n").last.map(String.init)))
    }
    #expect(errors[0] == errors[1])
  }
  #expect(try tree(pair.state).isEmpty)
}

@Test func planReadsWellForPeople() async throws {
  let pair = try PairFixture(existing: false)
  defer { pair.remove() }
  let capture = StartCapture()
  #expect(await pair.run(["start", "--plan", "--without-client"], capture: capture) == 0)
  for expected in [
    pair.state.path, "Download \(ApplianceCatalogEntry.current.id)", "4096 MiB", "32 GiB",
    "Skipped client setup", "Nothing was changed.",
  ] {
    #expect(capture.output.contains(expected), "\(expected)")
  }
}

// MARK: - Examples for other programs

private struct SetupFixtures {
  static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Integration/fixtures/setup", isDirectory: true)
  private static let began = Date(timeIntervalSince1970: 1_767_258_000)
  private static let total: Int64 = 1_000_000_000

  typealias Step = (
    seconds: Int, stage: StartupStage, state: StartupStageState, detail: String?, bytes: Int64?
  )

  static func progress(
    _ number: Int, _ steps: [Step], end: (seconds: Int, failure: (any Error)?)?
  ) -> String {
    let capture = StartCapture()
    let write = capture.streams.writeOutput
    let run = UUID(uuidString: "00000000-0000-4000-8000-00000000000\(number)")!
    write(
      ProgressRecord.line(
        ProgressRecord.header(
          runID: run, processID: 4242, startedAt: began,
          build: BuildIdentity(version: "0.1.0", revision: String(repeating: "ab", count: 20)))))
    let clock = ManualClock()
    let sink = JSONProgressSink(now: clock.now, write: write, diagnose: { _ in })
    for step in steps {
      clock.advance(.seconds(2))
      let failure = step.state == .failed ? (end?.failure as? RuntimeError) : nil
      sink.emit(
        StartupProgressEvent(
          operationID: "10000000-0000-4000-8000-00000000000\(number)", stage: step.stage,
          state: step.state, elapsedSeconds: step.seconds, completedBytes: step.bytes,
          totalBytes: step.bytes == nil ? nil : total, detail: failure?.message ?? step.detail,
          errorCode: failure?.code.rawValue,
          expectedReboot: step.detail == "kernel_transition"))
    }
    if let end {
      write(
        ProgressRecord.line(
          ProgressRecord.result(
            end.failure, finishedAt: began.addingTimeInterval(TimeInterval(end.seconds)))))
    }
    return capture.output
  }

  static func plan(_ runtime: ExistingRuntime, cached: Bool, withoutClient: Bool) throws -> String {
    var skipped: Set<StartupStage> = withoutClient ? [.clientSetup] : []
    if runtime == .existing {
      skipped.formUnion([.acquisition, .verification, .preparation, .runtimeCreation])
    }
    return try jsonText(
      StartupPlan(
        stateDirectory: "/Users/example/.tama/incus-mac", runtime: runtime,
        applianceID: runtime == .absent ? "example-appliance" : nil, cached: cached,
        downloadBytes: runtime == .absent && !cached ? total : 0, cpuCount: 4, memoryMib: 4_096,
        dataDiskGib: 32,
        stages: StartupStage.startStages.map { .init(stage: $0, skip: skipped.contains($0)) }
      ).object)
  }

  static func all() throws -> [String: String] {
    let host: [Step] = [
      (0, .preflight, .active, nil, nil), (1, .preflight, .complete, nil, nil),
      (1, .acquisition, .active, nil, nil),
    ]
    let download: [Step] = [
      (2, .acquisition, .active, nil, 12_000_000), (30, .acquisition, .active, nil, 340_000_000),
      (58, .acquisition, .active, nil, 690_000_000),
    ]
    func prepared(_ start: Int, _ detail: String) -> [Step] {
      [
        (start, .acquisition, .complete, detail, nil), (start, .verification, .complete, nil, nil),
        (start, .preparation, .active, nil, nil), (start + 1, .preparation, .complete, nil, nil),
        (start + 1, .serviceActivation, .active, nil, nil),
        (start + 6, .serviceActivation, .complete, nil, nil),
        (start + 6, .runtimeCreation, .active, nil, nil),
        (start + 9, .runtimeCreation, .complete, nil, nil),
        (start + 9, .provisioning, .active, nil, nil), (start + 9, .readiness, .active, nil, nil),
        (start + 15, .provisioning, .active, "image", nil),
        (start + 24, .provisioning, .active, "storage", nil),
      ]
    }
    func ready(_ start: Int) -> [Step] {
      [
        (start, .provisioning, .active, "kernel_transition", nil),
        (start + 20, .provisioning, .active, "incus", nil),
        (start + 35, .provisioning, .complete, nil, nil),
        (start + 35, .readiness, .complete, nil, nil),
        (start + 35, .clientSetup, .skipped, nil, nil),
      ]
    }
    let finished: [Step] = [(86, .acquisition, .active, nil, total)]
    let interrupted = StartupInterrupted(
      message:
        "Start interrupted. Observed runtime state is starting. The guest was not force-stopped; run macus runtime stop if you need to stop it. Disks and logs were preserved."
    )
    return [
      "plan-fresh.json": try plan(.absent, cached: false, withoutClient: false),
      "plan-cached.json": try plan(.absent, cached: true, withoutClient: false),
      "plan-existing.json": try plan(.existing, cached: false, withoutClient: true),
      "progress-running.jsonl": progress(1, host + download, end: nil),
      "progress-ready.jsonl": progress(
        2, host + download + finished + prepared(110, "verified") + ready(150), end: (185, nil)),
      "progress-cached.jsonl": progress(
        3, host + prepared(9, "cached") + ready(50), end: (85, nil)),
      "progress-failed.jsonl": progress(
        4,
        host + download + finished + prepared(110, "verified")
          + [(700, .provisioning, .failed, nil, nil)],
        end: (700, RuntimeError(.timeout, "The guest did not report ready before the deadline."))),
      "progress-interrupted.jsonl": progress(
        5, host + download + finished + prepared(110, "verified"), end: (140, interrupted)),
    ]
  }
}

@Test func setupFixturesMatchTheWriter() throws {
  let files = try SetupFixtures.all()
  if ProcessInfo.processInfo.environment["MACUS_WRITE_SETUP_FIXTURES"] == "1" {
    for (name, text) in files {
      try Data(text.utf8).write(to: SetupFixtures.directory.appendingPathComponent(name))
    }
  }
  for (name, text) in files {
    let file = SetupFixtures.directory.appendingPathComponent(name)
    #expect(try String(contentsOf: file, encoding: .utf8) == text, "\(name)")
  }
  #expect(
    Set(try FileManager.default.contentsOfDirectory(atPath: SetupFixtures.directory.path))
      == Set(files.keys).union(["README.md"]))
}
