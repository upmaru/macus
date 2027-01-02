import Foundation

public struct MacusStreams: Sendable {
  public var writeOutput: @Sendable (String) -> Void
  public var writeError: @Sendable (String) -> Void

  public var stdoutIsTTY = false
  public var stderrIsTTY = false
  public var stdinIsTTY = false
  /// One line that the owner types, or nil at the end of the input.
  public var readAnswer: @Sendable () -> String? = { nil }

  public static let standard = MacusStreams(
    writeOutput: { text in
      try? FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
    },
    writeError: { text in
      try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
    },
    stdoutIsTTY: isatty(STDOUT_FILENO) == 1,
    stderrIsTTY: isatty(STDERR_FILENO) == 1,
    stdinIsTTY: isatty(STDIN_FILENO) == 1,
    readAnswer: { readLine() }
  )
}

/// Thin local grammar and request orchestration for the `macus` executable.
///
/// Read-only commands never create state, boot the appliance, install software, or mutate Incus.
/// Workload operations belong to the standard incus client.
public enum MacusCLI {
  public static let defaultRemoteName = "macus"
  public static let readOnlyTimeout = 10
  public static let lifecycleTimeout = 650
  public static let startTimeout = 1_800

  public static func run(
    arguments: [String],
    environment: [String: String] = ProcessInfo.processInfo.environment,
    transport: any LocalHTTPTransport = UnixHTTPClient(),
    gateway: any GatewayTransport = HTTPSGatewayClient(),
    streams: MacusStreams = .standard
  ) async -> Int32 {
    await run(
      arguments: arguments, environment: environment, transport: transport, gateway: gateway,
      streams: streams, overrides: StartupOverrides())
  }

  static func run(
    arguments: [String],
    environment: [String: String] = ProcessInfo.processInfo.environment,
    transport: any LocalHTTPTransport = UnixHTTPClient(),
    gateway: any GatewayTransport = HTTPSGatewayClient(),
    streams: MacusStreams = .standard,
    overrides: StartupOverrides
  ) async -> Int32 {
    let json = requestsJSON(arguments)
    do {
      if arguments.isEmpty || arguments == ["--help"] {
        streams.writeOutput(helpText)
        return 0
      }
      if arguments.first == "serve" {
        try await Daemon.run(arguments: arguments, environment: environment, streams: streams)
        return 0
      }
      if let status = await MCPBridgeCommand.run(
        arguments: arguments, environment: environment, streams: streams)
      {
        return status
      }
      let invocation = try parse(arguments)
      let directory: URL
      if case .capabilities = invocation.command {
        directory = URL(fileURLWithPath: "/")
      } else {
        directory = try stateDirectory(flag: invocation.stateDirectory, environment: environment)
      }
      let timeout = invocation.timeout ?? defaultTimeout(invocation.command)
      try await execute(
        invocation.command, directory: directory, timeout: timeout, json: invocation.json,
        environment: environment, transport: transport, gateway: gateway,
        runner: ProcessCommandRunner(), streams: streams, overrides: overrides)
      return 0
    } catch let error as UsageError {
      emit(
        RuntimeError(.invalidRequest, error.message), json: json, streams: streams,
        environment: environment)
      return 2
    } catch let error as StartupInterrupted {
      emitInterrupted(
        error, json: json, streams: streams, environment: environment,
        commands: recoveryCommands(arguments: arguments, environment: environment))
      return 130
    } catch is ReportedDiagnosis {
      return 1
    } catch is GatewayAccessLog.FollowInterrupted {
      return 130
    } catch let error as RuntimeError {
      emit(
        error, json: json, streams: streams, environment: environment,
        commands: recoveryCommands(arguments: arguments, environment: environment))
      return arguments.first == "serve" && error.code == .invalidRequest ? 2 : 1
    } catch {
      emit(
        RuntimeError(.io, error.localizedDescription), json: json, streams: streams,
        environment: environment)
      return 1
    }
  }

  /// Resolves the flag, Macus environment, legacy environment, then the existing default.
  /// This does not create, chmod or stat the directory.
  public static func stateDirectory(flag: String?, environment: [String: String]) throws -> URL {
    if let flag {
      guard isAbsolute(flag) else {
        throw RuntimeError(.invalidRequest, "--state-dir requires an absolute path")
      }
      return URL(fileURLWithPath: flag, isDirectory: true)
    }
    let key = environment["MACUS_STATE_DIR"] != nil ? "MACUS_STATE_DIR" : "TIM_STATE_DIR"
    if let env = environment[key] {
      guard isAbsolute(env) else {
        throw RuntimeError(.invalidConfiguration, "\(key) must be an absolute path")
      }
      return URL(fileURLWithPath: env, isDirectory: true)
    }
    return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(
      ".tama/incus-mac", isDirectory: true)
  }

  public static var helpText: String {
    """
    macus — native macOS Incus host

    Usage: macus [--state-dir ABSOLUTE_PATH] [--json] [--timeout SECONDS] <command>

    Startup:
      services remove [--stale]
        Stop the runtime and remove this installation’s jobs, keeping data and credentials.
        Use --stale only for a moved app whose registered executables are missing.
      start [--remote NAME] [--set-default] [--incus ABSOLUTE_PATH] [--progress auto|plain|none]
        Prepare the appliance, wait for readiness and connect the Incus client.
      start --without-client [--progress auto|plain|none]
        Start the runtime and gateway without local client setup or Homebrew.
        Run macus client setup later to configure an Incus remote.
      start --plan [--without-client] [--incus ABSOLUTE_PATH]
        Show the download, resources and stages of a start. Changes nothing.
      start --progress json [--progress-file ABSOLUTE_PATH]
        Write progress as JSON lines for another program, on stderr or into a private file.

    Inspection:
      services inspect  Identify the registered installation without changing services.
      runtime status    Observe the outer runtime.
      doctor            Diagnose live runtime, host and guest health.
      capabilities      Report host support; add --json for machine output.

    Lifecycle:
      runtime start     Boot an existing appliance.
      runtime stop [--force]
      runtime restart
      serve [--state-dir ABSOLUTE_PATH]    Own the daemon in this terminal.

    Appliance upgrade:
      runtime upgrade [--dry-run] [--progress auto|plain|none]
        Replace the appliance root with the one this macus installs, keeping the data disk.
      runtime upgrade --rollback [ID] [--discard-data-since-upgrade]
        Restore the latest or named backup and leave the runtime stopped.
      runtime backups                 List backups, their size and whether each can be restored.
      runtime backups prune ID [--confirm]
        Remove one backup; without --confirm, show what it would break and remove nothing.

    Client:
      client setup [--remote NAME] [--set-default] [--incus ABSOLUTE_PATH]

    Docker:
      docker setup [--docker-cli ABSOLUTE_PATH] [--docker-context NAME] [--docker-set-default]
                   [--forward-ports | --no-forward-ports]
      docker status [--docker-cli ABSOLUTE_PATH] [--docker-context NAME]
      docker compose enroll [PREFIX]
        Print the new native project name for docker compose -p NAME.
      start --docker accepts the Docker CLI and context flags after registering the Incus client.

    Agents:
      mcp --token-file ABSOLUTE_PATH
        Serve MCP over stdio for an agent, using this state's gateway and the token in the file.
      mcp client add NAME [--allow-changes] [--expires-in DURATION]
        Issue a token for an agent into STATE/clients/NAME.token and print how to connect it.
        The agent can only look, unless --allow-changes lets it create, change and stop
        instances and run commands in them. Adding a client again replaces its token and its
        access. It expires after 90 days by default.
      mcp client list                 List agents, their access and their expiry.
      mcp client remove NAME          Revoke an agent's token and delete its file.

    Server administration (owner-local; never starts services or touches VM disks):
      server config show              Show the gateway listener configuration.
      server config set [--bind-address IP] [--port PORT] [--advertised-url URL]
                        [--certificate-file ABSOLUTE_PATH --key-file ABSOLUTE_PATH]
                        [--transport ssl|teals]
        Change STATE/server/gateway.json; the server reads it when it next starts.
        --transport ssl serves Incus only, for an operator key teals refuses (default teals).
      server config reset             Return to loopback 127.0.0.1:8443 defaults.
      server token issue --principal NAME --scope SCOPE [--scope SCOPE ...]
                         [--expires-in DURATION] --output ABSOLUTE_PATH
        Issue a scoped bearer token into a new 0600 file. The token is never printed.
      server token list               List tokens without secrets or verifiers.
      server token revoke ID          Refuse a token from the server's next request.
      server trust token issue --name NAME --address HOST:PORT [--address HOST:PORT ...]
                         --server-certificate ABSOLUTE_PATH [--expires-in DURATION]
                         --output ABSOLUTE_PATH
        Issue a single-use enrollment token for `incus remote add` into a new 0600 file.
        It expires after 1 hour by default and at most 30 days. It is never printed.
      server trust token issue --name NAME --client-fingerprint SHA256
                         [--expires-in DURATION] --output ABSOLUTE_PATH
        Issue the token for one client certificate only: 64 lowercase hex characters. The
        address and server certificate come from this state's published endpoint.
      server trust token list         List enrollment tokens and their redemption.
      server trust token revoke ID    Refuse an unredeemed enrollment token.
      server logs [--lines N] [--follow] [--json]
        Print recent gateway access records from STATE/logs/gateway-access.log, newest last
        (50 by default, N from 1 to 100000). --follow keeps printing across rotation until
        interrupted; --json prints the stored lines unchanged. Works while the server is stopped.

    Common examples:
      macus start
      macus runtime status
      macus doctor --json
      macus capabilities --json
      macus --state-dir /tmp/macus-demo start --progress plain
      macus client setup --remote macus
      macus server config set --bind-address 192.168.1.20 \\
        --advertised-url https://macus.example.net:8443 \\
        --certificate-file ~/certs/macus.pem --key-file ~/certs/macus.key
      macus server token issue --principal laptop --scope incus.read --output ~/macus.token
      macus server trust token issue --name laptop --address macus.example.net:8443 \\
        --server-certificate ~/gateway.crt --output ~/laptop.trust-token
      macus server logs --lines 200

    Options:
      --json            Machine results on stdout, errors on stderr.
      --progress auto|plain|none    Start and upgrade progress on stderr.
      --progress-file ABSOLUTE_PATH    With start --progress json, write progress here.
      --state-dir ABSOLUTE_PATH    Select existing or isolated state.
      --timeout SECONDS           Set a bounded deadline.
      --lines N                   Records server logs prints (1...100000, default 50).
      --follow                    Keep printing new server logs records until interrupted.

    start is the high-level first-use command. It prepares the pinned appliance,
    activates the per-user runtime and server jobs when needed, creates an absent
    runtime, waits for live Incus readiness, and registers the standard incus client.
    It does not install Homebrew or require sudo. serve, runtime, doctor and client setup remain
    explicit lower-level commands and do not download an appliance or activate a service,
    except runtime upgrade.

    runtime upgrade activates the runtime and server jobs as start does, without booting,
    so it also works after start refused an incompatible appliance. It prints the upgrade
    class, what is copied and that every workload restarts before it stops anything, then
    downloads the installed appliance into STATE/upgrade-ID and lets the runtime service
    swap it in. --dry-run prints the plan and downloads, stages and stops nothing. Every
    upgrade and rollback keeps the replaced state as a backup in STATE/backups; nothing
    removes backups but runtime backups prune --confirm. A rollback that restores a data
    disk copy discards what was written since that copy and needs
    --discard-data-since-upgrade. Neither runs a package manager or changes this package.

    The outer runtime is the Apple VZ appliance. runtime commands and doctor use
    the Macus server's pinned HTTPS endpoint and never install software or boot implicitly.
    Workload operations belong to the standard incus client. client setup registers
    that client with the server's HTTPS endpoint and enrolls its certificate. The default
    remote name is \(defaultRemoteName). Existing remotes are never changed, and
    --set-default is required to change the selected default.
    If incus is not on PATH, setup installs the official Homebrew formula incus
    when Homebrew is already installed. It does not install Homebrew.

    serve runs the foreground daemon; capabilities reports host support without booting.
    Serve flags follow serve. Other commands accept global flags around the command.
    State directory: --state-dir, then MACUS_STATE_DIR, then legacy TIM_STATE_DIR,
    then ~/.tama/incus-mac. The existing default preserves appliance data.
    Selecting a state directory does not create it. Invalid flags fail before
    networking or installation. Timeout is \(readOnlyTimeout) seconds for read-only
    requests and \(lifecycleTimeout) seconds for runtime start, stop, restart, upgrade
    --dry-run, upgrade --rollback, backups prune and client setup (1...3600). runtime
    upgrade defaults to \(startTimeout) seconds. macus start defaults to \(startTimeout) seconds, still within
    1...3600, and uses one deadline across download, boot, the expected kernel restart and
    client setup. A restart or Homebrew install may need a larger value.
    Bearer scopes: incus.read, incus.write, incus.exec, incus.delete, runtime.read,
    runtime.write and runtime.delete, plus incus.native.read, incus.native.write,
    incus.native.delete and incus.native.admin for the native client operations, which no
    other scope implies and which are granted only when named. DURATION is a
    count with s, m, h or d (1 minute to 3650 days); without it a token does not expire.
    Tokens live in the server store as SHA-256 verifiers, changed through the running
    server's owner-only control socket. macus start
    prepares the local CLI's own runtime token once in STATE/server/local-cli.token;
    revoke its macus-local-cli record to rotate it at the next start. The gateway never
    binds 0.0.0.0 or ::, and a non-loopback --bind-address needs --advertised-url and a
    certificate naming that host.
    --progress, on start and runtime upgrade (including --dry-run and --rollback), auto
    animates only on an interactive terminal; plain and JSON avoid cursor escapes.
    --progress none suppresses progress. Exit status is 0 on success, 1 on
    operational failure, 2 on invalid arguments and 130 when start or server logs --follow
    is interrupted.

    """
  }
}

private struct ReportedDiagnosis: Error {}

private struct UsageError: Error {
  let message: String
}

private enum Command {
  case capabilities
  case runtimeStatus
  case runtimeStart
  case runtimeStop(force: Bool)
  case servicesInspect
  case servicesRemove(stale: Bool)
  case runtimeRestart
  case runtimeUpgrade(RuntimeUpgradeAction, progress: ProgressSelection)
  case runtimeBackups
  case runtimeBackupsPrune(id: String, confirm: Bool)
  case doctor
  case clientSetup(remote: String, setDefault: Bool, incus: String?)
  case dockerSetup(DockerOptions)
  case dockerStatus(DockerOptions)
  case dockerComposeEnroll(prefix: String?)
  case start(
    remote: String, setDefault: Bool, incus: String?, withoutClient: Bool,
    progress: ProgressSelection, progressFile: String?,
    docker: Bool, dockerOptions: DockerOptions)
  case startPlan(incus: String?, withoutClient: Bool)
  case serverConfigShow
  case serverConfigSet(GatewayConfigurationChange)
  case serverConfigReset
  case serverTokenIssue(principal: String, scopes: [String], expiresIn: Int?, output: String)
  case serverTokenList
  case serverTokenRevoke(id: String)
  case serverTrustTokenIssue(
    name: String, client: TrustTokenClient, expiresIn: Int, output: String)
  case serverTrustTokenList
  case serverTrustTokenRevoke(id: String)
  case serverLogs(lines: Int, follow: Bool)
  case mcpClient(MCPClientCommand)
  case exosReaderKeyReplace(confirmed: Bool, losingContent: Bool)
  case exosCertificateReplace(confirmed: Bool)
}

private struct Invocation {
  var stateDirectory: String?
  var json: Bool
  var timeout: Int?
  var command: Command
}

private func requestsJSON(_ arguments: [String]) -> Bool {
  var index = 0
  while index < arguments.count {
    let token = arguments[index]
    if token == "--json" { return true }
    if token == "--timeout" || token == "--state-dir" || token == "--remote"
      || token == "--incus" || token == "--progress" || token == "--progress-file"
      || token == "--principal"
      || token == "--scope" || token == "--expires-in" || token == "--output"
      || token == "--name" || token == "--address" || token == "--server-certificate"
      || token == "--client-fingerprint"
      || token == "--bind-address" || token == "--port" || token == "--advertised-url"
      || token == "--certificate-file" || token == "--key-file" || token == "--lines"
      || token == "--transport" || token == "--docker-cli" || token == "--docker-context"
    {
      index += 2
      continue
    }
    index += 1
  }
  return false
}

private func isAbsolute(_ path: String) -> Bool {
  path.hasPrefix("/") && !path.utf8.contains(0) && !path.contains("\n") && !path.contains("\r")
}

private func validComposeName(_ name: String, maxBytes: Int) -> Bool {
  func letterOrDigit(_ byte: UInt8) -> Bool {
    (97...122).contains(byte) || (48...57).contains(byte)
  }
  let bytes = name.utf8
  guard bytes.count <= maxBytes, let first = bytes.first, letterOrDigit(first) else {
    return false
  }
  return bytes.dropFirst().allSatisfy { letterOrDigit($0) || $0 == 45 || $0 == 95 }
}

private func defaultTimeout(_ command: Command) -> Int {
  switch command {
  case .runtimeStart, .runtimeStop, .runtimeRestart, .servicesRemove, .clientSetup, .dockerSetup,
    .runtimeBackupsPrune, .dockerComposeEnroll:
    MacusCLI.lifecycleTimeout
  case .runtimeUpgrade(.upgrade(dryRun: false), _), .start: MacusCLI.startTimeout
  case .runtimeUpgrade: MacusCLI.lifecycleTimeout
  case .runtimeBackups, .servicesInspect: MacusCLI.readOnlyTimeout
  case .capabilities, .runtimeStatus, .doctor, .dockerStatus, .serverConfigShow, .serverConfigSet,
    .serverConfigReset, .serverTokenIssue, .serverTokenList, .serverTokenRevoke,
    .serverTrustTokenIssue, .serverTrustTokenList, .serverTrustTokenRevoke, .serverLogs,
    .mcpClient, .exosReaderKeyReplace, .exosCertificateReplace, .startPlan:
    MacusCLI.readOnlyTimeout
  }
}

private func parse(_ arguments: [String]) throws -> Invocation {
  var index = 0
  var json = false
  var timeout: Int?
  var stateDirectory: String?
  var force = false
  var dryRun = false
  var rollback = false
  var rollbackID: String?
  var discardData = false
  var confirm = false
  var setDefault = false
  var remote: String?
  var incusOverride: String?
  var stale = false
  var withoutClient = false
  var startDocker = false
  var docker = DockerOptions()
  var progress: String?
  var progressFile: String?
  var plan = false
  var principal: String?
  var scopes: [String] = []
  var expiresIn: Int?
  var output: String?
  var name: String?
  var addresses: [String] = []
  var serverCertificate: String?
  var clientFingerprint: String?
  var gateway = GatewayConfigurationChange()
  var lines: Int?
  var follow = false
  var allowChanges = false
  var loseSealedContent = false
  var none = false
  var positionals: [String] = []
  func value(for flag: String) throws -> String {
    guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") else {
      throw UsageError(message: "\(flag) requires a value")
    }
    index += 1
    return arguments[index]
  }
  while index < arguments.count {
    let token = arguments[index]
    switch token {
    case "--json":
      guard !json else { throw UsageError(message: "Duplicate --json") }
      json = true
    case "--timeout":
      guard timeout == nil else { throw UsageError(message: "Duplicate --timeout") }
      let raw = try value(for: "--timeout")
      guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let parsed = Int(raw),
        (1...3600).contains(parsed)
      else { throw UsageError(message: "--timeout must be an integer from 1 to 3600") }
      timeout = parsed
    case "--state-dir":
      guard stateDirectory == nil else { throw UsageError(message: "Duplicate --state-dir") }
      let raw = try value(for: "--state-dir")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--state-dir requires an absolute path")
      }
      stateDirectory = raw
    case "--force":
      guard !force else { throw UsageError(message: "Duplicate --force") }
      force = true
    case "--dry-run":
      guard !dryRun else { throw UsageError(message: "Duplicate --dry-run") }
      dryRun = true
    case "--rollback":
      guard !rollback else { throw UsageError(message: "Duplicate --rollback") }
      rollback = true
      // An optional backup ID; without one the latest restorable backup is restored.
      if index + 1 < arguments.count, UpgradeID.isValid(arguments[index + 1]) {
        index += 1
        rollbackID = arguments[index]
      }
    case "--discard-data-since-upgrade":
      guard !discardData else {
        throw UsageError(message: "Duplicate --discard-data-since-upgrade")
      }
      discardData = true
    case "--confirm":
      guard !confirm else { throw UsageError(message: "Duplicate --confirm") }
      confirm = true
    case "--stale":
      guard !stale else { throw UsageError(message: "Duplicate --stale") }
      stale = true
    case "--without-client":
      guard !withoutClient else { throw UsageError(message: "Duplicate --without-client") }
      withoutClient = true
    case "--set-default":
      guard !setDefault else { throw UsageError(message: "Duplicate --set-default") }
      setDefault = true
    case "--remote":
      guard remote == nil else { throw UsageError(message: "Duplicate --remote") }
      let raw = try value(for: "--remote")
      try validateRemoteName(raw)
      remote = raw
    case "--incus":
      guard incusOverride == nil else { throw UsageError(message: "Duplicate --incus") }
      let raw = try value(for: "--incus")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--incus requires an absolute path")
      }
      incusOverride = raw
    case "--docker":
      guard !startDocker else { throw UsageError(message: "Duplicate --docker") }
      startDocker = true
    case "--docker-cli":
      guard docker.executable == nil else { throw UsageError(message: "Duplicate --docker-cli") }
      let path = try value(for: "--docker-cli")
      guard isAbsolute(path) else {
        throw UsageError(message: "--docker-cli requires an absolute path")
      }
      docker.executable = path
    case "--docker-context":
      guard docker.context == nil else { throw UsageError(message: "Duplicate --docker-context") }
      let context = try value(for: "--docker-context")
      do { try DockerContextClient.validateName(context) } catch let error as RuntimeError {
        throw UsageError(message: error.message)
      }
      docker.context = context
    case "--docker-set-default":
      guard !docker.setDefault else { throw UsageError(message: "Duplicate --docker-set-default") }
      docker.setDefault = true
    case "--forward-ports", "--no-forward-ports":
      guard docker.forwardPorts == nil else {
        throw UsageError(message: "Specify at most one of --forward-ports and --no-forward-ports")
      }
      docker.forwardPorts = token == "--forward-ports"
    case "--progress":
      guard progress == nil else { throw UsageError(message: "Duplicate --progress") }
      let raw = try value(for: "--progress")
      guard ProgressSelection(rawValue: raw) != nil else {
        throw UsageError(message: "--progress must be auto, plain, none or json")
      }
      progress = raw
    case "--progress-file":
      guard progressFile == nil else { throw UsageError(message: "Duplicate --progress-file") }
      let raw = try value(for: "--progress-file")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--progress-file requires an absolute path")
      }
      progressFile = raw
    case "--plan":
      guard !plan else { throw UsageError(message: "Duplicate --plan") }
      plan = true
    case "--principal":
      guard principal == nil else { throw UsageError(message: "Duplicate --principal") }
      principal = try value(for: "--principal")
    case "--scope":
      scopes.append(try value(for: "--scope"))
    case "--expires-in":
      guard expiresIn == nil else { throw UsageError(message: "Duplicate --expires-in") }
      guard let parsed = ServerAdministration.expiry(try value(for: "--expires-in")) else {
        throw UsageError(
          message: "--expires-in must be a count with s, m, h or d, from 1 minute to 3650 days")
      }
      expiresIn = parsed
    case "--output":
      guard output == nil else { throw UsageError(message: "Duplicate --output") }
      let raw = try value(for: "--output")
      guard isAbsolute(raw) else { throw UsageError(message: "--output requires an absolute path") }
      output = raw
    case "--name":
      guard name == nil else { throw UsageError(message: "Duplicate --name") }
      name = try value(for: "--name")
    case "--address":
      addresses.append(try value(for: "--address"))
    case "--server-certificate":
      guard serverCertificate == nil else {
        throw UsageError(message: "Duplicate --server-certificate")
      }
      let raw = try value(for: "--server-certificate")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--server-certificate requires an absolute path")
      }
      serverCertificate = raw
    case "--client-fingerprint":
      guard clientFingerprint == nil else {
        throw UsageError(message: "Duplicate --client-fingerprint")
      }
      let raw = try value(for: "--client-fingerprint")
      guard GatewayDocument.isHex64(raw) else {
        throw UsageError(
          message:
            "--client-fingerprint must be a certificate's SHA-256 as 64 lowercase hexadecimal characters"
        )
      }
      clientFingerprint = raw
    case "--bind-address":
      guard gateway.bindAddress == nil else {
        throw UsageError(message: "Duplicate --bind-address")
      }
      gateway.bindAddress = try value(for: "--bind-address")
    case "--port":
      guard gateway.port == nil else { throw UsageError(message: "Duplicate --port") }
      let raw = try value(for: "--port")
      guard raw.utf8.count <= 5, raw.utf8.allSatisfy({ (48...57).contains($0) }),
        let parsed = Int(raw), (1...65_535).contains(parsed)
      else { throw UsageError(message: "--port must be an integer from 1 to 65535") }
      gateway.port = parsed
    case "--advertised-url":
      guard gateway.advertisedURL == nil else {
        throw UsageError(message: "Duplicate --advertised-url")
      }
      gateway.advertisedURL = try value(for: "--advertised-url")
    case "--certificate-file":
      guard gateway.certificateFile == nil else {
        throw UsageError(message: "Duplicate --certificate-file")
      }
      let raw = try value(for: "--certificate-file")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--certificate-file requires an absolute path")
      }
      gateway.certificateFile = raw
    case "--key-file":
      guard gateway.keyFile == nil else { throw UsageError(message: "Duplicate --key-file") }
      let raw = try value(for: "--key-file")
      guard isAbsolute(raw) else {
        throw UsageError(message: "--key-file requires an absolute path")
      }
      gateway.keyFile = raw
    case "--transport":
      guard gateway.transport == nil else { throw UsageError(message: "Duplicate --transport") }
      let raw = try value(for: "--transport")
      guard GatewayConfiguration.transports.contains(raw) else {
        throw UsageError(message: "--transport must be ssl or teals")
      }
      gateway.transport = raw
    case "--lines":
      guard lines == nil else { throw UsageError(message: "Duplicate --lines") }
      let raw = try value(for: "--lines")
      guard raw.utf8.count <= 6, raw.utf8.allSatisfy({ (48...57).contains($0) }),
        let parsed = Int(raw), (1...GatewayAccessLog.maxLines).contains(parsed)
      else {
        throw UsageError(
          message: "--lines must be an integer from 1 to \(GatewayAccessLog.maxLines)")
      }
      lines = parsed
    case "--follow":
      guard !follow else { throw UsageError(message: "Duplicate --follow") }
      follow = true
    case "--allow-changes":
      guard !allowChanges else { throw UsageError(message: "Duplicate --allow-changes") }
      allowChanges = true
    case "--lose-sealed-content":
      guard !loseSealedContent else {
        throw UsageError(message: "Duplicate --lose-sealed-content")
      }
      loseSealedContent = true
    case "--none":
      guard !none else { throw UsageError(message: "Duplicate --none") }
      none = true
    default:
      if token.hasPrefix("-") { throw UsageError(message: "Unknown flag \(token)") }
      positionals.append(token)
    }
    index += 1
  }
  let command: Command
  if positionals == ["capabilities"] {
    guard stateDirectory == nil, timeout == nil else {
      throw UsageError(message: "capabilities accepts only --json")
    }
    command = .capabilities
  } else if positionals == ["runtime", "status"] {
    command = .runtimeStatus
  } else if positionals == ["services", "inspect"] {
    command = .servicesInspect
  } else if positionals == ["services", "remove"] {
    command = .servicesRemove(stale: stale)
  } else if positionals == ["runtime", "start"] {
    command = .runtimeStart
  } else if positionals == ["runtime", "stop"] {
    command = .runtimeStop(force: force)
  } else if positionals == ["runtime", "restart"] {
    command = .runtimeRestart
  } else if positionals == ["runtime", "upgrade"] {
    if rollback {
      guard !dryRun else { throw UsageError(message: "--dry-run is not valid with --rollback") }
      command = .runtimeUpgrade(
        .rollback(id: rollbackID, discardData: discardData),
        progress: ProgressSelection(rawValue: progress ?? "auto") ?? .auto)
    } else {
      command = .runtimeUpgrade(
        .upgrade(dryRun: dryRun), progress: ProgressSelection(rawValue: progress ?? "auto") ?? .auto
      )
    }
  } else if positionals == ["runtime", "backups"] {
    command = .runtimeBackups
  } else if positionals.count == 4, positionals.prefix(3) == ["runtime", "backups", "prune"] {
    guard UpgradeID.isValid(positionals[3]) else {
      throw UsageError(
        message: "runtime backups prune needs a backup ID from macus runtime backups")
    }
    command = .runtimeBackupsPrune(id: positionals[3], confirm: confirm)
  } else if positionals == ["doctor"] {
    command = .doctor
  } else if positionals == ["client", "setup"] {
    command = .clientSetup(
      remote: remote ?? MacusCLI.defaultRemoteName, setDefault: setDefault, incus: incusOverride)
  } else if positionals == ["docker", "setup"] {
    command = .dockerSetup(docker)
  } else if positionals == ["docker", "status"] {
    command = .dockerStatus(docker)
  } else if positionals.prefix(3) == ["docker", "compose", "enroll"] {
    guard positionals.count <= 4 else {
      throw UsageError(message: "docker compose enroll accepts at most one project prefix")
    }
    let prefix = positionals.dropFirst(3).first
    if let prefix, !validComposeName(prefix, maxBytes: 32) {
      throw UsageError(
        message:
          "Compose project prefix must contain 1 to 32 lowercase letters, digits, underscores or hyphens and start with a letter or digit"
      )
    }
    command = .dockerComposeEnroll(prefix: prefix)
  } else if positionals == ["start"], plan {
    guard progress == nil, progressFile == nil, !startDocker, docker.isEmpty else {
      throw UsageError(message: "--plan cannot be combined with progress or Docker setup flags")
    }
    command = .startPlan(incus: incusOverride, withoutClient: withoutClient)
  } else if positionals == ["start"] {
    command = .start(
      remote: remote ?? MacusCLI.defaultRemoteName, setDefault: setDefault, incus: incusOverride,
      withoutClient: withoutClient,
      progress: ProgressSelection(rawValue: progress ?? "auto") ?? .auto,
      progressFile: progressFile,
      docker: startDocker, dockerOptions: docker)
  } else if positionals == ["server", "config", "show"] {
    command = .serverConfigShow
  } else if positionals == ["server", "config", "set"] {
    guard !gateway.isEmpty else {
      throw UsageError(
        message:
          "server config set requires --bind-address, --port, --advertised-url, --transport or --certificate-file with --key-file"
      )
    }
    guard (gateway.certificateFile == nil) == (gateway.keyFile == nil) else {
      throw UsageError(message: "--certificate-file and --key-file are given together")
    }
    command = .serverConfigSet(gateway)
  } else if positionals == ["server", "config", "reset"] {
    command = .serverConfigReset
  } else if positionals == ["server", "token", "issue"] {
    guard let principal else {
      throw UsageError(message: "server token issue requires --principal")
    }
    guard let output else {
      throw UsageError(
        message: "server token issue requires --output, a new private file for the token")
    }
    guard !scopes.isEmpty else {
      throw UsageError(message: "server token issue requires at least one --scope")
    }
    command = .serverTokenIssue(
      principal: principal, scopes: scopes, expiresIn: expiresIn, output: output)
  } else if positionals == ["server", "token", "list"] {
    command = .serverTokenList
  } else if positionals.count == 4, positionals.prefix(3) == ["server", "token", "revoke"] {
    command = .serverTokenRevoke(id: positionals[3])
  } else if positionals == ["server", "trust", "token", "issue"] {
    guard let name else {
      throw UsageError(message: "server trust token issue requires --name")
    }
    let client: TrustTokenClient
    if let clientFingerprint {
      guard addresses.isEmpty, serverCertificate == nil else {
        throw UsageError(
          message:
            "--client-fingerprint cannot be combined with --address or --server-certificate; the published endpoint supplies both"
        )
      }
      client = .certificate(fingerprint: clientFingerprint)
    } else {
      guard !addresses.isEmpty else {
        throw UsageError(
          message: "server trust token issue requires --address, a HOST:PORT the client can reach")
      }
      guard let serverCertificate else {
        throw UsageError(
          message: "server trust token issue requires --server-certificate, the gateway certificate"
        )
      }
      client = .any(addresses: addresses, serverCertificate: serverCertificate)
    }
    guard let output else {
      throw UsageError(
        message: "server trust token issue requires --output, a new private file for the token")
    }
    command = .serverTrustTokenIssue(
      name: name, client: client, expiresIn: expiresIn ?? TrustTokenStore.defaultLifetime,
      output: output)
  } else if positionals == ["server", "trust", "token", "list"] {
    command = .serverTrustTokenList
  } else if positionals.count == 5, positionals.prefix(4) == ["server", "trust", "token", "revoke"]
  {
    command = .serverTrustTokenRevoke(id: positionals[4])
  } else if positionals == ["server", "logs"] {
    command = .serverLogs(lines: lines ?? GatewayAccessLog.defaultLines, follow: follow)
  } else if positionals == ["mcp", "client", "list"] {
    command = .mcpClient(.list)
  } else if positionals.count == 4, positionals.prefix(2) == ["mcp", "client"],
    ["add", "remove"].contains(positionals[2])
  {
    let name = positionals[3]
    guard MCPClients.isName(name) else {
      throw UsageError(
        message:
          "A client name is 1 to 63 lowercase letters, digits, underscores or hyphens, starting with a letter or digit"
      )
    }
    command = .mcpClient(
      positionals[2] == "remove"
        ? .remove(name: name)
        : .add(name: name, allowChanges: allowChanges, expiresIn: expiresIn))
  } else if positionals.prefix(3) == ["mcp", "client", "projects"] {
    // Not in the help yet: it has no effect before agents use exOS.
    let names = Array(positionals.dropFirst(3))
    guard names.isEmpty || !none else {
      throw UsageError(
        message: "--none closes every project that you made for agents, so name none with it")
    }
    command = .mcpClient(.projects(names.isEmpty && !none ? nil : names))
  } else if positionals.prefix(3) == ["mcp", "client", "images"] {
    // Not in the help yet: it has no effect before agents use exOS.
    guard let images = AgentImages(arguments: Array(positionals.dropFirst(3))) else {
      throw UsageError(
        message:
          "Use mcp client images, or mcp client images with add NAME, update [NAME] or remove NAME")
    }
    command = .mcpClient(.images(images, confirmed: confirm))
  } else if positionals.prefix(2) == ["mcp", "project"] {
    // Not in the help yet either.
    guard positionals.count == 4, positionals[2] == "close" else {
      throw UsageError(message: "Use mcp project close PROJECT")
    }
    guard MCPClients.isProjectName(positionals[3]) else {
      throw UsageError(
        message:
          "A project name is 1 to 255 letters, digits, dots, underscores or hyphens, not starting with a dot or hyphen"
      )
    }
    guard !json else {
      throw UsageError(message: "mcp project close has no --json form yet")
    }
    command = .mcpClient(.closeProject(name: positionals[3]))
  } else if positionals.prefix(3) == ["mcp", "client", "route"], positionals.count <= 4 {
    // Not in the help yet either: agents cannot use exOS before all that it needs is built.
    let route = positionals.dropFirst(3).first.map(AgentRoute.init)
    if case .some(nil) = route {
      throw UsageError(message: "mcp client route takes exos or direct, or nothing to show it")
    }
    command = .mcpClient(.route(route ?? nil, confirmed: confirm))
  } else if positionals == ["exos", "reader-key", "replace"] {
    // Not in the help yet: no release has exOS.
    command = .exosReaderKeyReplace(confirmed: confirm, losingContent: loseSealedContent)
  } else if positionals == ["exos", "incus-certificate", "replace"] {
    // Not in the help yet: no release lets exOS use Incus.
    command = .exosCertificateReplace(confirmed: confirm)
  } else if positionals.prefix(2) == ["mcp", "client"] {
    throw UsageError(message: "Use mcp client add NAME, mcp client list or mcp client remove NAME")
  } else if positionals == ["list"] || positionals.first == "show" {
    throw UsageError(
      message:
        "Unknown command. Workload operations belong to the standard incus client. Run macus --help"
    )
  } else {
    throw UsageError(
      message:
        "Unknown command. Workload operations belong to the standard incus client. Run macus --help"
    )
  }
  if force, case .runtimeStop = command {
  } else if force {
    throw UsageError(message: "--force is only valid with runtime stop")
  }
  if dryRun || rollback, case .runtimeUpgrade = command {
  } else if dryRun || rollback {
    throw UsageError(message: "--dry-run and --rollback are only valid with runtime upgrade")
  }
  if discardData, case .runtimeUpgrade(.rollback, _) = command {
  } else if discardData {
    throw UsageError(
      message: "--discard-data-since-upgrade is only valid with runtime upgrade --rollback")
  }
  if confirm, case .runtimeBackupsPrune = command {
  } else if confirm, case .mcpClient(.route(.some, _)) = command {
  } else if confirm, case .mcpClient(.images(let images, _)) = command, images.allowsMore {
  } else if confirm, case .exosReaderKeyReplace = command {
  } else if confirm, case .exosCertificateReplace = command {
  } else if confirm {
    throw UsageError(message: "--confirm is only valid with runtime backups prune")
  }
  if loseSealedContent, positionals != ["exos", "reader-key", "replace"] {
    throw UsageError(
      message: "--lose-sealed-content is only valid with exos reader-key replace")
  }
  if stale, positionals != ["services", "remove"] {
    throw UsageError(message: "--stale is only valid with services remove")
  }
  if plan, positionals != ["start"] {
    throw UsageError(message: "--plan is only valid with start")
  }
  if progress == ProgressSelection.json.rawValue, positionals != ["start"] {
    throw UsageError(message: "--progress json is only valid with start")
  }
  if progressFile != nil, positionals != ["start"] || progress != ProgressSelection.json.rawValue {
    throw UsageError(message: "--progress-file is only valid with start --progress json")
  }
  if withoutClient {
    guard positionals == ["start"] else {
      throw UsageError(message: "--without-client is only valid with start")
    }
    guard remote == nil, !setDefault, incusOverride == nil, !startDocker, docker.isEmpty else {
      throw UsageError(
        message:
          "--without-client cannot be combined with --remote, --set-default, --incus or Docker setup flags"
      )
    }
  }
  if remote != nil || setDefault || incusOverride != nil {
    switch command {
    case .clientSetup, .start, .startPlan: break
    default:
      throw UsageError(
        message: "--remote, --set-default and --incus are only valid with start and client setup")
    }
  }
  if let forwardPorts = docker.forwardPorts {
    guard case .dockerSetup = command else {
      throw UsageError(message: "Forwarding flags are only valid with docker setup")
    }
    if !forwardPorts && docker.setDefault {
      throw UsageError(message: "--no-forward-ports cannot change the default Docker context")
    }
  }
  if startDocker || !docker.isEmpty {
    switch command {
    case .start: break
    case .dockerSetup where !startDocker: break
    case .dockerStatus where !startDocker && !docker.setDefault: break
    default:
      throw UsageError(
        message: "Docker setup flags are only valid with start, docker setup, or docker status")
    }
  }
  if progress != nil {
    switch command {
    case .start, .runtimeUpgrade: break
    default: throw UsageError(message: "--progress is only valid with start and runtime upgrade")
    }
  }
  if principal != nil || !scopes.isEmpty {
    if case .serverTokenIssue = command {
    } else {
      throw UsageError(message: "--principal and --scope are only valid with server token issue")
    }
  }
  if name != nil || !addresses.isEmpty || serverCertificate != nil || clientFingerprint != nil {
    if case .serverTrustTokenIssue = command {
    } else {
      throw UsageError(
        message:
          "--name, --address, --server-certificate and --client-fingerprint are only valid with server trust token issue"
      )
    }
  }
  if !gateway.isEmpty {
    if case .serverConfigSet = command {
    } else {
      throw UsageError(
        message:
          "--bind-address, --port, --advertised-url, --certificate-file, --key-file and --transport are only valid with server config set"
      )
    }
  }
  if lines != nil || follow {
    if case .serverLogs = command {
    } else {
      throw UsageError(message: "--lines and --follow are only valid with server logs")
    }
  }
  if allowChanges {
    guard case .mcpClient(.add) = command else {
      throw UsageError(message: "--allow-changes is only valid with mcp client add")
    }
  }
  if none {
    guard case .mcpClient(.projects) = command else {
      throw UsageError(message: "--none is only valid with mcp client projects")
    }
  }
  if expiresIn != nil || output != nil {
    switch command {
    case .serverTokenIssue, .serverTrustTokenIssue: break
    case .mcpClient(.add) where output == nil: break
    default:
      throw UsageError(
        message:
          "--output is only valid with server token issue and server trust token issue, and --expires-in also with mcp client add"
      )
    }
  }
  switch command {
  case .serverConfigShow, .serverConfigSet, .serverConfigReset, .serverTokenIssue,
    .serverTokenList, .serverTokenRevoke, .serverTrustTokenIssue, .serverTrustTokenList,
    .serverTrustTokenRevoke, .serverLogs:
    // Local administration has no request deadline to bound.
    guard timeout == nil else {
      throw UsageError(message: "server commands do not accept --timeout")
    }
  case .mcpClient:
    guard timeout == nil else {
      throw UsageError(message: "mcp client and mcp project commands do not accept --timeout")
    }
  case .exosReaderKeyReplace:
    guard timeout == nil else {
      throw UsageError(message: "exos reader-key replace does not accept --timeout")
    }
  case .exosCertificateReplace:
    guard timeout == nil else {
      throw UsageError(message: "exos incus-certificate replace does not accept --timeout")
    }
  default: break
  }
  return Invocation(
    stateDirectory: stateDirectory, json: json, timeout: timeout, command: command)
}

private func execute(
  _ command: Command, directory: URL, timeout: Int, json: Bool, environment: [String: String],
  transport: any LocalHTTPTransport, gateway: any GatewayTransport,
  runner: any LocalCommandRunner, streams: MacusStreams, overrides: StartupOverrides
) async throws {
  let presentation = HumanPresentation(streams: streams, environment: environment)
  switch command {
  case .exosReaderKeyReplace(let confirmed, let losingContent):
    try await ExosReaderKey.replace(
      confirmed: confirmed, losingContent: losingContent, directory: directory, json: json,
      streams: streams, presentation: presentation)
  case .exosCertificateReplace(let confirmed):
    try await ExosCertificate.replace(
      confirmed: confirmed, directory: directory, json: json, streams: streams,
      presentation: presentation)
  case .capabilities:
    let capabilities: HostCapabilities
    if let detect = overrides.capabilities {
      capabilities = await detect()
    } else {
      capabilities = await MainActor.run { CapabilityDetector.detect() }
    }
    let data = try JSON.encoder().encode(capabilities)
    if json {
      streams.writeOutput(String(decoding: data, as: UTF8.self) + "\n")
    } else {
      presentation.capabilities(try jsonObject(data))
    }
  case .runtimeStatus:
    let response = try await gatewayRequest(
      "GET", "/runtime/status", directory: directory, timeout: timeout, transport: gateway)
    let identity = try await ExosIdentityView.read(directory: directory, timeout: timeout)
    let access = try await ExosAccessView.read(directory: directory, timeout: timeout)
    let baseline = try await ExosBaselineView.read(directory: directory, timeout: timeout)
    if json {
      let object = access.added(to: identity.added(to: try jsonObject(response.body)))
      streams.writeOutput(try jsonText(baseline.added(to: object)))
    } else {
      presentation.runtime(
        try jsonObject(response.body), directory: directory,
        exosIdentity: identity.lines(everything: false),
        exosAccess: access.lines(everything: false) + baseline.lines(everything: false))
    }
  case .runtimeStart:
    let response = try await gatewayRequest(
      "POST", "/runtime/start", directory: directory, timeout: timeout, transport: gateway)
    if json {
      streams.writeOutput(try jsonText(jsonObject(response.body)))
    } else {
      presentation.runtime(try jsonObject(response.body), directory: directory)
    }
  case .servicesInspect, .servicesRemove:
    let launchctl = try FixtureSeam.path(
      FixtureSeam.launchctlVariable, environment: environment, stateDirectory: directory,
      kind: .executable)
    let dependencies = startupDependencies(
      environment: environment, transport: transport, gateway: gateway, runner: runner,
      overrides: overrides, launchctl: launchctl, downloader: nil, catalog: nil,
      sink: CollectingProgressSink())
    let budget = StartupBudget(seconds: timeout, now: dependencies.now())
    if case .servicesRemove(let stale) = command {
      let removed = try await ServiceRemoval(
        directory: directory, dependencies: dependencies, stale: stale, budget: budget
      ).run()
      if json {
        streams.writeOutput(try jsonText(["removed": removed, "state_directory": directory.path]))
      } else {
        streams.writeOutput(
          removed
            ? "Removed Macus services. Runtime data kept.\n" : "No Macus services registered.\n"
        )
      }
      return
    }
    let owner = try await ServiceRemoval(
      directory: directory, dependencies: dependencies, stale: false, budget: budget
    ).installation()
    if json {
      var result = ["installation": owner.kind, "state_directory": directory.path]
      result["executable"] = owner.executable
      streams.writeOutput(try jsonText(result))
    } else if let executable = owner.executable {
      streams.writeOutput("Registered installation (\(owner.kind)) — \(terminalSafe(executable))\n")
    } else {
      streams.writeOutput("No Macus services registered.\n")
    }
  case .runtimeStop(let force):
    // The public API asks for an explicit confirmation of a forced stop.
    let body: [String: Any] = force ? ["force": true, "confirm": "force-stop"] : ["force": false]
    let response = try await gatewayRequest(
      "POST", "/runtime/stop", try jsonData(body), directory: directory, timeout: timeout,
      transport: gateway)
    if json {
      streams.writeOutput(try jsonText(jsonObject(response.body)))
    } else {
      presentation.runtime(try jsonObject(response.body), directory: directory)
    }
  case .runtimeRestart:
    let response = try await gatewayRequest(
      "POST", "/runtime/restart", directory: directory, timeout: timeout, transport: gateway)
    if json {
      streams.writeOutput(try jsonText(jsonObject(response.body)))
    } else {
      presentation.runtime(try jsonObject(response.body), directory: directory)
    }
  case .runtimeUpgrade(let action, let progress):
    try await runRuntimeUpgrade(
      action, progress: progress, directory: directory, timeout: timeout, json: json,
      environment: environment,
      transport: transport, gateway: gateway, runner: runner, streams: streams,
      overrides: overrides)
  case .runtimeBackups:
    try await listBackups(
      directory: directory, timeout: timeout, json: json, gateway: gateway, streams: streams,
      presentation: presentation)
  case .runtimeBackupsPrune(let id, let confirm):
    try await pruneBackup(
      id: id, confirm: confirm, directory: directory, timeout: timeout, json: json,
      gateway: gateway, streams: streams, presentation: presentation)
  case .clientSetup(let remote, let setDefault, let incus):
    let result = try await IncusClientService(
      runner: overrides.runner ?? runner, streams: streams, environment: environment
    ).setup(
      remote: remote, setDefault: setDefault, incusOverride: incus, directory: directory,
      timeout: timeout, gateway: gateway)
    let object = clientResultObject(result)
    if json { streams.writeOutput(try jsonText(object)) } else { presentation.client(result) }
  case .dockerSetup(let options):
    let docker = dockerAdministration(
      environment: environment, runner: runner, gateway: gateway, overrides: overrides)
    if options.forwardPorts == false {
      let forwarding = try await docker.disableForwarding(directory: directory, timeout: timeout)
      if json {
        streams.writeOutput(try jsonText(["forwarding": forwarding.object]))
      } else {
        presentation.dockerForwarding(forwarding)
      }
    } else {
      let report = try await docker.setup(options, directory: directory, timeout: timeout)
      if json {
        streams.writeOutput(try jsonText(report.object))
      } else {
        presentation.docker(report)
      }
    }
  case .dockerStatus(let options):
    let report = try await dockerAdministration(
      environment: environment, runner: runner, gateway: gateway, overrides: overrides
    ).status(options, directory: directory, timeout: timeout, inspectDisabledTools: true)
    if json {
      streams.writeOutput(try jsonText(report.object))
    } else {
      presentation.docker(report)
    }
  case .dockerComposeEnroll(let prefix):
    let body = try jsonData(prefix.map { ["prefix": $0] } ?? [:])
    let response = try await gatewayRequest(
      "POST", "/runtime/docker/compose/enroll", body, directory: directory, timeout: timeout,
      transport: overrides.gateway ?? gateway)
    guard let project = jsonString(try jsonObject(response.body)["project"]),
      validComposeName(project, maxBytes: 63)
    else {
      throw RuntimeError(.io, "The Macus server returned an invalid Compose project name")
    }
    streams.writeOutput(json ? try jsonText(["project": project]) : project + "\n")
  case .doctor:
    try await doctor(
      directory: directory, timeout: timeout, json: json, gateway: gateway, streams: streams,
      presentation: presentation,
      docker: dockerAdministration(
        environment: environment, runner: runner, gateway: gateway, overrides: overrides))
  case .start(
    let remote, let setDefault, let incus, let withoutClient, let progress, let progressFile,
    let docker, let dockerOptions):
    try await runStart(
      directory: directory, remote: remote, setDefault: setDefault, incusOverride: incus,
      withoutClient: withoutClient, docker: docker, dockerOptions: dockerOptions,
      progress: progress, progressFile: progressFile.map { URL(fileURLWithPath: $0) },
      timeout: timeout,
      json: json,
      environment: environment, transport: transport, gateway: gateway, runner: runner,
      streams: streams, overrides: overrides)
  case .startPlan(let incus, let withoutClient):
    try await planStart(
      directory: directory, incusOverride: incus, withoutClient: withoutClient, json: json,
      environment: environment, runner: runner, streams: streams, overrides: overrides)
  case .serverConfigShow:
    try ServerAdministration.showConfiguration(
      directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverConfigSet(let change):
    try ServerAdministration.setConfiguration(
      change, directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverConfigReset:
    try ServerAdministration.resetConfiguration(
      directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverTokenIssue(let principal, let scopes, let expiresIn, let output):
    try await ServerAdministration.issue(
      principal: principal, scopes: scopes, expiresIn: expiresIn, output: output,
      directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverTokenList:
    try await ServerAdministration.list(
      directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverTokenRevoke(let id):
    try await ServerAdministration.revoke(
      id: id, directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverTrustTokenIssue(let name, let client, let expiresIn, let output):
    try await ServerAdministration.issueTrustToken(
      name: name, client: client, expiresIn: expiresIn, output: output, directory: directory,
      json: json, streams: streams, presentation: presentation)
  case .serverTrustTokenList:
    try await ServerAdministration.listTrustTokens(
      directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverTrustTokenRevoke(let id):
    try await ServerAdministration.revokeTrustToken(
      id: id, directory: directory, json: json, streams: streams, presentation: presentation)
  case .serverLogs(let lines, let follow):
    try await ServerAdministration.logs(
      lines: lines, follow: follow, json: json, directory: directory, streams: streams,
      installSignals: overrides.installSignals)
  case .mcpClient(let command):
    try await command.run(
      directory: directory, json: json, streams: streams, presentation: presentation)
  }
}

private func clientResultObject(_ result: IncusSetupResult) -> [String: Any] {
  [
    "address": result.address,
    "connected": result.connected,
    "default": result.isDefault,
    "incus": result.executable,
    "installed": result.installed,
    "remote": result.remote,
  ]
}

private func validateRemoteName(_ name: String) throws {
  guard let first = name.utf8.first, (1...63).contains(name.utf8.count),
    isASCIIAlphanumeric(first),
    name.utf8.dropFirst().allSatisfy({ isRemoteByte($0) }),
    name != ".", name != ".."
  else { throw UsageError(message: "--remote must be a single name without path characters") }
}

private func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
  (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
}

private func isRemoteByte(_ byte: UInt8) -> Bool {
  isASCIIAlphanumeric(byte) || byte == 45 || byte == 46 || byte == 95
}

private func doctor(
  directory: URL, timeout: Int, json: Bool, gateway: any GatewayTransport,
  streams: MacusStreams,
  presentation: HumanPresentation, docker: DockerAdministration
) async throws {
  let statusResponse = try await gatewayRequest(
    "GET", "/runtime/status", directory: directory, timeout: timeout, transport: gateway)
  let status = try jsonObject(statusResponse.body)
  var capabilities: [String: Any]?
  var health: [String: Any]?
  var observations: [String: String] = [:]
  do {
    let response = try await gatewayRequest(
      "GET", "/runtime/capabilities", directory: directory, timeout: timeout, transport: gateway)
    capabilities = try jsonObject(response.body)
  } catch {
    observations["host"] = (error as? RuntimeError)?.message ?? error.localizedDescription
  }
  do {
    let response = try await gatewayRequest(
      "GET", "/runtime/health", directory: directory, timeout: timeout, transport: gateway)
    health = try jsonObject(response.body)
  } catch {
    observations["guest"] = (error as? RuntimeError)?.message ?? error.localizedDescription
  }
  var dockerReport: DockerReport?
  do {
    dockerReport = try await docker.status(
      DockerOptions(), directory: directory, timeout: timeout, inspectDisabledTools: false)
  } catch is CancellationError {
    throw CancellationError()
  } catch {
    observations["docker"] = (error as? RuntimeError)?.message ?? error.localizedDescription
  }
  let identity = try await ExosIdentityView.read(directory: directory, timeout: timeout)
  let access = try await ExosAccessView.read(directory: directory, timeout: timeout)
  let baseline = try await ExosBaselineView.read(directory: directory, timeout: timeout)
  let report: [String: Any] = [
    "capabilities": capabilities ?? NSNull(),
    "health": health ?? NSNull(),
    "status": status,
    "docker": dockerReport?.object ?? [
      "state": "unavailable", "message": observations["docker"] ?? "",
    ],
  ]
  if json {
    let object = access.added(to: identity.added(to: report))
    streams.writeOutput(try jsonText(baseline.added(to: object)))
  } else {
    presentation.doctor(
      status: status, capabilities: capabilities, health: health,
      directory: directory, exosIdentity: identity.lines(everything: true),
      exosAccess: access.lines(everything: true) + baseline.lines(everything: true),
      error: readinessError(status: status, capabilities: capabilities, health: health),
      observations: observations)
    if let dockerReport { presentation.docker(dockerReport) }
    if let problem = observations["docker"] {
      presentation.heading("\nDocker")
      presentation.field("Diagnostic", problem)
    }
  }
  if let error = readinessError(status: status, capabilities: capabilities, health: health) {
    if !json { throw ReportedDiagnosis() }
    throw error
  }
}

private func readinessError(
  status: [String: Any], capabilities: [String: Any]?, health: [String: Any]?
) -> RuntimeError? {
  let state = jsonString(status["state"]) ?? "unknown"
  if jsonInt(status["api_version"]) != 1 {
    return RuntimeError(
      .invalidConfiguration,
      "Incompatible runtime API version. This macus client supports API version 1.")
  }
  if state != "ready" {
    return RuntimeError(
      .unavailable,
      "Runtime is \(state) and not ready. macus doctor does not start or repair the VM; run macus runtime start to boot it."
    )
  }
  if jsonBool(capabilities?["supported"]) != true {
    return RuntimeError(
      .unavailable,
      "Host virtualization is not supported. macus doctor does not change host configuration."
    )
  }
  if jsonInt(health?["protocol_version"]) != 1 {
    return RuntimeError(
      .unavailable,
      "Guest health protocol is unavailable or incompatible. macus doctor does not repair the guest."
    )
  }
  return nil
}

func responseFailure(status: Int, body: Data) -> RuntimeError {
  if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
    let error = object["error"] as? [String: Any], let code = jsonString(error["code"]),
    let message = jsonString(error["message"]), let parsed = RuntimeError.Code(rawValue: code)
  {
    return RuntimeError(parsed, message)
  }
  let incus = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])
    .flatMap { jsonString($0["error"]) }
  let message = incus ?? "Local API request failed with HTTP \(status)"
  return RuntimeError(code(for: status), message)
}

private func code(for status: Int) -> RuntimeError.Code {
  switch status {
  case 400: .invalidRequest
  case 404: .notFound
  case 409: .conflict
  case 408, 504: .timeout
  case 503: .unavailable
  default: .io
  }
}

func emitInterrupted(
  _ error: StartupInterrupted, json: Bool, streams: MacusStreams,
  environment: [String: String] = [:], commands: [String] = []
) {
  if json,
    let text = try? jsonText(["error": ["code": "interrupted", "message": error.message]])
  {
    streams.writeError(text)
    return
  }
  HumanPresentation(streams: streams, environment: environment, error: true).failure(
    error.message, code: "interrupted", commands: commands)
}

private func emit(
  _ error: RuntimeError, json: Bool, streams: MacusStreams,
  environment: [String: String], commands: [String] = []
) {
  if json,
    let text = try? jsonText(["error": ["code": error.code.rawValue, "message": error.message]])
  {
    streams.writeError(text)
    return
  }
  HumanPresentation(streams: streams, environment: environment, error: true).failure(
    error.message, code: error.code.rawValue,
    commands: error.code == .invalidRequest ? ["macus --help"] : commands)
}

private func recoveryCommands(arguments: [String], environment: [String: String]) -> [String] {
  guard let invocation = try? parse(arguments),
    let directory = try? MacusCLI.stateDirectory(
      flag: invocation.stateDirectory, environment: environment)
  else { return [] }
  if case .start = invocation.command {
    return [
      shellCommand(["macus", "--state-dir", directory.path, "runtime", "status"]),
      shellCommand(["macus", "--state-dir", directory.path, "runtime", "stop"]),
    ]
  }
  return []
}

func terminalSafe(_ value: String) -> String {
  var output = ""
  for scalar in value.unicodeScalars {
    if scalar.properties.generalCategory == .control || scalar.value == 127
      || (0x2028...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    {
      output += String(format: "\\u{%04X}", scalar.value)
    } else {
      output.unicodeScalars.append(scalar)
    }
  }
  return output
}

func jsonObject(_ data: Data) throws -> [String: Any] {
  do {
    let value = try JSONSerialization.jsonObject(with: data)
    guard let object = value as? [String: Any] else {
      throw RuntimeError(.io, "Malformed JSON object")
    }
    return object
  } catch let error as RuntimeError {
    throw error
  } catch {
    throw RuntimeError(.io, "Malformed JSON response")
  }
}

private func jsonData(_ object: [String: Any]) throws -> Data {
  do { return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) } catch {
    throw RuntimeError(.io, "Cannot encode JSON request")
  }
}

func jsonText(_ value: Any) throws -> String {
  let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  guard var text = String(data: data, encoding: .utf8) else {
    throw RuntimeError(.io, "Cannot encode JSON output")
  }
  if !text.hasSuffix("\n") { text.append("\n") }
  return text
}

func jsonString(_ value: Any?) -> String? { value as? String }

func jsonInt(_ value: Any?) -> Int? {
  guard let number = value as? NSNumber, !isJSONBool(number) else { return nil }
  return number.intValue
}

func jsonBool(_ value: Any?) -> Bool? {
  guard let number = value as? NSNumber, isJSONBool(number) else { return nil }
  return number.boolValue
}

private func isJSONBool(_ number: NSNumber) -> Bool {
  CFGetTypeID(number) == CFBooleanGetTypeID()
}
