import Foundation
import Testing

@testable import Macus

struct DockerClientToolTests {
  @Test func foundCLIAndPluginsDoNotInvokeHomebrew() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }
    try fixture.publishCLI()
    try fixture.installFixturePlugin(.compose, in: fixture.configuration)
    try fixture.installFixturePlugin(.buildx, in: fixture.configuration)

    let toolchain = try await fixture.tools.prepare(override: nil, timeout: 5)

    #expect(toolchain.executable == fixture.docker.path)
    #expect(!toolchain.installed)
    #expect(toolchain.cliVersion.version == "29.10.0")
    #expect(toolchain.plugins[.compose]?.version == "5.8.0")
    #expect(toolchain.plugins[.buildx]?.version == "0.39.1")
    #expect(try fixture.brewCommands().isEmpty)
  }

  @Test func missingCLIAndPluginsInstallOfficialFormulae() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }

    let toolchain = try await fixture.tools.prepare(override: nil, timeout: 5)

    #expect(toolchain.executable == fixture.prefix.appendingPathComponent("bin/docker").path)
    #expect(toolchain.installed)
    #expect(toolchain.plugins[.compose]?.available == true)
    #expect(toolchain.plugins[.buildx]?.available == true)
    let commands = try fixture.brewCommands()
    #expect(
      commands.filter { $0.hasPrefix("install ") } == [
        "install docker no-auto-update=1",
        "install docker-compose no-auto-update=1",
        "install docker-buildx no-auto-update=1",
      ])
    for plugin in DockerPlugin.allCases {
      let destination = fixture.configuration.appendingPathComponent(
        "cli-plugins/\(plugin.formula)")
      let target = try FileManager.default.destinationOfSymbolicLink(atPath: destination.path)
      #expect(
        target
          == fixture.prefix.appendingPathComponent("lib/docker/cli-plugins/\(plugin.formula)").path)
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: fixture.configuration.appendingPathComponent("config.json").path))
  }

  @Test func diagnosticsReadInstalledHomebrewDockerOutsidePATH() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }
    let binary = fixture.prefix.appendingPathComponent("bin/docker")
    try FileManager.default.createDirectory(
      at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.template, to: binary)

    let observed = try await fixture.tools.observe(override: nil, timeout: 5)

    #expect(observed?.executable == binary.path)
    #expect(observed?.cliVersion.version == "29.10.0")
    #expect(try fixture.brewCommands() == ["--prefix docker"])
    #expect(!FileManager.default.fileExists(atPath: fixture.configuration.path))
  }

  @Test func missingCLIWithoutHomebrewIsReported() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }
    var tools = fixture.tools
    tools = DockerClientTools(
      runner: tools.runner,
      environment: tools.environment.merging(["PATH": "/usr/bin:/bin"]) { _, new in new },
      homeDirectory: tools.homeDirectory)

    do {
      _ = try await tools.prepare(override: nil, timeout: 5)
      Issue.record("Expected a missing Docker CLI error")
    } catch let error as RuntimeError {
      #expect(error.code == .unavailable)
      #expect(error.message.contains("--docker-cli"))
    }
    #expect(try fixture.brewCommands().isEmpty)
  }

  @Test func explicitCLIReportsMissingPluginsWithoutHomebrew() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }

    let toolchain = try await fixture.tools.prepare(override: fixture.template.path, timeout: 5)

    #expect(toolchain.executable == fixture.template.path)
    #expect(toolchain.plugins[.compose] == DockerToolVersion(available: false, version: nil))
    #expect(toolchain.plugins[.buildx] == DockerToolVersion(available: false, version: nil))
    #expect(try fixture.brewCommands().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.configuration.path))
  }

  @Test func preservesExistingPluginAndLinksOnlyTheOtherOne() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }
    try fixture.publishCLI()
    try fixture.installFixturePlugin(.compose, in: fixture.configuration)
    let path = fixture.configuration.appendingPathComponent("cli-plugins/docker-compose")
    let original = try Data(contentsOf: path)

    let toolchain = try await fixture.tools.prepare(override: nil, timeout: 5)

    #expect(toolchain.plugins[.compose]?.version == "5.8.0")
    #expect(toolchain.plugins[.buildx]?.version == "0.39.1")
    #expect(try Data(contentsOf: path) == original)
    #expect(try !fixture.brewCommands().contains { $0.contains("docker-compose") })
  }

  @Test func diagnosticsDoNotInstallOrReplaceDanglingPluginEntries() async throws {
    let fixture = try DockerToolFixture()
    defer { fixture.clean() }
    try fixture.publishCLI()
    let directory = fixture.configuration.appendingPathComponent("cli-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("docker-compose")
    let missing = fixture.root.appendingPathComponent("missing")
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: missing)

    let observed = try await fixture.tools.observe(override: nil, timeout: 5)
    #expect(observed?.plugins[.compose]?.available == false)
    #expect(try fixture.brewCommands().isEmpty)

    let prepared = try await fixture.tools.prepare(override: nil, timeout: 5)
    #expect(prepared.plugins[.compose]?.available == false)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path.path) == missing.path)
    #expect(try !fixture.brewCommands().contains { $0.contains("docker-compose") })
  }
}

private struct DockerToolFixture {
  let root: URL
  let bin: URL
  let prefix: URL
  let configuration: URL
  let home: URL
  let template: URL
  let log: URL

  var docker: URL { bin.appendingPathComponent("docker") }

  var tools: DockerClientTools {
    DockerClientTools(
      runner: ProcessCommandRunner(),
      environment: [
        "PATH": "\(bin.path):/usr/bin:/bin",
        "MACUS_BREW_FALLBACK": "0",
        "DOCKER_CONFIG": configuration.path,
        "MACUS_FIXTURE_BREW_LOG": log.path,
        "MACUS_FIXTURE_DOCKER": template.path,
        "MACUS_FIXTURE_PREFIX": prefix.path,
        "HOME": home.path,
      ],
      homeDirectory: home)
  }

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "macus-docker-tools-\(UUID().uuidString)", isDirectory: true)
    bin = root.appendingPathComponent("bin", isDirectory: true)
    prefix = root.appendingPathComponent("brew", isDirectory: true)
    configuration = root.appendingPathComponent("docker-config", isDirectory: true)
    home = root.appendingPathComponent("home", isDirectory: true)
    template = root.appendingPathComponent("docker-template")
    log = root.appendingPathComponent("brew.log")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data().write(to: log)
    try Self.makeExecutable(
      """
      #!/bin/sh
      case "$1" in
        --version) echo 'Docker version 29.10.0, build test' ;;
        compose|buildx) exec "$DOCKER_CONFIG/cli-plugins/docker-$1" "$@" ;;
        *) exit 22 ;;
      esac
      """, at: template)
    try Self.makeExecutable(
      """
      #!/bin/sh
      set -eu
      if [ "$1" = "--prefix" ]; then
        printf '%s\\n' "$MACUS_FIXTURE_PREFIX"
        printf '%s\\n' "$*" >> "$MACUS_FIXTURE_BREW_LOG"
        exit 0
      fi
      printf '%s no-auto-update=%s\\n' "$*" "${HOMEBREW_NO_AUTO_UPDATE:-0}" >> "$MACUS_FIXTURE_BREW_LOG"
      [ "$1" = "install" ]
      case "$2" in
        docker)
          mkdir -p "$MACUS_FIXTURE_PREFIX/bin"
          cp "$MACUS_FIXTURE_DOCKER" "$MACUS_FIXTURE_PREFIX/bin/docker"
          ;;
        docker-compose|docker-buildx)
          directory="$MACUS_FIXTURE_PREFIX/lib/docker/cli-plugins"
          mkdir -p "$directory"
          if [ "$2" = "docker-compose" ]; then
            output='v5.8.0'
          else
            output='github.com/docker/buildx v0.39.1 test'
          fi
          printf '#!/bin/sh\\necho "%s"\\n' "$output" > "$directory/$2"
          chmod 755 "$directory/$2"
          ;;
        *) exit 22 ;;
      esac
      """, at: bin.appendingPathComponent("brew"))
  }

  func publishCLI() throws {
    try FileManager.default.copyItem(at: template, to: docker)
  }

  func installFixturePlugin(_ plugin: DockerPlugin, in configuration: URL) throws {
    let directory = configuration.appendingPathComponent("cli-plugins", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Self.makeExecutable(
      "#!/bin/sh\necho v\(plugin.qualifiedVersion)\n",
      at: directory.appendingPathComponent(plugin.formula))
  }

  func brewCommands() throws -> [String] {
    try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
  }

  func clean() {
    try? FileManager.default.removeItem(at: root)
  }

  private static func makeExecutable(_ source: String, at url: URL) throws {
    try source.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
}
