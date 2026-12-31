import CryptoKit
import Darwin
import Foundation
import Testing

@testable import Macus

// MARK: Fixture guest

/// A guest for `FixtureGuestDriver`: the real guest bridge serves its vsock ports as Unix
/// sockets, over an Incus fixture that lists names. The router is a fixture too, because no
/// exos-router exists yet. Every connection to a port and every Incus request is logged.
private final class BridgeGuest: @unchecked Sendable {
  let directory: URL
  private let process = Process()
  private let input = Pipe()

  private static let script = """
    import http.server, importlib.util, json, os, socket, socketserver, sys, threading
    path, root, ports, exos = sys.argv[1], sys.argv[2], sys.argv[3].split(","), int(sys.argv[4])
    spec = importlib.util.spec_from_file_location("bridge", path)
    bridge = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(bridge)
    bridge.INCUS_SOCKET, bridge.EXOS_ROUTER_SOCKET = root + "/i", root + "/r"
    bridge.relay_ready.set()
    bridge.exos_ready.set()
    bridge.EXOS_SEED, bridge.EXOS_RESTART_PENDING = root + "/seed/seed.json", root + "/pending"
    if os.environ.get("DISK_HOST"):
        # An image that keeps the state of exOS on the data disk. This file is the pool.
        bridge.EXOS_STATE_LIST = root + "/list-of-state"
        open(bridge.EXOS_STATE_LIST, "w").close()
        # The daemon compares the versions of the state with a catalog, and other tests do that.
        whole = bridge.exos_health
        versions = ("image_versions", "checkpoint_key")
        bridge.exos_health = lambda: {k: v for k, v in whole().items() if k not in versions}
        def pool_host():
            text = open(root + "/host").read() if os.path.exists(root + "/host") else ""
            if text == "unknown":
                raise OSError("the pool cannot be read")
            return text or None
        bridge.read_exos_host = pool_host
    bridge.load_exos_seed()
    # The baseline. This account stands in for root and for the group of exOS.
    bridge.EXOS_POLICY, bridge.EXOS_POLICY_REPORT = root + "/policy/baseline.json", root + "/policy.json"
    bridge.EXOS_POLICY_OWNER, bridge.exos_group = os.getuid(), os.getgid
    if sys.argv[6] != "absent":
        os.mkdir(root + "/policy", 0o750)
    if sys.argv[6] == "old":
        del bridge.EXOS_READS[bridge.EXOS_POLICY_STATUS_REQUEST]
        del bridge.EXOS_DELIVERIES[bridge.EXOS_POLICY_REQUEST]
    stores = bridge.install_exos_policy
    def install(data):
        log("baseline")
        return stores(data)
    bridge.install_exos_policy = install
    report = bridge.exos_health
    bridge.exos_health = lambda: {**report(), "relay_version": exos} if exos else None
    if "8449" not in ports:
        reported = bridge.exos_health
        bridge.exos_health = lambda: {k: v for k, v in reported().items() if k != "seed"} if exos else None
    lock = threading.Lock()
    program = sys.argv[5]
    if program == "old":
        described = bridge.exos_health
        bridge.exos_health = lambda: {k: v for k, v in (described() or {}).items() if k != "incus_access"} or None
    bridge.EXOS_ACCESS_SOCKET = root + "/a"
    bridge.exos_access_in_image = lambda: program == "present"
    def log(line):
        with lock, open(root + "/log", "a") as stream:
            stream.write(line + "\\n")
    def restart():
        log("restart")
        if os.environ.get("DISK_HOST") and not os.path.exists(root + "/host"):
            with open(root + "/host", "w") as stream:
                stream.write(json.load(open(bridge.EXOS_SEED))["host_id"])
        if os.path.exists(root + "/stuck"):
            raise bridge.subprocess.SubprocessError()
    bridge.restart_exos = restart
    pool = "/1.0/storage-pools/default/volumes"
    names = {
        "/1.0": {"environment": {"server_version": "7.0.1"}, "api_extensions": ["instance_oci"]},
        "/1.0/projects": ["/1.0/projects/default", "/1.0/projects/team%20a"],
        "/1.0/instances?project=default": ["/1.0/instances/web", "/1.0/instances/db"],
        pool + "?project=default": [pool + "/container/web", pool + "/custom/my%2Fvol", pool + "/image/abc"],
        "/1.0/networks?project=default&recursion=1":
            [{"name": "incusbr0", "managed": True}, {"name": "eth0", "managed": False}],
        "/1.0/profiles?project=default": ["/1.0/profiles/default"],
        "/1.0/instances?project=team%20a": ["/1.0/instances/job?project=team%20a"],
        pool + "?project=team%20a": [],
        "/1.0/networks?project=team%20a&recursion=1": [],
        "/1.0/profiles?project=team%20a": ["/1.0/profiles/default?project=team%20a"],
        "/1.0/operations?all-projects=true&recursion=1": {},
    }
    class Incus(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def address_string(self): return "incus"
        def log_message(self, *arguments): pass
        def do_GET(self):
            log("incus " + self.path)
            known = self.path == "/internal/ready" or self.path in names
            broken = os.path.exists(root + "/broken") and "instances" in self.path
            body = json.dumps({"metadata": names.get(self.path)}).encode()
            self.send_response(500 if broken else 200 if known else 404)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    access = {"state": "waiting", "start": "ab" * 16, "projects": [], "skipped": []}
    class Program(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def address_string(self): return "program"
        def log_message(self, *arguments): pass
        def answer(self, code, value):
            body = json.dumps(value).encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def do_GET(self):
            log("status")
            if os.path.exists(root + "/report"):
                return self.answer(200, json.load(open(root + "/report")))
            self.answer(200, access)
        def do_PUT(self):
            log("list")
            data = self.rfile.read(int(self.headers["Content-Length"]))
            if os.path.exists(root + "/refusal"):
                return self.answer(422, {"error": open(root + "/refusal").read()})
            with open(root + "/list", "wb") as stream:
                stream.write(data)
            access.update(state="ready", revision=12, generation=1, projects=["agents"],
                skipped=[{"project": "builds", "reason": "unrestricted"}],
                certificate={"fingerprint": "cd" * 32, "generation": 1, "not_after": 2113862400000},
                corrected={"at": 1798502400000, "kind": "projects"})
            self.answer(200, access)
    class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
        daemon_threads, request_queue_size = True, 128
    threading.Thread(target=Server(root + "/i", Incus).serve_forever, daemon=True).start()
    if program == "present":
        threading.Thread(target=Server(root + "/a", Program).serve_forever, daemon=True).start()
    bridge.refresh_exos_access()
    handlers = {"8443": bridge.flow_relay, "8444": bridge.health, "8446": bridge.exos_relay,
                "8448": bridge.inventory, "8449": bridge.exos_delivery}
    def accept(listener, port):
        while True:
            client, _ = listener.accept()
            log("port " + port)
            def serve(client=client):
                try:
                    with client:
                        handlers[port](client)
                except (OSError, ValueError):
                    pass
            threading.Thread(target=serve, daemon=True).start()
    for port in ports:
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(root + "/vsock-" + port + ".sock")
        os.chmod(root + "/vsock-" + port + ".sock", 0o600)
        listener.listen(128)
        threading.Thread(target=accept, args=(listener, port), daemon=True).start()
    log("started")
    sys.stdin.read()
    """

  /// `exos` is the relay version the helper reports. Without one it is an old appliance, which
  /// serves neither of the ports that came with exOS. `takesSeed` is false for the helpers that
  /// came after it and before the seed port. `access` is the program that takes the list of
  /// agent projects: in the image, `absent` from it, or `old` for a helper that takes no list.
  /// With `namesHost` the image keeps the state of exOS on the data disk. `policy` is the
  /// directory for the baseline: in the image, `absent` from it, or `old` for a helper that
  /// takes no baseline.
  init(
    exos: Int? = 1, takesSeed: Bool = true, access: String = "present", namesHost: Bool = false,
    policy: String = "present"
  ) async throws {
    directory = URL(fileURLWithPath: "/private/tmp/mxr-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
      "python3", "-c", Self.script, BridgeInterop.bridgePath, directory.path,
      (exos == nil ? "8443,8444" : "8443,8444,8446,8448") + (takesSeed ? ",8449" : ""),
      "\(exos ?? 0)", access, policy,
    ]
    process.standardInput = input
    if namesHost {
      process.environment = ProcessInfo.processInfo.environment.merging(["DISK_HOST": "1"]) { $1 }
    }
    try process.run()
    for _ in 0..<1_000 where log.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    guard !log.isEmpty else { throw RuntimeError(.io, "The fixture guest did not start") }
  }

  var log: [String] {
    let text = try? String(
      contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)
    return (text ?? "").split(separator: "\n").map(String.init)
  }
  func count(_ line: String) -> Int { log.filter { $0 == line }.count }
  func router() throws -> FixtureRouter { try FixtureRouter(directory: directory) }
  /// Whether Incus fails to list instances.
  func setBroken(_ broken: Bool) { set("broken", broken) }
  /// Whether exOS fails to restart.
  func setStuck(_ stuck: Bool) { set("stuck", stuck) }
  /// What the program reports from now on, whatever that is.
  func setReport(_ report: String) throws {
    try Data(report.utf8).write(to: directory.appendingPathComponent("report"))
  }
  /// The error with which the program refuses each list.
  func setRefusal(_ error: String) throws {
    try Data(error.utf8).write(to: directory.appendingPathComponent("refusal"))
  }
  private func set(_ name: String, _ present: Bool) {
    let file = directory.appendingPathComponent(name)
    if present {
      FileManager.default.createFile(atPath: file.path, contents: nil)
    } else {
      try? FileManager.default.removeItem(at: file)
    }
  }
  func stop() {
    try? input.fileHandleForWriting.close()
    if process.isRunning { process.terminate() }
    try? FileManager.default.removeItem(at: directory)
  }
}

/// Stands in for exos-router. It answers the readiness route as told and hands every other
/// connection to `serve`, each on its own thread.
private final class FixtureRouter: @unchecked Sendable {
  enum Ready {
    case answer(Int, String)
    case silent
  }
  private let listener: PrivateUNIXSocket
  private let lock = NSLock()
  private var ready = Ready.answer(200, #"{"protocol":"exos-router/1"}"#)
  private var handler: @Sendable (SocketDescriptor, Data) -> Void = { _, _ in }
  private var requests: [String] = []

  init(directory: URL) throws {
    listener = try PrivateUNIXSocket(name: "r", directory: directory, removesDirectory: false)
    listener.serve { [weak self] descriptor in
      guard let self, let connection = try? SocketDescriptor(descriptor) else { return }
      Thread.detachNewThread { self.accept(connection) }
    }
  }
  func answer(_ value: Ready) { lock.withLock { ready = value } }
  func serve(_ value: @escaping @Sendable (SocketDescriptor, Data) -> Void) {
    lock.withLock { handler = value }
  }
  var readinessRequests: [String] { lock.withLock { requests } }
  func stop() { listener.stop() }

  private func accept(_ connection: SocketDescriptor) {
    // The helper's own check connects and closes without a byte.
    guard let first = try? connection.read(), !first.isEmpty else { return }
    let text = String(decoding: first, as: UTF8.self)
    guard text.hasPrefix("GET /ready ") else {
      lock.withLock { handler }(connection, first)
      return
    }
    lock.withLock { requests.append(text) }
    switch lock.withLock({ ready }) {
    case .answer(let status, let body):
      try? connection.write(
        httpMessage(
          status: "HTTP/1.1 \(status) Fixture", headers: ["Content-Length: \(body.utf8.count)"],
          body: Data(body.utf8)))
      connection.shutdownWrite()
    case .silent:
      // Until the asker gives up.
      while let chunk = try? connection.read(), !chunk.isEmpty {}
    }
  }
}

/// `FixtureGuestDriver` on a host said to support virtualization, which CI's does not.
private actor BridgeVM: VirtualMachineDriver {
  private let guest: FixtureGuestDriver
  init(_ guest: BridgeGuest) { self.guest = FixtureGuestDriver(directory: guest.directory) }
  func capabilities() async -> HostCapabilities {
    HostCapabilities(supported: true, nestedVirtualization: true)
  }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    try await guest.start(configuration: configuration, paths: paths)
  }
  func requestStop() async throws { try await guest.requestStop() }
  func forceStop() async throws { try await guest.forceStop() }
  func isRunning() async -> Bool { await guest.isRunning() }
  func openStream(port: UInt32) async throws -> GuestStream {
    try await guest.openStream(port: port)
  }
  func health() async throws -> GuestHealth { try await guest.health() }
}

/// A ready runtime serving its sockets over a fixture guest.
private struct ExosRuntime {
  let state: Fixture
  let guest: BridgeGuest
  let service: RuntimeService
  let server: APIServer

  init(
    exos: Int? = 1, takesSeed: Bool = true, access: String = "present", namesHost: Bool = false,
    policy: String = "present", startLimit: Duration = .seconds(120),
    probeTimeout: Duration = .seconds(10)
  ) async throws {
    state = try Fixture()
    guest = try await BridgeGuest(
      exos: exos, takesSeed: takesSeed, access: access, namesHost: namesHost, policy: policy)
    service = try RuntimeService(
      driver: BridgeVM(guest),
      store: StateStore(paths: state.paths), stallLimit: .seconds(300),
      exosProbeTimeout: probeTimeout, exosStartLimit: startLimit)
    server = try await APIServer(service: service, paths: state.paths)
  }
  func start() async throws { #expect(try await service.start().state == .ready) }
  func client(_ path: URL? = nil) throws -> SocketDescriptor {
    try connectUnix(path ?? state.paths.exosSocket)
  }
  func exos() async -> ExosStatus? { await service.status().exos }
  func json(_ path: String) async throws -> [String: Any] {
    let response = try await get(path)
    #expect(response.status == 200)
    return try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
  }
  func get(_ path: String) async throws -> LocalHTTPResponse {
    let socket = try client(state.paths.controlSocket)
    return try await SocketIO.run {
      try UnixHTTPClient.exchange(
        on: socket, method: "GET", path: path, deadline: .now.advanced(by: .seconds(10)))
    }
  }
  /// `PUT /exos/seed` on the daemon's private socket, as the server sends it.
  func deliver(_ seed: Data, to path: String = "/exos/seed") async throws -> (
    status: Int, text: String, value: [String: Any]
  ) {
    let socket = try client(state.paths.controlSocket)
    let answer = try await SocketIO.run {
      try socket.write(
        Data("PUT \(path) HTTP/1.1\r\nContent-Length: \(seed.count)\r\n\r\n".utf8) + seed)
      return try readAll(socket)
    }
    let text = String(decoding: answer, as: UTF8.self)
    let body = try #require(text.range(of: "\r\n\r\n")).upperBound
    let value = try JSONSerialization.jsonObject(with: Data(text[body...].utf8)) as? [String: Any]
    return (try #require(Int(text.dropFirst(9).prefix(3))), text, value ?? [:])
  }
  func installedSeed() async throws -> [String: String]? {
    try await json("/runtime/health")["exos_seed"] as? [String: String]
  }
  func close() async {
    await server.stop()
    guest.stop()
    state.clean()
  }
}

private func connectUnix(_ url: URL) throws -> SocketDescriptor {
  let socket = try SocketDescriptor(Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8)) }
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.connect(socket.rawValue, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  guard connected == 0 else { throw RuntimeError(.io, "Cannot connect (errno \(errno))") }
  socket.timeout(seconds: 10)
  return socket
}

/// Bytes the router wrote so far.
private final class ByteCount: @unchecked Sendable {
  private let lock = NSLock()
  private var total = 0
  func add(_ count: Int) { lock.withLock { total += count } }
  var value: Int { lock.withLock { total } }
}

// MARK: Relay

@Test func exosSocketRelaysBinaryAndHalfCloseToTheRouter() async throws {
  let runtime = try await ExosRuntime()
  let router = try runtime.guest.router()
  try await runtime.start()
  let request =
    Data([0, 255, 13, 10]) + Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0) })
  let response = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
  // The answer starts only after the request has ended, so the half-close must arrive.
  router.serve { connection, first in
    let received = first + ((try? readAll(connection)) ?? Data())
    try? connection.write(received == request ? response : Data("changed".utf8))
    connection.shutdownWrite()
  }
  let client = try runtime.client()
  let received = try await SocketIO.run {
    try client.write(request)
    client.shutdownWrite()
    return try readAll(client)
  }
  #expect(received == response)
  #expect(runtime.guest.count("port 8446") == 1)
  router.stop()
  await runtime.close()
}

@Test func stalledExosStreamHoldsUpNothingElse() async throws {
  let runtime = try await ExosRuntime()
  let router = try runtime.guest.router()
  try await runtime.start()
  let payload = Data((0..<8_000_000).map { UInt8(truncatingIfNeeded: $0 / 3) })
  let written = ByteCount()
  router.serve { connection, first in
    guard first == Data("stall".utf8) else {
      try? connection.write(first)
      connection.shutdownWrite()
      return
    }
    for start in stride(from: 0, to: payload.count, by: 65_536) {
      let part = payload[start..<min(start + 65_536, payload.count)]
      guard (try? connection.write(Data(part))) != nil else { return }
      written.add(part.count)
    }
    connection.shutdownWrite()
  }
  let stalled = try runtime.client()
  try stalled.write(Data("stall".utf8))
  // It stops at one window beyond what the sockets on the way hold.
  var before = -1
  while written.value == 0 || written.value != before {
    before = written.value
    try await Task.sleep(for: .milliseconds(300))
  }
  #expect(written.value < payload.count / 2)

  let other = try runtime.client()
  let echoed = try await SocketIO.run {
    try other.write(Data("echo".utf8))
    return try readAll(other)
  }
  #expect(echoed == Data("echo".utf8))
  let status = await runtime.service.status()
  #expect(status.state == .ready)
  #expect(status.exos == ExosStatus(state: .ready, detail: nil))
  #expect(try await runtime.json("/runtime/health")["incus_version"] as? String == "7.0.1")

  let rest = try await SocketIO.run {
    let data = try readUntil(stalled, count: payload.count)
    stalled.shutdownWrite()
    return data
  }
  #expect(rest == payload)
  router.stop()
  await runtime.close()
}

@Test func exosSocketClosesWithoutAnAnswerWhileNoRouterServes() async throws {
  let runtime = try await ExosRuntime()
  // Before the runtime runs, and then with a guest whose router is absent.
  for started in [false, true] {
    if started { try await runtime.start() }
    let client = try runtime.client()
    let received = try await SocketIO.run {
      try? client.write(Data("GET / HTTP/1.1\r\n\r\n".utf8))
      return (try? readAll(client)) ?? Data()
    }
    #expect(received.isEmpty)
  }
  #expect(runtime.guest.count("port 8446") == 1)
  // The runtime is as ready as before.
  #expect(await runtime.service.status().state == .ready)
  await runtime.close()
}

/// Holds one stream open attempt until the test lets it through.
private actor SlowStreamVM: VirtualMachineDriver {
  private var running = false
  private var gate: CheckedContinuation<Void, Never>?
  var waiting: Bool { gate != nil }
  func capabilities() async -> HostCapabilities {
    HostCapabilities(supported: true, nestedVirtualization: true)
  }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    running = true
  }
  func requestStop() async throws { running = false }
  func forceStop() async throws { running = false }
  func isRunning() async -> Bool { running }
  func openStream(port: UInt32) async throws -> GuestStream {
    await withCheckedContinuation { gate = $0 }
    return GuestStream(socket: try socketPair().0) {}
  }
  func release() {
    gate?.resume()
    gate = nil
  }
  func health() async throws -> GuestHealth {
    GuestHealth(
      incusVersion: "test", apiExtensions: [], kvm: true,
      exos: GuestExos(relayVersion: FlowRelayProtocol.version, router: "unavailable"))
  }
}

@Test func exosStreamOfAnEarlierBootIsRefused() async throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let driver = SlowStreamVM()
  let service = try RuntimeService(driver: driver, store: StateStore(paths: fixture.paths))
  #expect(try await service.start().state == .ready)
  let opening = Task { try await service.openExosStream() }
  while !(await driver.waiting) { try await Task.sleep(for: .milliseconds(5)) }
  #expect(try await service.restart().state == .ready)
  await driver.release()
  await #expect(throws: RuntimeError.self) { try await opening.value }
}

@Test @MainActor func exosSocketIsPrivateAndOptional() throws {
  let fixture = try Fixture()
  defer { fixture.clean() }
  let service = try RuntimeService(driver: FakeVM(), store: StateStore(paths: fixture.paths))
  let path = fixture.paths.exosSocket
  let server = try APIServer(service: service, paths: fixture.paths)
  let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
  #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
  server.stop()
  #expect(!exists(path))

  // A file that is not ours to replace costs only the exOS relay.
  try Data("owner file".utf8).write(to: path)
  let second = try APIServer(service: service, paths: fixture.paths)
  #expect(exists(fixture.paths.controlSocket) && exists(fixture.paths.incusSocket))
  #expect(exists(fixture.paths.portsSocket))
  second.stop()
  #expect(try Data(contentsOf: path) == Data("owner file".utf8))
}

// MARK: Readiness

@Test(arguments: [Int?.none, 2])
func applianceWithoutThisRelayIsIncompatibleAndGetsNoRequest(relay: Int?) async throws {
  let runtime = try await ExosRuntime(exos: relay)
  let router = try runtime.guest.router()
  try await runtime.start()
  let status = await runtime.service.status()
  #expect(status.state == .ready && status.lastError == nil)
  #expect(status.exos?.state == .incompatible)
  #expect(status.exos?.detail?.contains("macus runtime upgrade") == true)
  let incus = runtime.guest.count("port 8443")
  let client = try runtime.client()
  let received = try await SocketIO.run {
    try? client.write(Data("GET / HTTP/1.1\r\n\r\n".utf8))
    return (try? readAll(client)) ?? Data()
  }
  #expect(received.isEmpty)
  // Nothing meant for exOS took the Incus relay instead.
  #expect(runtime.guest.count("port 8443") == incus)
  #expect(runtime.guest.count("port 8446") == 0 && router.readinessRequests.isEmpty)
  router.stop()
  await runtime.close()
}

@Test func exosReadinessFollowsTheRouterAndNeverTheRuntime() async throws {
  let runtime = try await ExosRuntime()
  #expect(await runtime.exos()?.state == .unavailable)  // Not started.
  try await runtime.start()
  // The helper finds no router, so nothing is asked.
  #expect(await runtime.exos()?.state == .starting)
  #expect(runtime.guest.count("port 8446") == 0)

  let router = try runtime.guest.router()
  router.answer(.answer(503, #"{"error":{"code":"exos_unavailable"}}"#))
  #expect(await runtime.exos()?.state == .starting)
  router.answer(.answer(404, "{}"))
  let other = await runtime.exos()
  #expect(other?.state == .incompatible)
  #expect(other?.detail?.contains("macus runtime upgrade") == true)
  router.answer(.answer(200, #"{"protocol":"exos-router/2"}"#))
  #expect(await runtime.exos()?.state == .incompatible)
  router.answer(.answer(200, "ready"))
  #expect(await runtime.exos()?.state == .incompatible)
  router.answer(.answer(200, #"{"protocol":"exos-router/1"}"#))
  #expect(await runtime.exos() == ExosStatus(state: .ready, detail: nil))
  // The route needs no assertion, so none is sent.
  #expect(router.readinessRequests.allSatisfy { !$0.lowercased().contains("exos-") })

  // Once it was ready, silence is an outage and no longer a start.
  router.stop()
  let status = await runtime.service.status()
  #expect(status.exos?.state == .unavailable)
  #expect(status.state == .ready && status.lastError == nil)

  // Lifecycle works without exOS, and a new boot starts over.
  #expect(try await runtime.service.restart().exos?.state == .starting)
  #expect(try await runtime.service.stop().state == .stopped)
  #expect(await runtime.exos()?.state == .unavailable)
  await runtime.close()
}

@Test func exosThatNeverAnswersStopsCountingAsStarting() async throws {
  let runtime = try await ExosRuntime(startLimit: .zero)
  try await runtime.start()
  #expect(await runtime.exos()?.state == .unavailable)
  await runtime.close()
}

@Test func silentRouterDelaysStatusOnceAndBriefly() async throws {
  let runtime = try await ExosRuntime(probeTimeout: .milliseconds(500))
  let router = try runtime.guest.router()
  try await runtime.start()
  router.answer(.silent)
  let service = runtime.service
  let asked = ContinuousClock.now
  await withTaskGroup(of: ExosStatus.State?.self) { group in
    for _ in 0..<8 { group.addTask { await service.status().exos?.state } }
    for await state in group { #expect(state == .starting) }
  }
  #expect(asked.duration(to: .now) < .seconds(10))
  #expect(router.readinessRequests.count < 8)
  router.stop()
  await runtime.close()
}

@Test func exosProbeBoundsTheConnectionAttemptToo() async {
  let asked = ContinuousClock.now
  let result = await ExosProbe.run(
    open: {
      try await Task.sleep(for: .seconds(60))
      throw RuntimeError(.io, "not reached")
    }, timeout: .milliseconds(100))
  #expect(result == .silent)
  #expect(asked.duration(to: .now) < .seconds(20))
}

@Test func healthIsRefusedWhenTheGuestStopsWhileTheRouterIsAsked() async throws {
  let runtime = try await ExosRuntime(probeTimeout: .seconds(4))
  let router = try runtime.guest.router()
  try await runtime.start()
  router.answer(.silent)
  let service = runtime.service
  let health = Task { try await service.runtimeHealth() }
  while router.readinessRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
  #expect(try await service.stop().state == .stopped)
  await #expect(throws: RuntimeError.self) { try await health.value }
  router.stop()
  await runtime.close()
}

@Test func runtimeRoutesPublishExosReadinessBesideTodaysFields() async throws {
  let runtime = try await ExosRuntime()
  let router = try runtime.guest.router()
  try await runtime.start()
  let status = try await runtime.json("/runtime/status")
  #expect(status["state"] as? String == "ready")
  #expect(status["incus_socket"] as? String == runtime.state.paths.incusSocket.path)
  #expect((status["exos"] as? [String: Any])?["state"] as? String == "ready")
  #expect(status["exos_socket"] as? String == runtime.state.paths.exosSocket.path)
  // The server passes these on to `/live` and clients as they are, so they name no path.
  for path in ["/runtime/health", "/runtime/progress", "/runtime/capabilities"] {
    #expect(!"\(try await runtime.json(path))".contains(".sock"))
  }
  var events = try await runtime.service.openEvents().makeAsyncIterator()
  let event = try #require(await events.next())
  let line = String(decoding: try JSON.encoder().encode(event), as: UTF8.self)
  #expect(line.contains("incus_access") && !line.contains(".sock") && !line.contains("_socket"))

  router.stop()
  let health = try await runtime.json("/runtime/health")
  #expect(
    health["incus_version"] as? String == "7.0.1" && health["flow_relay_version"] as? Int == 1)
  let exos = try #require(health["exos"] as? [String: Any])
  #expect(exos["state"] as? String == "unavailable")
  #expect(Set(exos.keys) == ["state", "detail"])
  await runtime.close()
}

@Test(arguments: [
  (#""exos":{"relay_version":1,"router":"available","seed":{"state":"absent"}}"#, true),
  (#""exos":{"relay_version":2,"router":"available"}"#, false),
  (#""exos":{"relay_version":"one"}"#, false), (#""exos":7"#, false), (#""kvm":true"#, false),
]) func exosReportNeverFailsGuestHealth(field: String, relays: Bool) throws {
  let body = Data(
    #"{"protocol_version":1,"incus_version":"7.0.1","api_extensions":[],"kvm":true,\#(field)}"#.utf8
  )
  let health = try GuestHealthProbe.decode(body)
  #expect(health.incusVersion == "7.0.1")
  #expect((health.exos?.servesRelay == true) == relays)
}

// MARK: Seed

/// A seed of public values made for one test. Nobody has the private half of either key.
private func madeSeed(extra: String = "") -> (bytes: Data, sha256: String, readerKeyID: String) {
  func encoded(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
  func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }
  func hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  let reader = Data(count: 1152) + random(32) + Data([9]) + Data(count: 31)
  let seed = Data(
    #"{"domain":"macus.internal","gateways":[{"id":"macus","keys":[{"key_id":"k1","public_key":"\#(encoded(random(1952)))"}]}],"host_id":"host-1",\#(extra)"reader":{"alg":"X-Wing","public_key":"\#(encoded(reader))"},"version":1}"#
      .utf8)
  return (seed, hex(seed), hex(reader))
}

@Test func seedReachesTheApplianceOnceAndHealthNamesIt() async throws {
  let runtime = try await ExosRuntime()
  let refused = try await runtime.deliver(madeSeed().bytes)
  #expect(refused.status == 503)  // Not started.
  try await runtime.start()
  #expect(try await runtime.installedSeed() == ["state": "absent"])

  let first = madeSeed()
  let second = madeSeed()
  for (index, seed) in [first, second].enumerated() {
    let installed = [
      "state": "installed", "sha256": seed.sha256, "reader_key_id": seed.readerKeyID,
    ]
    let sent = try await runtime.deliver(seed.bytes)
    #expect(sent.status == 200 && sent.value as? [String: String] == installed)
    #expect(try await runtime.installedSeed() == installed)
    let again = try await runtime.deliver(seed.bytes)
    #expect(again.status == 200 && again.value["state"] as? String == "unchanged")
    #expect(runtime.guest.count("restart") == index + 1)
    #expect(
      try Data(contentsOf: runtime.guest.directory.appendingPathComponent("seed/seed.json"))
        == seed.bytes)
  }
  // Status keeps its two fields, and the daemon keeps no copy.
  let status = try await runtime.json("/runtime/status")
  #expect(Set(try #require(status["exos"] as? [String: Any]).keys) == ["state", "detail"])
  #expect(!"\(status)".contains(second.sha256))
  let files = FileManager.default.enumerator(
    at: runtime.state.paths.directory, includingPropertiesForKeys: nil)
  while let file = files?.nextObject() as? URL {
    guard let data = try? Data(contentsOf: file) else { continue }
    #expect(data.range(of: second.bytes.prefix(200)) == nil, "\(file.lastPathComponent)")
  }
  await runtime.close()
}

@Test func refusedSeedKeepsTheInstalledOneAndIsNotQuoted() async throws {
  let runtime = try await ExosRuntime()
  try await runtime.start()
  let good = madeSeed()
  #expect(try await runtime.deliver(good.bytes).status == 200)
  let installed = try await runtime.installedSeed()
  let withPrivateField = madeSeed(extra: #""private_key":"SECRET","#).bytes
  for seed in [withPrivateField, Data(), Data("SECRET".utf8)] {
    let answer = try await runtime.deliver(seed)
    #expect(answer.status == 400 && !answer.text.contains("SECRET"))
  }
  // One byte too long is not sent to the guest at all.
  let asked = runtime.guest.count("port 8449")
  #expect(try await runtime.deliver(Data(repeating: 32, count: 65_537)).status == 400)
  #expect(runtime.guest.count("port 8449") == asked)
  #expect(try await runtime.installedSeed() == installed)
  #expect(runtime.guest.count("restart") == 1)
  await runtime.close()
}

@Test func healthNamesTheHostOfTheDataDiskAndAnotherHostIsRefused() async throws {
  let runtime = try await ExosRuntime(namesHost: true)
  try await runtime.start()
  let before = try #require(
    try await runtime.json("/runtime/health")["exos_seed"] as? [String: Any])
  // A disk without a host, which is more than no word about it.
  #expect(Set(before.keys) == ["state", "host_id"] && before["host_id"] is NSNull)

  let seed = madeSeed()
  let sent = try await runtime.deliver(seed.bytes)
  #expect(sent.status == 200 && sent.value["host_id"] == nil)
  #expect(try await runtime.installedSeed()?["host_id"] == "host-1")

  let other = Data(
    String(decoding: seed.bytes, as: UTF8.self)
      .replacingOccurrences(of: #""host_id":"host-1""#, with: #""host_id":"host-2""#).utf8)
  let answer = try await runtime.deliver(other)
  #expect(answer.status == 409 && answer.text.contains("another exOS host"))
  #expect(!answer.text.contains("host-1") && !answer.text.contains("host-2"))
  #expect(try await runtime.installedSeed()?["sha256"] == seed.sha256)
  #expect(runtime.guest.count("restart") == 1)
  await runtime.close()
}

@Test(arguments: [
  (#"{"state":"absent"}"#, GuestExosSeed.Host?.none),
  (#"{"state":"absent","host_id":null}"#, .unowned),
  (#"{"state":"absent","host_id":"macus-1"}"#, .id("macus-1")),
  // Not known, and the rest of the report stays readable.
  (#"{"state":"absent","host_id":7}"#, nil),
])
func diskWithoutAHostIsNotAnApplianceThatDoesNotSay(
  report: String, host: GuestExosSeed.Host?
) throws {
  let seed = try JSON.decoder().decode(GuestExosSeed.self, from: Data(report.utf8))
  #expect(seed == GuestExosSeed(state: "absent", host: host))
  let passedOn = try #require(
    try JSONSerialization.jsonObject(with: JSON.encoder().encode(seed)) as? [String: Any])
  switch host {
  case nil: #expect(passedOn["host_id"] == nil)
  case .unowned: #expect(passedOn["host_id"] is NSNull)
  case .id(let id): #expect(passedOn["host_id"] as? String == id)
  }
}

@Test func exosThatDoesNotRestartLeavesTheSeedToBeSentAgain() async throws {
  let runtime = try await ExosRuntime()
  try await runtime.start()
  runtime.guest.setStuck(true)
  let seed = madeSeed()
  let answer = try await runtime.deliver(seed.bytes)
  #expect(answer.status == 503 && answer.text.contains("exOS did not restart"))
  #expect(
    try await runtime.installedSeed() == [
      "state": "pending", "sha256": seed.sha256, "reader_key_id": seed.readerKeyID,
    ])
  #expect(await runtime.service.status().state == .ready)
  runtime.guest.setStuck(false)
  #expect(try await runtime.deliver(seed.bytes).value["state"] as? String == "installed")
  #expect(try await runtime.installedSeed()?["state"] == "installed")
  await runtime.close()
}

@Test(arguments: [Int?.none, 1])
func applianceWithoutTheSeedPortIsNotSentOne(relay: Int?) async throws {
  let runtime = try await ExosRuntime(exos: relay, takesSeed: false)
  try await runtime.start()
  let answer = try await runtime.deliver(madeSeed().bytes)
  #expect(answer.status == 503 && answer.text.contains("macus runtime upgrade"))
  #expect(runtime.guest.count("port 8449") == 0)
  let health = try await runtime.json("/runtime/health")
  #expect(health["exos_seed"] == nil && health["exos"] != nil)
  await runtime.close()
}

// MARK: Agent projects

private let accessPath = "/exos/incus-access"

@Test func signedListReachesTheProgramUnchangedAndOnlyTheServerSeesTheProjects() async throws {
  let runtime = try await ExosRuntime()
  // Any bytes: nothing on the way may read or change them.
  let list = Data("v1.".utf8) + Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
  let refused = try await runtime.deliver(list, to: accessPath)
  #expect(refused.status == 503)  // Not started.
  try await runtime.start()
  let waiting = try await runtime.json(accessPath)
  let start = String(repeating: "ab", count: 16)
  let unset: NSDictionary = ["state": "waiting", "start": start, "projects": [], "skipped": []]
  #expect(waiting as NSDictionary == unset)

  let answer = try await runtime.deliver(list, to: accessPath)
  #expect(answer.status == 200)
  #expect(
    try Data(contentsOf: runtime.guest.directory.appendingPathComponent("list")) == list)
  let expected: NSDictionary = [
    "state": "ready", "start": start, "revision": 12, "generation": 1, "projects": ["agents"],
    "skipped": [["project": "builds", "reason": "unrestricted"]],
    "certificate": [
      "fingerprint": String(repeating: "cd", count: 32), "generation": 1,
      "not_after": 2_113_862_400_000,
    ],
    "corrected": ["at": 1_798_502_400_000, "kind": "projects"],
  ]
  #expect(answer.value as NSDictionary == expected)
  #expect(try await runtime.json(accessPath) as NSDictionary == expected)

  // The daemon keeps no copy.
  let files = FileManager.default.enumerator(
    at: runtime.state.paths.directory, includingPropertiesForKeys: nil)
  while let file = files?.nextObject() as? URL {
    guard let data = try? Data(contentsOf: file) else { continue }
    #expect(data.range(of: list.prefix(200)) == nil, "\(file.lastPathComponent)")
  }
  await runtime.close()
}

/// Everything that the gateway passes on is made of the daemon's own words.
@Test(arguments: [
  ("ready", String?.none, ["state": "ready"]),
  ("refused", "not_valid", ["state": "refused", "reason": "not_valid"]),
  ("refused", "MARK-reason", ["state": "refused", "reason": "other"]),
  ("refused", "mark_reason", ["state": "refused", "reason": "other"]),
  ("mark_state", nil, ["state": "unavailable"]),
])
func publicHealthHasNothingOfTheReportButTwoKnownWords(
  state: String, reason: String?, published: [String: String]
) async throws {
  let runtime = try await ExosRuntime()
  let word = reason.map { #""reason":"\#($0)","# } ?? ""
  try runtime.guest.setReport(
    #"""
    {"state":"\#(state)",\#(word)"start":"MARK-start","revision":7770001,"generation":7770002,
     "certificate":{"fingerprint":"MARK-print","generation":7770003,"not_after":7770004},
     "projects":["MARK-project"],"skipped":[{"project":"MARK-left","reason":"MARK-why"}],
     "corrected":{"at":7770005,"kind":"MARK-kind"},"later":{"MARK-field":"MARK-value"}}
    """#)
  try await runtime.start()
  // The marks did arrive on the Mac.
  let full = try await runtime.json(accessPath)
  #expect(full["projects"] as? [String] == ["MARK-project"] && full["state"] as? String == state)
  #expect((full["certificate"] as? [String: Any])?["fingerprint"] as? String == "MARK-print")
  // Until the helper's next check, health has what it said at the start.
  let guest = try await runtime.service.health()
  #expect(guest.exos?.incusAccess?.start == "MARK-start")

  let health = try await runtime.json("/runtime/health")
  #expect(health["exos_incus_access"] as? [String: String] == published)
  // Public status says nothing about this access.
  let status = "\(try await runtime.json("/runtime/status"))"
  #expect(!status.contains("incus_access") && !status.contains(reason ?? "incus_access"))
  var events = try await runtime.service.openEvents().makeAsyncIterator()
  var texts = [String(decoding: try JSON.encoder().encode(await events.next()), as: UTF8.self)]
  for path in ["health", "status", "capabilities", "progress"] {
    texts.append("\(try await runtime.json("/runtime/\(path)"))")
  }
  for text in texts {
    #expect(!text.isEmpty && !text.lowercased().contains("mark") && !text.contains("777000"))
  }
  await runtime.close()
}

/// The server decides from this report, so it is asked for anew each time.
@Test func reportOnAccessIsNeverAnEarlierOne() async throws {
  let runtime = try await ExosRuntime()
  try runtime.guest.setReport(#"{"state":"ready","projects":["agents"]}"#)
  await #expect(throws: RuntimeError.self) { try await runtime.service.exosIncusAccess() }
  try await runtime.start()
  #expect(try await runtime.service.exosIncusAccess().projects == ["agents"])
  let asked = runtime.guest.count("status")
  try runtime.guest.setReport(#"{"state":"refused","reason":"not_valid","projects":[]}"#)
  let changed = try await runtime.service.exosIncusAccess()
  #expect(changed.state == "refused" && changed.projects == [])
  #expect(runtime.guest.count("status") == asked + 1)
  // A program that gives no report, although the guest has a seed.
  #expect(try await runtime.deliver(madeSeed().bytes).status == 200)
  try runtime.guest.setReport("[]")
  #expect(try await runtime.service.exosIncusAccess() == GuestIncusAccess(state: "unavailable"))
  // One whose report cannot be understood.
  try runtime.guest.setReport(#"{"state":"ready","revision":"three"}"#)
  let unclear = await #expect(throws: RuntimeError.self) {
    try await runtime.service.exosIncusAccess()
  }
  #expect(unclear?.message == "The guest gave no valid answer about exOS and Incus")
  // A guest that does not answer, while the daemon still has its last health.
  runtime.guest.stop()
  let silent = await #expect(throws: RuntimeError.self) {
    try await runtime.service.exosIncusAccess()
  }
  #expect(silent?.code == .unavailable && silent?.message.contains("not ready") == false)
  await runtime.close()
}

@Test func refusedListIsNamedByTheWordOfTheProgramOnly() async throws {
  let runtime = try await ExosRuntime()
  try await runtime.start()
  for (error, shown) in [("wrong_start", true), ("agents_project", false)] {
    try runtime.guest.setRefusal(error)
    let answer = try await runtime.deliver(Data("v1.LIST.b".utf8), to: accessPath)
    #expect(answer.status == 400 && answer.text.contains("exOS refused the list"))
    #expect(answer.text.contains(error) == shown && !answer.text.contains("LIST"))
  }
  #expect(try await runtime.json(accessPath)["state"] as? String == "waiting")
  // One byte too long is not sent to the guest at all, and the longest is.
  let asked = runtime.guest.count("port 8449")
  let longest = Data(repeating: 65, count: 65_536)
  #expect(try await runtime.deliver(longest + Data([65]), to: accessPath).status == 400)
  #expect(runtime.guest.count("port 8449") == asked && runtime.guest.count("list") == 2)
  #expect(try await runtime.deliver(longest, to: accessPath).text.contains("exOS refused"))
  #expect(runtime.guest.count("list") == 3)
  #expect(await runtime.service.status().state == .ready)
  await runtime.close()
}

@Test(arguments: ["absent", "old"])
func applianceWithoutTheProgramIsNotSentAList(access: String) async throws {
  let runtime = try await ExosRuntime(access: access)
  try await runtime.start()
  let answer = try await runtime.deliver(Data("v1.a.b".utf8), to: accessPath)
  #expect(answer.status == 503 && answer.text.contains("macus runtime upgrade"))
  #expect(runtime.guest.count("port 8449") == 0)
  let health = try await runtime.json("/runtime/health")
  #expect(
    health["exos_incus_access"] as? [String: String]
      == (access == "old" ? nil : ["state": "absent"]))
  // For the server this is an answer, and not an error like that of a silent guest.
  #expect(try await runtime.json(accessPath) as? [String: String] == ["state": "absent"])
  // The seed has nothing to do with it.
  #expect(try await runtime.deliver(madeSeed().bytes).status == 200)
  await runtime.close()
}

// MARK: Baseline

private let policyPath = "/exos/policy"
/// Written in a way in which nothing here writes JSON.
private func madeBaseline(_ revision: Int = 1_798_588_800, size: Int = 0) -> Data {
  let text = "{ \"revision\":\(revision),\t\"namespaces\":[\"MARK-project\"]}\n"
  return Data(text.utf8) + Data(repeating: 32, count: max(0, size - text.utf8.count))
}

private func policyAnswer(_ baseline: Data?, report: String = "null") -> String {
  let digest = baseline.map {
    "\"" + SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() + "\""
  }
  return #"{"state":"\#(baseline == nil ? "missing" : "installed")","sha256":\#(digest ?? "null"),"#
    + #""report":\#(report)}"#
}

private func body(_ text: String) -> String {
  text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? ""
}

@Test func baselineAndTheReportOfExosPassUnchangedAndExosKeepsRunning() async throws {
  let runtime = try await ExosRuntime()
  // Not started.
  #expect(try await runtime.deliver(madeBaseline(), to: policyPath).status == 503)
  #expect(try await runtime.get(policyPath).status == 503)
  try await runtime.start()
  func present() async throws -> String {
    let response = try await runtime.get(policyPath)
    #expect(response.status == 200)
    return String(decoding: response.body, as: UTF8.self)
  }
  #expect(try await present() == policyAnswer(nil))

  // Before the seed, with which exOS starts.
  let first = madeBaseline()
  let answer = try await runtime.deliver(first, to: policyPath)
  #expect(answer.status == 200 && body(answer.text) == policyAnswer(first))
  #expect(try await runtime.installedSeed() == ["state": "absent"])
  let file = runtime.guest.directory.appendingPathComponent("policy/baseline.json")
  #expect(try Data(contentsOf: file) == first)
  let seed = madeSeed()
  #expect(try await runtime.deliver(seed.bytes).status == 200)

  // As exOS writes it, with a number and an order that no encoder here would choose.
  let report =
    #"{"target":"mac-1","format":"exos-policy-report/1","highest_revision":1.7985888e9,"document":{"state":"refused"}}"#
  try Data(report.utf8).write(
    to: runtime.guest.directory.appendingPathComponent("policy.json"))
  #expect(try await present() == policyAnswer(first, report: report))
  // The longest one.
  let second = madeBaseline(1_798_675_200, size: 262_144)
  for _ in 0..<2 {
    let answer = try await runtime.deliver(second, to: policyPath)
    #expect(answer.status == 200 && body(answer.text) == policyAnswer(second, report: report))
  }
  #expect(try Data(contentsOf: file) == second)
  #expect(try await present() == policyAnswer(second, report: report))
  // Only for the seed.
  #expect(runtime.guest.count("restart") == 1)

  // The daemon keeps no copy.
  let files = FileManager.default.enumerator(
    at: runtime.state.paths.directory, includingPropertiesForKeys: nil)
  while let file = files?.nextObject() as? URL {
    guard let data = try? Data(contentsOf: file) else { continue }
    #expect(data.range(of: Data("MARK".utf8)) == nil, "\(file.lastPathComponent)")
  }
  await runtime.close()
}

@Test func publicHealthIsTheSameByteForByteWithABaselineAndItsReport() async throws {
  let runtime = try await ExosRuntime()
  try await runtime.start()
  let paths = ["health", "capabilities", "progress", "config"].map { "/runtime/\($0)" }
  func published() async throws -> [Data] {
    var bodies: [Data] = []
    for path in paths { bodies.append(try await runtime.get(path).body) }
    return bodies
  }
  let before = try await published()
  #expect(before.allSatisfy { !$0.isEmpty })
  try Data(#"{"format":"exos-policy-report/1","target":"MARK-host"}"#.utf8).write(
    to: runtime.guest.directory.appendingPathComponent("policy.json"))
  let answer = try await runtime.deliver(madeBaseline(), to: policyPath)
  #expect(answer.status == 200 && answer.text.contains("MARK-host"))
  // Asked anew, so that health is not one from before.
  #expect(try await runtime.service.health().exos != nil)
  #expect(try await published() == before)
  let status = "\(try await runtime.json("/runtime/status"))"
  var events = try await runtime.service.openEvents().makeAsyncIterator()
  let event = String(decoding: try JSON.encoder().encode(await events.next()), as: UTF8.self)
  for text in [status, event] {
    #expect(!text.contains("MARK") && !text.lowercased().contains("policy"))
  }
  await runtime.close()
}

@Test func refusedBaselineKeepsThePresentOneAndIsNotQuoted() async throws {
  let runtime = try await ExosRuntime()
  try await runtime.start()
  let good = madeBaseline()
  #expect(try await runtime.deliver(good, to: policyPath).status == 200)
  for bad in [Data(), Data("MARK".utf8), Data(#"["MARK"]"#.utf8), good + good] {
    let answer = try await runtime.deliver(bad, to: policyPath)
    #expect(answer.status == 400 && answer.text.contains("refused the baseline"))
    #expect(!answer.text.contains("MARK"))
  }
  // One byte too long is not sent to the guest at all.
  let asked = runtime.guest.count("port 8449")
  let long = try await runtime.deliver(madeBaseline(size: 262_145), to: policyPath)
  #expect(long.status == 400 && long.text.contains("262144"))
  #expect(runtime.guest.count("port 8449") == asked)

  // A disk of the guest that takes nothing.
  let directory = runtime.guest.directory.appendingPathComponent("policy").path
  #expect(chmod(directory, 0o500) == 0)
  let full = try await runtime.deliver(madeBaseline(2), to: policyPath)
  #expect(full.status == 503 && full.text.contains("could not store the baseline"))
  #expect(!full.text.contains("MARK") && !full.text.contains("policy/"))
  #expect(chmod(directory, 0o700) == 0)
  let present = try await runtime.get(policyPath)
  #expect(String(decoding: present.body, as: UTF8.self) == policyAnswer(good))
  #expect(await runtime.service.status().state == .ready)
  await runtime.close()
}

/// The appliances from before the baseline: without exOS, without the seed port, with a helper
/// that has no such route, and with an exOS that has no directory for it.
@Test(arguments: [
  (Int?.none, false, "present"), (1, false, "present"), (1, true, "old"), (1, true, "absent"),
])
func applianceThatTakesNoBaselineSaysSoAndGetsNone(
  relay: Int?, takesSeed: Bool, policy: String
) async throws {
  let runtime = try await ExosRuntime(exos: relay, takesSeed: takesSeed, policy: policy)
  try await runtime.start()
  let unsupported = #"{"state":"unsupported","sha256":null,"report":null}"#
  // It is asked first, so the longest one is not sent to a helper that would not read it.
  let answer = try await runtime.deliver(madeBaseline(size: 262_144), to: policyPath)
  #expect(answer.status == 200 && body(answer.text) == unsupported)
  let present = try await runtime.get(policyPath)
  #expect(present.status == 200 && String(decoding: present.body, as: UTF8.self) == unsupported)
  #expect(runtime.guest.count("port 8449") == (takesSeed ? 2 : 0))
  #expect(runtime.guest.count("baseline") == 0)
  let file = runtime.guest.directory.appendingPathComponent("policy/baseline.json")
  #expect(!FileManager.default.fileExists(atPath: file.path))
  await runtime.close()
}

// MARK: Upgrade inventory

private let listedNames = IncusInventory(projects: [
  IncusProjectInventory(
    name: "default", instances: ["db", "web"], volumes: ["container/web", "custom/my/vol"],
    networks: ["incusbr0"], profiles: ["default"]),
  IncusProjectInventory(
    name: "team a", instances: ["job"], volumes: [], networks: [], profiles: ["default"]),
])

@Test func helperAndRelayListTheSameNames() async throws {
  let guest = try await BridgeGuest()
  defer { guest.stop() }
  let driver = FixtureGuestDriver(directory: guest.directory)
  try await driver.start(
    configuration: RuntimeConfiguration(applianceManifestPath: "/private/tmp/m"),
    paths: RuntimePaths(directory: guest.directory))
  func read(helper: Bool) async throws -> IncusInventory {
    try await GuestInventorySource().read(
      IncusInventory.Guest(servesInventory: helper) { try await driver.openStream(port: $0) })
  }
  // No router runs: the names need no exOS.
  #expect(try await read(helper: true) == listedNames)
  #expect(guest.count("port 8448") == 1 && guest.count("port 8443") == 0)
  #expect(try await read(helper: false) == listedNames)
  #expect(guest.count("port 8448") == 1 && guest.count("port 8443") > 0)

  // A failed listing is an error, never a shorter list and never another path.
  guest.setBroken(true)
  let relayed = guest.count("port 8443")
  await #expect(throws: RuntimeError.self) { try await read(helper: true) }
  #expect(guest.count("port 8443") == relayed)
}

@Test(arguments: [
  #"{"schema_version":2,"projects":[]}"#, #"{"schema_version":1}"#,
  #"{"schema_version":1,"projects":[{"name":"default","instances":["web"]}]}"#, "",
]) func malformedHelperInventoryIsRefused(body: String) async throws {
  let (host, guest) = try socketPair()
  try guest.write(httpMessage(headers: [], body: Data(body.utf8)))
  guest.shutdownWrite()
  await #expect(throws: (any Error).self) {
    try await GuestInventory.read(GuestStream(socket: host) {})
  }
}

/// `UpgradeVM` with the vsock ports of a fixture guest.
private actor BridgedUpgradeVM: VirtualMachineDriver {
  let machine = UpgradeVM()
  let ports: FixtureGuestDriver
  init(_ guest: BridgeGuest) { ports = FixtureGuestDriver(directory: guest.directory) }
  func capabilities() async -> HostCapabilities { await machine.capabilities() }
  func start(configuration: RuntimeConfiguration, paths: RuntimePaths) async throws {
    try await machine.start(configuration: configuration, paths: paths)
    try await ports.start(configuration: configuration, paths: paths)
  }
  func requestStop() async throws {
    try await machine.requestStop()
    try await ports.requestStop()
  }
  func forceStop() async throws { try await requestStop() }
  func isRunning() async -> Bool { await machine.isRunning() }
  func openStream(port: UInt32) async throws -> GuestStream {
    try await ports.openStream(port: port)
  }
  func health() async throws -> GuestHealth { try await machine.health() }
}

@Test(arguments: [false, true])
func upgradeReadsNamesFromTheHelperAndEndsExosStreams(previousHasExos: Bool) async throws {
  let fixture = try UpgradeFixture()
  defer { fixture.clean() }
  try fixture.record()
  let guest = try await BridgeGuest()
  defer { guest.stop() }
  let driver = BridgedUpgradeVM(guest)
  // Holds a stream until the other side ends it.
  let router = try guest.router()
  defer { router.stop() }
  router.serve { connection, _ in _ = try? readAll(connection) }
  let exos = GuestExos(relayVersion: FlowRelayProtocol.version, router: "unavailable")
  var previous = upgradeHealth(payload: oldRevision, appliance: "alpine-3.24.2-lts-1")
  if previousHasExos { previous.exos = exos }
  await driver.machine.set(previous)
  let service = try RuntimeService(
    driver: driver, store: StateStore(paths: fixture.paths), stallLimit: .seconds(300),
    catalog: fixture.entry, payloadRevision: fixture.targetPayload, macusPackage: "test",
    volume: TestVolume())
  #expect(try await service.start().state == .ready)
  let id = try await fixture.stage(fixture.plan())
  var next = upgradeHealth(payload: fixture.targetPayload, appliance: fixture.entry.id)
  next.exos = exos
  await driver.machine.setAfterBoot(next)
  let open = previousHasExos ? try await service.openExosStream() : nil

  let result = try await service.upgrade(stagingID: id)
  #expect(result.inventory.compared)
  #expect(result.inventory.current == listedNames)
  #expect(guest.count("port 8448") == (previousHasExos ? 2 : 1))
  // Whether Incus is still busy is asked over its relay either way, until stage 3.
  #expect(guest.count("incus /1.0/operations?all-projects=true&recursion=1") == 1)
  if previousHasExos { #expect(guest.count("port 8443") == 1) }
  // The daemon ended the open exOS stream, as an Incus client's, so it changed nothing meanwhile.
  if let open {
    #expect(throws: (any Error).self) { try open.socket.write(Data([0])) }
    await open.release()
  }
  #expect(result.status.exos?.state == .starting)
}
