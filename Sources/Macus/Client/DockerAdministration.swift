import Foundation

struct DockerOptions: Sendable {
  var executable: String?
  var context: String?
  var setDefault = false

  var name: String { context ?? DockerContextClient.defaultName }
  var isEmpty: Bool { executable == nil && context == nil && !setDefault }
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

struct DockerReport: Sendable {
  let enabled: Bool
  let engine: DockerEngineStatus
  let context: String
  let endpoint: String?
  let negotiatedAPI: String?
  let tools: DockerToolchain?
  let warnings: [String]

  var object: [String: Any] {
    var value: [String: Any] = [
      "enabled": enabled, "engine": engine.object, "context": context,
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

  static func enabled(directory: URL) throws -> Bool {
    let url = directory.appendingPathComponent("server/docker.json")
    guard let data = try GatewayEndpoint.readPrivate(url) else { return false }
    let record = try jsonObject(data)
    guard jsonInt(record["schema_version"]) == 1, let enabled = jsonBool(record["enabled"]) else {
      throw RuntimeError(.invalidConfiguration, "The Docker engine state record is malformed")
    }
    return enabled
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
    let engine = try await step("Ensure engine") {
      let object = try await request("POST", endpoint: endpoint, timeout: try limit(timeout))
      return DockerEngineStatus("ready", object)
    }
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
      enabled: true, engine: engine, context: result.name, endpoint: result.endpoint,
      negotiatedAPI: result.serverVersion, tools: tools,
      warnings: overrideWarnings(name: result.name, expectedAddress: result.endpoint))
  }

  func status(
    _ options: DockerOptions, directory: URL, timeout: Int, inspectDisabledTools: Bool
  ) async throws -> DockerReport {
    let enabled = try Self.enabled(directory: directory)
    if !enabled {
      return DockerReport(
        enabled: false, engine: DockerEngineStatus("not_set_up"), context: options.name,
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
      enabled: true, engine: engine, context: options.name, endpoint: selected,
      negotiatedAPI: api, tools: tools, warnings: warnings)
  }

  func limit(_ timeout: Int) throws -> Int { try contextClient.tools.limit(timeout) }

  private func request(_ method: String, endpoint: GatewayEndpoint, timeout: Int) async throws
    -> [String: Any]
  {
    let response = try await gateway.request(
      endpoint, method: method, path: "/docker/engine", body: Data(), timeout: timeout)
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
    for (tool, version, qualified) in report.qualifiedVersions {
      let observed =
        version.version.map { $0 == qualified ? $0 : "\($0) (qualified \(qualified))" }
        ?? (version.available ? "Version unavailable" : "Missing")
      field(tool, observed)
    }
    for message in report.warnings { field("Warning", message) }
  }
}
