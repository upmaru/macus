import Foundation

struct DockerOptions: Sendable {
  var executable: String?
  var context: String?
  var setDefault = false
  var forwardPorts: Bool?

  var name: String { context ?? DockerContextClient.defaultName }
  var isEmpty: Bool { executable == nil && context == nil && !setDefault && forwardPorts == nil }
}

struct DockerEngineStatus: Sendable {
  let state: String
  let minimum: String?
  let maximum: String?
  let outdated: Bool?
  let diagnostic: String?

  init(_ state: String, _ object: [String: Any] = [:]) {
    self.state = state
    minimum = jsonString(object["minimum"])
    maximum = jsonString(object["maximum"])
    outdated = jsonBool(object["outdated"])
    diagnostic = jsonString(object["message"])
  }

  var object: [String: Any] {
    var value: [String: Any] = ["state": state]
    if let minimum { value["minimum"] = minimum }
    if let maximum { value["maximum"] = maximum }
    if let outdated { value["outdated"] = outdated }
    if let diagnostic { value["message"] = diagnostic }
    return value
  }
}

struct DockerForwardingStatus: Sendable {
  struct Listener: Sendable {
    let port: Int
    let status: String
    let reason: String?
    let upstreamFailures: Int?

    init?(_ object: [String: Any]) {
      guard let port = jsonInt(object["port"]), let status = jsonString(object["status"]) else {
        return nil
      }
      self.port = port
      self.status = status
      reason = jsonString(object["reason"])
      upstreamFailures = jsonInt(object["upstream_failures"])
    }

    var object: [String: Any] {
      var value: [String: Any] = ["port": port, "status": status]
      if let reason { value["reason"] = reason }
      if let upstreamFailures { value["upstream_failures"] = upstreamFailures }
      return value
    }
  }

  struct Unsupported: Sendable {
    let port: Int
    let protocolName: String
    let engineAddress: String
    let containerPort: Int
    let containerID: String

    init?(_ object: [String: Any]) {
      guard let port = jsonInt(object["port"]), let protocolName = jsonString(object["protocol"]),
        let engineAddress = jsonString(object["engine_address"]),
        let containerPort = jsonInt(object["container_port"]),
        let containerID = jsonString(object["container_id"])
      else { return nil }
      self.port = port
      self.protocolName = protocolName
      self.engineAddress = engineAddress
      self.containerPort = containerPort
      self.containerID = containerID
    }

    var object: [String: Any] {
      [
        "port": port, "protocol": protocolName, "engine_address": engineAddress,
        "container_port": containerPort, "container_id": containerID,
      ]
    }
  }

  let state: String
  let reason: String?
  let nestedPublications: String?
  let listeners: [Listener]
  let unsupported: [Unsupported]

  init(_ value: Any? = nil, enabled: Bool) {
    let object = value as? [String: Any] ?? [:]
    state = jsonString(object["state"]) ?? (enabled ? "unavailable" : "disabled")
    reason = jsonString(object["reason"])
    nestedPublications = jsonString(object["nested_publications"])
    listeners = (object["listeners"] as? [[String: Any]] ?? []).compactMap(Listener.init)
    unsupported = (object["unsupported"] as? [[String: Any]] ?? []).compactMap(Unsupported.init)
  }

  var object: [String: Any] {
    var value: [String: Any] = [
      "state": state, "listeners": listeners.map(\.object),
      "unsupported": unsupported.map(\.object),
    ]
    if let reason { value["reason"] = reason }
    if let nestedPublications { value["nested_publications"] = nestedPublications }
    return value
  }
}

struct DockerReport: Sendable {
  let enabled: Bool
  let engine: DockerEngineStatus
  let forwarding: DockerForwardingStatus
  let context: String
  let endpoint: String?
  let negotiatedAPI: String?
  let tools: DockerToolchain?
  let warnings: [String]

  var object: [String: Any] {
    var value: [String: Any] = [
      "enabled": enabled, "engine": engine.object, "forwarding": forwarding.object,
      "context": context,
      "context_reachable": negotiatedAPI != nil, "warnings": warnings,
    ]
    if let endpoint { value["endpoint"] = endpoint }
    if let negotiatedAPI { value["negotiated_api"] = negotiatedAPI }
    if let tools {
      value["executable"] = tools.executable
      value["installed"] = tools.installed
      value["versions"] = Dictionary(
        uniqueKeysWithValues: qualifiedVersions.map { name, version, qualified in
          var info: [String: Any] = [
            "available": version.available, "qualified_version": qualified,
          ]
          if let observed = version.version {
            info["version"] = observed
            info["drifted"] = observed != qualified
          }
          return (name, info)
        })
    }
    return value
  }

  var qualifiedVersions: [(String, DockerToolVersion, String)] {
    guard let tools else { return [] }
    return [("CLI", tools.cliVersion, DockerClientTools.qualifiedCLIVersion)]
      + DockerPlugin.allCases.map { plugin in
        (
          plugin.rawValue,
          tools.plugins[plugin] ?? DockerToolVersion(available: false, version: nil),
          plugin.qualifiedVersion
        )
      }
  }
}

func dockerAdministration(
  environment: [String: String], runner: any LocalCommandRunner, gateway: any GatewayTransport,
  overrides: StartupOverrides, deadline: ContinuousClock.Instant? = nil
) -> DockerAdministration {
  let tools = DockerClientTools(
    runner: overrides.runner ?? runner, environment: environment,
    homeDirectory: overrides.homeDirectory ?? FileManager.default.homeDirectoryForCurrentUser,
    deadline: deadline)
  return DockerAdministration(
    contextClient: DockerContextClient(
      tools: tools, enrollment: overrides.dockerEnrollment ?? HTTPSGatewayClient()),
    gateway: overrides.gateway ?? gateway)
}

struct DockerAdministration: Sendable {
  let contextClient: DockerContextClient
  let gateway: any GatewayTransport

  /// Whether the server's store records an enabled Docker engine. Needs the running server.
  /// A server from before the store (`control` false) has no control socket: its preference is
  /// the `server/docker.json` it keeps, read as that server reads it.
  static func enabled(directory: URL, control: Bool = true) async throws -> Bool {
    guard control else { return try legacyEnabled(directory: directory) }
    return try await settings(directory: directory).enabled
  }

  private static func legacyEnabled(directory: URL) throws -> Bool {
    let url = directory.appendingPathComponent("server/docker.json")
    guard let data = try GatewayEndpoint.readPrivate(url) else { return false }
    let record = try jsonObject(data)
    guard jsonInt(record["schema_version"]) == 1, let enabled = jsonBool(record["enabled"]) else {
      throw RuntimeError(.invalidConfiguration, "The Docker engine state record is malformed")
    }
    return enabled
  }

  private static func settings(directory: URL) async throws -> (enabled: Bool, forwards: Bool) {
    guard let record = try await ControlClient(stateDirectory: directory).dockerEngine() else {
      return (false, false)
    }
    guard let enabled = jsonBool(record["enabled"]) else {
      throw RuntimeError(.invalidConfiguration, "The Docker engine state record is malformed")
    }
    guard let forwards = jsonBool(record["forward_ports"] ?? false) else {
      throw RuntimeError(.invalidConfiguration, "The Docker forwarding preference is malformed")
    }
    return (enabled, forwards)
  }

  func setup(_ options: DockerOptions, directory: URL, timeout: Int) async throws
    -> DockerReport
  {
    try await step("Check runtime") {
      try await readyRuntimeStatus(
        directory: directory, timeout: try limit(timeout), gateway: gateway, command: "docker setup"
      )
    }
    let endpoint = try GatewayEndpoint.discover(stateDirectory: directory)
    let response = try await step("Ensure engine") {
      try await request(
        "POST", endpoint: endpoint, timeout: try limit(timeout), forwardPorts: options.forwardPorts)
    }
    let engine = DockerEngineStatus("ready", response)
    let forwarding = DockerForwardingStatus(
      response["forwarding"], enabled: options.forwardPorts == true)
    let tools = try await step("Prepare Docker CLI") {
      try await contextClient.tools.prepare(
        override: options.executable, timeout: try limit(timeout))
    }
    let result = try await step("Configure and verify Docker context") {
      try await contextClient.setup(
        name: options.name, executable: tools.executable, setDefault: options.setDefault,
        endpoint: endpoint, directory: directory, timeout: try limit(timeout))
    }
    return DockerReport(
      enabled: true, engine: engine, forwarding: forwarding, context: result.name,
      endpoint: result.endpoint,
      negotiatedAPI: result.serverVersion, tools: tools,
      warnings: overrideWarnings(name: result.name, expectedAddress: result.endpoint))
  }

  func disableForwarding(directory: URL, timeout: Int) async throws -> DockerForwardingStatus {
    let endpoint = try GatewayEndpoint.discover(stateDirectory: directory)
    let response = try await request(
      "POST", endpoint: endpoint, timeout: timeout, forwardPorts: false)
    let forwarding = DockerForwardingStatus(response["forwarding"], enabled: true)
    guard forwarding.state == "disabled" else {
      throw RuntimeError(.unavailable, "The Macus server did not confirm forwarding is disabled")
    }
    return forwarding
  }

  func status(
    _ options: DockerOptions, directory: URL, timeout: Int, inspectDisabledTools: Bool
  ) async throws -> DockerReport {
    let settings = try await Self.settings(directory: directory)
    var forwarding = DockerForwardingStatus(enabled: settings.forwards)
    if !settings.enabled {
      return DockerReport(
        enabled: false, engine: DockerEngineStatus("not_set_up"), forwarding: forwarding,
        context: options.name,
        endpoint: nil, negotiatedAPI: nil,
        tools: inspectDisabledTools
          ? try? await contextClient.tools.observe(override: options.executable, timeout: timeout)
          : nil,
        warnings: [])
    }

    var expectedAddress: String?
    var engine = DockerEngineStatus("unavailable")
    var warnings: [String] = []
    do {
      let endpoint = try GatewayEndpoint.discover(stateDirectory: directory)
      expectedAddress = try DockerContextClient.address(endpoint.url)
      let response = try await request("GET", endpoint: endpoint, timeout: timeout)
      let object = response["engine"] as? [String: Any] ?? [:]
      engine = DockerEngineStatus(jsonString(object["state"]) ?? "unavailable", object)
      forwarding = DockerForwardingStatus(response["forwarding"], enabled: settings.forwards)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as RuntimeError {
      warnings.append(error.message)
    }

    let tools = try await contextClient.tools.observe(
      override: options.executable, timeout: timeout)
    var selected: String?
    var api: String?
    if let tools {
      do {
        let context = try await contextClient.inspect(
          options.name, executable: tools.executable, timeout: timeout)
        selected = context?.host
        if let selected, let expectedAddress,
          DockerContextClient.normalize(selected) == expectedAddress,
          engine.state == "ready", context?.skipVerification == false
        {
          api = try await contextClient.verify(
            options.name, executable: tools.executable, timeout: timeout)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as RuntimeError {
        warnings.append(error.message)
      }
    } else {
      warnings.append("Docker CLI was not found.")
    }
    warnings += overrideWarnings(name: options.name, expectedAddress: expectedAddress)
    return DockerReport(
      enabled: true, engine: engine, forwarding: forwarding, context: options.name,
      endpoint: selected,
      negotiatedAPI: api, tools: tools, warnings: warnings)
  }

  func limit(_ timeout: Int) throws -> Int { try contextClient.tools.limit(timeout) }

  private func request(
    _ method: String, endpoint: GatewayEndpoint, timeout: Int, forwardPorts: Bool? = nil
  ) async throws -> [String: Any] {
    let body =
      try forwardPorts.map { try JSONSerialization.data(withJSONObject: ["forward_ports": $0]) }
      ?? Data()
    let response = try await gateway.request(
      endpoint, method: method, path: "/docker/engine", body: body, timeout: timeout)
    let object = try jsonObject(response.body)
    if let message = jsonString(object["message"]), !(200...299).contains(response.status) {
      throw RuntimeError(
        responseFailure(status: response.status, body: response.body).code, message)
    }
    _ = try requireGatewaySuccess(response)
    return object
  }

  private func overrideWarnings(name: String, expectedAddress: String?) -> [String] {
    let environment = contextClient.tools.environment
    var warnings: [String] = []
    if let host = environment["DOCKER_HOST"], !host.isEmpty,
      DockerContextClient.normalize(host) != expectedAddress || expectedAddress == nil
    {
      warnings.append(
        "DOCKER_HOST may route unqualified Docker commands away from the Macus context.")
    }
    if let context = environment["DOCKER_CONTEXT"], !context.isEmpty, context != name {
      warnings.append("DOCKER_CONTEXT selects another Docker context.")
    }
    return warnings
  }

  @discardableResult
  private func step<Result>(_ name: String, _ run: () async throws -> Result) async throws -> Result
  {
    do { return try await run() } catch is CancellationError { throw CancellationError() } catch let
      error as RuntimeError
    {
      throw RuntimeError(error.code, "\(name): \(error.message)")
    } catch {
      throw RuntimeError(.io, "\(name): \(error.localizedDescription)")
    }
  }
}

extension HumanPresentation {
  func docker(_ report: DockerReport) {
    heading("\nDocker")
    field("Engine", report.engine.state == "not_set_up" ? "Not set up" : report.engine.state)
    if let outdated = report.engine.outdated {
      field("Engine image", outdated ? "Outdated" : "Current")
    }
    if let minimum = report.engine.minimum, let maximum = report.engine.maximum {
      field("Engine API range", "\(minimum)–\(maximum)")
    }
    if report.enabled {
      field("Context", report.context)
      field("Endpoint", report.endpoint)
      field("Context reachability", report.negotiatedAPI == nil ? "Unavailable" : "Reachable")
      field("Context API", report.negotiatedAPI)
    }
    if let message = report.engine.diagnostic { field("Diagnostic", message) }
    dockerForwarding(report.forwarding)
    for (tool, version, qualified) in report.qualifiedVersions {
      let observed =
        version.version.map { $0 == qualified ? $0 : "\($0) (qualified \(qualified))" }
        ?? (version.available ? "Version unavailable" : "Missing")
      field(tool, observed)
    }
    for message in report.warnings { field("Warning", message) }
  }

  func dockerForwarding(_ status: DockerForwardingStatus) {
    field("Native published ports", status.state.capitalized)
    if status.nestedPublications == "guest_only" {
      field("Nested published ports", "Guest only")
    }
    if let reason = status.reason {
      field("Forwarding diagnostic", reason.replacingOccurrences(of: "_", with: " "))
    }
    for listener in status.listeners {
      var detail = listener.status
      if let reason = listener.reason {
        detail += " (\(reason.replacingOccurrences(of: "_", with: " ")))"
      }
      if let count = listener.upstreamFailures, count > 0 {
        detail += ", upstream failures: \(count)"
      }
      field("127.0.0.1:\(listener.port)", detail)
    }
    for binding in status.unsupported {
      let address =
        binding.engineAddress.contains(":") ? "[\(binding.engineAddress)]" : binding.engineAddress
      field("Unsupported publish", "\(address):\(binding.port)/\(binding.protocolName)")
    }
  }
}
