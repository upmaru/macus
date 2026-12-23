# Macus

A headless macOS compatibility layer that boots a Linux Incus host using Apple's **Virtualization.framework directly**. Tama uses native Incus on Linux and this appliance on macOS; Incus remains the workload API and portable artifact layer.

Requires Apple Silicon, macOS 26+ and Swift 6.4. SwiftPM builds one library (`Macus`) and one `macus` command for foreground serving and local runtime/client setup. Noora 0.57.5 provides CLI presentation; SwiftPM downloads its locked dependencies during source builds. No separate client repository or host VM runtime is required.

**Development status:** Installation is currently from source. Local prebuilt Homebrew candidates are documented in [Homebrew packaging](Packaging/homebrew/README.md). For a new runtime, `macus start` downloads and verifies the pinned exOS LTS appliance. To replace the root of an existing ZFS appliance, use `macus runtime upgrade`. Hardware results and distribution status are recorded in [the acceptance record](docs/acceptance.md).

**Transition:** `macus start` runs the Swift runtime service and the Elixir Macus server together. `Packaging/install-local.sh` installs both from source: the Swift executable at `<prefix>/bin/macus` and the paired server release at `<prefix>/libexec/macus`. A source build needs Swift, the mise-pinned Elixir/Erlang and Go toolchains, and a signed-in GitHub CLI: the release build downloads the opsmaru_incus tama-dex cassette for the locked library version from its GitHub Release and verifies its `.sha256` sidecar and attestation before building ([details](docs/development.md#macus-command)). Homebrew candidates package the same release as a checksummed resource ([candidate documentation](Packaging/homebrew/README.md), including [artifact provenance](Packaging/homebrew/README.md#artifact-provenance)); publication of the shared tap formula remains open in the [add-homebrew-tap change](openspec/changes/add-homebrew-tap/tasks.md). An installation without a paired release makes `macus start` stop with `invalid_configuration` and reinstall guidance before it downloads, activates or boots anything.

Macus runs two per-user services. The Swift runtime service owns the VM and serves two private Unix sockets in the selected state directory (default `~/.tama/incus-mac`): `runtime.sock` for outer VM lifecycle and `incus.sock` for transparent Incus traffic over vsock. The Macus server publishes the one client endpoint, a pinned TLS 1.3 HTTPS gateway on `127.0.0.1:8443` by default. It carries the runtime API at `/runtime`, native Incus at `/1.0` and MCP at `/mcp`, and it reaches the private sockets only after authenticating the caller. The `macus` CLI and the standard Incus client both use that endpoint. Normal use needs no GUI or SSH. Instance/image/profile/project/network/storage/migration operations belong to Incus. See [the Macus server](docs/server.md).

## Start Macus

On a supported Apple Silicon Mac with macOS 26+, install the entitled `macus` executable, then run one command:

```sh
macus start
```

Start checks virtualization support, the executable entitlement and the paired server release. For new state it downloads and verifies the pinned exOS LTS appliance and prepares its seed. It activates the two per-user launchd jobs (`com.upmaru.macus` for the runtime service, `com.upmaru.macus.server` for the server), creates the runtime when it is absent, and waits for Incus readiness. Finally it registers the standard Incus client as remote `macus` with the server's HTTPS endpoint and enrolls the client's certificate. Progress shows the active stage. Downloads report bytes and include a percentage when the length is known. Other waits show elapsed time.

To start the runtime and gateway without installing or configuring command-line clients, run `macus start --without-client`. It requires neither Homebrew nor the Incus CLI. Run `macus client setup` later to connect the standard Incus client.

For the default `macus start`, Homebrew must already be installed if `incus` is missing from `PATH`. Start installs the official `incus` formula in that case and does not install Homebrew or use sudo. If the selected remote already points elsewhere, start fails without overwriting it; choose another `--remote`. Repeating start reuses an existing runtime, storage backend and client registration. It does not replace disks or change resource settings. If the client step fails after the runtime is ready, retry `macus start`; it will not reboot a ready guest to repeat client setup. A failure after both services are serving names what start left running. Start never stops or unloads either job.

`--json --progress none` writes one result object to stdout, including both services and the server endpoint. Closing the terminal does not stop a launchd-owned service. If start reuses a foreground `macus serve`, it says so: closing that terminal still stops the daemon.

`serve`, `runtime`, `doctor` and `client setup` remain explicit lower-level commands. They do not download an appliance or activate a service, except `runtime upgrade`.

## Use Docker

Follow [Docker client setup](docs/cli.md#docker-client-setup) to import the
pinned engine image and enroll the `macus` Docker context. Eligible standalone
containers run directly on Incus. Compose, image operations, and builds use the
nested engine. See [Docker on Macus](docs/docker.md) for routing and share support.

## Upgrade the appliance

A new Macus package can ship an updated appliance with changes to the guest OS, kernel, ZFS, Incus or guest scripts. `start` uses the existing state's root disk. When the appliance is older than the installed one, `start` reports that an upgrade is available. When this Macus can no longer serve it, `start` refuses it before booting or stops it after the first probe and names the upgrade command. Either way the disks are kept.

```sh
macus runtime upgrade --dry-run
macus runtime upgrade
```

The dry run prints the plan and changes nothing. The upgrade prints the same plan before it stops anything, then downloads the installed package's appliance, stops the guest gracefully, keeps the old root in a backup, boots the new root against the same ZFS data disk and, when the old guest was running and serving Incus, checks that every earlier instance, volume, network and profile is still listed. When it was stopped or its start was refused, that comparison is skipped and the result says so: run `macus start` before upgrading to get it, or check the inventory the upgrade returns. Every workload restarts with the guest, and instances come back according to their own Incus autostart settings. When the Incus package changes, the data disk is cloned first, because the new Incus may migrate its database. Any failure restores the previous state.

```sh
macus runtime backups
macus runtime upgrade --rollback
macus runtime backups prune ID --confirm
```

Rollback restores the latest (or a named) backup and leaves the runtime stopped. A root is only restored with a data disk at its own Incus package and pool. If restoring it needs the data disk copy, everything written since that copy was taken is lost, and rollback asks for `--discard-data-since-upgrade`. Nothing removes a backup except `runtime backups prune --confirm`. Only ZFS states can be upgraded. See [the CLI reference](docs/cli.md#appliance-upgrade) and [package upgrade with Homebrew](Packaging/homebrew/README.md#upgrade-rollback-and-removal).

## Test a fresh installation

Use a clean supported Mac or a new macOS account to exercise first-use prerequisites. The walkthrough also works alongside an existing installation when it uses a separate prefix, state directory and Incus client configuration. Each new test starts with a new short test root. This is opt-in hardware acceptance: `macus start` boots a real Linux VM. Keep the test root and its logs on failure. The installer needs the mise-pinned Elixir/Erlang and Go toolchains (from `mise install`) and a signed-in GitHub CLI for the cassette download and attestation; run `brew install gh` and `gh auth login` first if `gh` is missing.

```sh
export MACUS_TEST_ROOT="$(mktemp -d /private/tmp/macus-fresh.XXXXXX)"
git clone --branch develop https://github.com/upmaru/macus.git "$MACUS_TEST_ROOT/src"
cd "$MACUS_TEST_ROOT/src"
mise trust && mise install
Packaging/install-local.sh --prefix "$MACUS_TEST_ROOT/install"
export PATH="$MACUS_TEST_ROOT/install/bin:$PATH"
export MACUS_STATE_DIR="$MACUS_TEST_ROOT/state"
export INCUS_CONF="$MACUS_TEST_ROOT/client"
mkdir -m 700 "$INCUS_CONF"
macus start --remote macus-fresh
incus list macus-fresh:
```

The installed binary does not need the checkout after installation. A nondefault `MACUS_STATE_DIR` uses session-only runtime and server jobs and does not replace the default LaunchAgents. Passing unit tests is not this hardware acceptance.

## Runtime debugging

Use the isolated setup above to provision an exOS appliance. The [control API](docs/api.md) describes the private runtime endpoints used by the paired services. To qualify another exOS build, use the [draft appliance runbook](Integration/qualification/README.md#prebuilt-draft-appliances).

## Development checks and references

From an existing source checkout, the canonical checks are:

```sh
Integration/scripts/check.sh
mise trust
mise install node npm:@fission-ai/openspec
mise run spec:validate
```

`mise trust` and tool installation are one-time setup. See [development setup](docs/development.md) for selecting Xcode, native formatting and debug builds.

- [Prepare an appliance and run hardware acceptance](docs/development.md)
- [Macus CLI](docs/cli.md)
- [Macus server: HTTPS, trust and credentials](docs/server.md)
- [Runtime API and tama-machine contract](docs/api.md)
- [MCP: search and execute](docs/mcp.md) and the [operation manifest](docs/mcp-operations.md)
- [The shared Incus client](docs/incus-client.md) and its [coverage](docs/incus-coverage.md)
- [Architecture and scope](docs/architecture.md)
- [Per-user launchd packaging](Packaging/README.md) and [artifact provenance](Packaging/homebrew/README.md#artifact-provenance)
- [OpenSpec design and decisions](openspec/changes/archive/2026-10-04-native-incus-runtime/design.md)
- [Implementation and acceptance checklist](openspec/changes/archive/2026-10-04-native-incus-runtime/tasks.md)
- [Runtime upgrade design](openspec/changes/add-runtime-upgrade/design.md)
- [Git Flow development workflow](docs/development.md#git-flow)

`macus start` acquires the pinned appliance, and `macus runtime upgrade` replaces an existing root on request. Automatic root-image upgrades, production signed/notarized releases, service forwarding and custom DNS remain future work.

## Macus naming and compatibility

`macus` replaces both `tama-incus-mac` and `tim`: use `macus serve`, `macus capabilities`, `macus runtime status`, `macus doctor` and `macus client setup`. The Swift module is `Macus`. New client registrations default to remote name `macus`; pass `--remote tama-mac` to reuse an existing registration.

The default state directory remains `~/.tama/incus-mac` to preserve existing appliances. Both serving and client commands accept `MACUS_STATE_DIR`, with legacy `TIM_STATE_DIR` as fallback; an explicit `--state-dir` takes precedence. Persistent guest/service/storage identifiers also remain compatible. Historical acceptance reports retain the names of the binaries they tested.
