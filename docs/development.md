# Development and appliance preparation

Requires Apple Silicon, macOS 26+, Xcode/Swift 6.4 and the pinned Elixir/OTP
toolchain for `server/`. SwiftPM and native `swift format` cover the VM service;
Mix covers the headless Phoenix/Cowboy gateway. Hardware acceptance is opt-in
and separate from unit tests.

This guide is for people who work on Macus. To install and use it, start with
[the README](../README.md).

## Check a checkout

From an existing source checkout, the canonical checks are:

```sh
Integration/scripts/check.sh
mise trust
mise install node npm:@fission-ai/openspec
mise run spec:validate
```

`mise trust` and the tool installation are one-time setup. The sections below
cover mise, native formatting, debug builds and the acceptance runners.

## How the parts fit together

Macus is a headless macOS compatibility layer. It boots a Linux Incus host
using Apple's **Virtualization.framework directly**. Tama uses native Incus on
Linux and this appliance on macOS. Incus remains the workload API and the
portable artifact layer: instance, image, profile, project, network, storage and
migration operations belong to it. Normal use needs no GUI or SSH.

SwiftPM builds one library (`Macus`) and one `macus` command for foreground
serving and local runtime and client setup. Noora 0.57.5 provides CLI
presentation. SwiftPM downloads its locked dependencies during source builds. No
separate client repository or host VM runtime is required.

Macus runs two per-user services:

- The Swift runtime service owns the VM. It serves two private Unix sockets in
  the selected state directory (default `~/.tama/incus-mac`): `runtime.sock` for
  the outer VM lifecycle and `incus.sock` for transparent Incus traffic over
  vsock.
- The Macus server, written in Elixir, publishes the one client endpoint: a
  pinned TLS 1.3 HTTPS gateway on `127.0.0.1:8443` by default. It carries the
  runtime API at `/runtime`, native Incus at `/1.0` and MCP at `/mcp`. It reaches
  the private sockets only after authenticating the caller. The `macus` CLI and
  the standard Incus client both use that endpoint.

`macus start` runs both together, as the launchd jobs `com.upmaru.macus` and
`com.upmaru.macus.server`. See [the service pair](cli-internals.md#service-pair),
[the Macus server](server.md) and [the architecture](architecture.md).

`Packaging/install-local.sh` installs both from source: the Swift executable at
`<prefix>/bin/macus` and the paired server release at `<prefix>/libexec/macus`.
The release build downloads the opsmaru_incus tama-dex cassette for the locked
library version from its GitHub Release, and verifies its `.sha256` sidecar and
attestation before building. That is why a source build needs a signed-in GitHub
CLI. See [Macus command](#macus-command).

Each time the server starts, it imports the bundled, SHA-256-pinned
`opsmaru_incus` cassette and builds the `macus` cassette from the runtime
document. [The MCP page](mcp.md#readiness) describes what clients see meanwhile.

An installation without a paired release makes `macus start` stop with
`invalid_configuration` and reinstall guidance before it downloads, activates or
boots anything.

Homebrew candidates package the same release as a checksummed resource. See the
[candidate documentation](../Packaging/homebrew/README.md), including
[artifact provenance](../Packaging/homebrew/README.md#artifact-provenance).
Publication of the shared tap formula remains open in the
[add-homebrew-tap change](../openspec/changes/add-homebrew-tap/tasks.md).

### Debug the runtime

[Test a fresh installation](../README.md#test-a-fresh-installation) provisions
an isolated exOS appliance. It is opt-in hardware acceptance, because
`macus start` boots a real Linux VM. Passing unit tests is not hardware
acceptance. The [control API](api.md) describes the private runtime endpoints
used by the paired services. To qualify another exOS build, use the
[draft appliance runbook](../Integration/qualification/README.md#prebuilt-draft-appliances).

### Names and compatibility

`macus` replaces both `tama-incus-mac` and `tim`: use `macus serve`,
`macus capabilities`, `macus runtime status`, `macus doctor` and
`macus client setup`. The Swift module is `Macus`. New client registrations
default to the remote name `macus`; pass `--remote tama-mac` to reuse an existing
registration.

The default state directory remains `~/.tama/incus-mac` to preserve existing
appliances. Both serving and client commands accept `MACUS_STATE_DIR`, with
legacy `TIM_STATE_DIR` as fallback; an explicit `--state-dir` takes precedence.
Persistent guest, service and storage identifiers also remain compatible.
Historical acceptance reports retain the names of the binaries they tested.

### References

- [How the macus command works](cli-internals.md)
- [Macus server: HTTPS, trust and credentials](server.md)
- [Runtime API and tama-machine contract](api.md)
- [The shared Incus client](incus-client.md) and its [coverage](incus-coverage.md)
- [Architecture and scope](architecture.md)
- [Per-user launchd packaging](../Packaging/README.md)
- [Acceptance evidence](acceptance.md)
- [OpenSpec design and decisions](../openspec/changes/archive/2026-10-04-native-incus-runtime/design.md)
- [Implementation and acceptance checklist](../openspec/changes/archive/2026-10-04-native-incus-runtime/tasks.md)
- [Runtime upgrade design](../openspec/changes/add-runtime-upgrade/design.md)

## OpenSpec with mise

Install [mise](https://mise.jdx.dev/getting-started.html), then run these commands from the repository root:

```sh
mise trust
mise install node npm:@fission-ai/openspec
mise install elixir erlang go
mise exec -- openspec --version
mise run spec:validate
```

`mise.toml` pins Node.js 26.10.0, OpenSpec 1.14.0, Elixir 1.19.7 (OTP 28 build)
and Erlang/OTP 28.5.0.10. OpenSpec is installed through mise's npm backend
independently of any global npm installation. CI also pins OpenSpec 1.14.0.
Go 1.25.14 is pinned for the official Incus reference checks and to build
the Linux arm64 native OCI init shim during release assembly. Run
`mise install go` before building a source release or running those checks.

Use `mise exec -- openspec ...` for planning and implementation commands, including in agent sessions and shells without mise activation:

```sh
mise exec -- openspec list
mise exec -- openspec status --change add-elixir-server --json
mise exec -- openspec instructions apply --change add-elixir-server --json
mise exec -- openspec validate --all --strict --no-interactive
```

The status and apply examples target `add-elixir-server`; substitute another
active change name when needed.

The canonical checks remain:

```sh
Integration/scripts/check.sh
mise run spec:validate
```

Swift and native swift-format come from the selected Xcode toolchain. Hardware acceptance remains explicit and opt-in, uses isolated state directories, and is recorded separately from these checks.

## Headless Elixir server

Run the server checks from its directory so Mix reads its independent project:

```sh
cd server
mise exec -- mix deps.get
mise exec -- mix format --check-formatted
mise exec -- mix compile --warnings-as-errors
mise exec -- mix test
```

`server/mix.lock` records released dependencies, including Phoenix 1.8.18,
Plug.Cowboy 2.9.0, Cowboy 2.21.0, Mint 1.12.2, TamaMCP 0.2.1,
`opsmaru_incus` 0.2.15, `opsmaru_containers` 0.5.4, `teals` 0.3.0 (a rustls
NIF, fetched precompiled through `rustler_precompiled` and checked against the
checksums in its Hex package) and `tama_dex` 0.3.0 (which brings the exqlite
SQLite NIF). All dependencies are released Hex packages; Hex is the only
distribution route for `opsmaru_incus`, `opsmaru_containers` and `teals`, so
builds never use a Git revision or sibling path for them. Macus's own scaffold has no Ecto, HTML,
assets, LiveView or generated nested AGENTS file. `opsmaru_incus` has no
application callback and starts no process or listener. `_build/`, `deps/` and release outputs are
ignored. Tests start the OTP tree in process without a listener or VM.

The initial scaffold is passive: it resolves `MACUS_STATE_DIR`, then legacy
`TIM_STATE_DIR`, then `~/.tama/incus-mac`, without creating that state. Generic
`PHX_SERVER`/`PORT` variables do not enable a cleartext listener. The HTTPS
state, authorization, routes and coordinated two-service startup have since
shipped (change tasks 8.x); the private Unix endpoints remain only the
server's backend and bootstrap mechanics. `Integration/scripts/check.sh` runs
the Swift gates, source installation and packaging checks, then
`Integration/scripts/check-server.sh` (the Hex guard and the Mix format,
compile and test checks above, with the tools pinned in `mise.toml`). The
embedded release smoke is opt-in through `MACUS_RELEASE_SMOKE_CASSETTE`, and
CI runs it with the verified locked cassette (task 10.1).
`Integration/scripts/check-real-exos.sh EXOS_CHECKOUT` is opt-in too: it tests
the activity topic against a real exOS core from a source checkout, with
exOS's scripted Incus ([evidence](../openspec/changes/route-workloads-through-exos/evidence/real-exos-activity-gap.md)).

The [Cowboy transport trial](cowboy-transport-trial.md) exercises native
SFTP/NBD HTTP upgrades with TLS/Unix fixtures and the pinned official client.
Its handlers are test-only; passing that trial does not complete the proxy or
hardware acceptance.

`:opsmaru_incus` (Hex) owns safe library embedding, connection/context values,
codecs, native Incus client coverage, gateway relay mechanics and the shared
operation descriptors and runner. Durable tasks and connector work belong to
later milestones. Macus owns its gateway authentication/policy, private Swift
runtime adapter, runtime operations and the `/mcp` `search`/`execute` tools;
the separate tama-dex index library backs `search`. Avoid a duplicate portable client, task
engine, Opsmaru endpoint or third service. The Cowboy trial is consumer
evidence, not proof that the dependency is implemented or integrated. The
library's coverage is read from the locked package: after changing its lock,
run `mise exec -- mix macus.incus.coverage --diff <previous inventory.json>`
and regenerate `docs/incus-coverage.md` with `mise exec -- mix
macus.incus.coverage` (see [the shared Incus client](incus-client.md)).

The private Swift adapter can be checked independently from that library:

```sh
mise exec -- mix test test/macus/runtime/client_test.exs
```

`Macus.Runtime.Client.new/2` takes trusted `Macus.Configuration` and the
verified host UID. It resolves `runtime.sock` without creating state. Each
request validates private ownership/modes and ancestors, uses one monotonic
deadline, limits request JSON to 1 MiB and responses to 16 MiB/16 KiB headers,
and closes its connection. An uncertain mutation is never replayed. The
public gateway/host adapter supplies that trusted configuration; request
inputs must not select another path or UID. Ordinary read-only startup remains
passive.

The optional central `connect`, passive `connection status` and `disconnect`
commands are later integration work. Normal installation/start must not enroll
or require central login/connectivity. Their outbound workers will share the
existing Elixir job and preserve local runtime/data on central outage.

The combined delivery target is `<prefix>/bin/macus` plus a complete
bundled-ERTS release at `<prefix>/libexec/macus`. Source builders require Elixir/Erlang and Go. Each component has its own foreground launchd job; restarting
the gateway must preserve the VM. Both carry the same Macus identity: the
Swift executable embeds `MacusVersion` and `MacusSourceRevision` in its
Info.plist (link with `-Xlinker -sectcreate -Xlinker __TEXT -Xlinker
__info_plist -Xlinker <plist>`), and the release's
`Macus.Release.write_manifest/1` step writes `macus-build.json` (version,
`MACUS_SOURCE_REVISION`, and the bundled `opsmaru_incus` version and
checksum) at the release root. `macus start` refuses to launch a release
whose record differs.

The release is built on macOS ARM64 from `server/`:

```sh
cd server
MIX_ENV=prod MACUS_SOURCE_REVISION="$(git rev-parse HEAD)" \
  MACUS_CASSETTE_SHA256=<sha256 of the bundled cassette> \
  mise exec -- mix release macus --overwrite --path /absolute/release
```

`Packaging/install-local.sh` is the supported way to build it: it obtains the
opsmaru_incus cassette for the locked version (see below) and sets
`MACUS_CASSETTE_SHA256` and `MACUS_CASSETTE_PATH` for you. To run `mix release`
by hand, give it a cassette you have checked the same way. Before recording
anything, `Macus.Release` checks the assembled release and fails the build unless
all of the following hold:

- it was built on `aarch64-apple-darwin`;
- it bundles exactly one ERTS, with an ARM64 `beam.smp`;
- `lib/` holds exactly the locked `opsmaru_incus` and `tama_dex`;
- the cassette is alone in `priv/cassettes/` and matches the pin;
- exqlite's `sqlite3_nif.so`, the SQLite NIF `tama_dex` uses, is ARM64;
- the Linux arm64 native init shim matches the digest from the locked `opsmaru_containers` package;
- `env.sh` turns distribution off.

exqlite's precompiled NIF is verified by exqlite's own checksums, which the
locked package checksum covers. The manifest then also records the cassette
file and SHA-256, the `tama_dex` and `exqlite` lock entries with the NIF's
SHA-256, the ERTS version and target, and `distribution: none`. It is mode
0444. `rel/env.sh.eex` forces `RELEASE_DISTRIBUTION=none` whatever the
environment says: the server is never an Erlang node, opens no EPMD or
distribution port, and is stopped with SIGTERM, not `bin/macus stop`.

`python3 Integration/scripts/release-smoke.py --release /absolute/release`
copies a built release into a fresh prefix and starts it as launchd would,
but with an empty environment (system PATH, new HOME and state, no host
Elixir/Erlang). It checks:

- every Mach-O links only system libraries;
- the gateway serves TLS 1.3 with the published certificate and refuses
  unauthenticated requests;
- the pinned cassette and the runtime cassette are indexed;
- the gateway port is the only listener, and no distribution flag or EPMD
  contact appears;
- SIGTERM stops the server alone with status 0, leaving a stand-in runtime
  service, `runtime.sock`, the runtime files and the server identity in place.

It boots no VM. The integrated Homebrew candidate workflow
is the packaging baseline, with real measured hashes and passive installation;
see [candidate documentation](../Packaging/homebrew/README.md). The source
installer stages the release (below), and the Homebrew candidate installs the
same release as a checksummed resource built at candidate preparation.

## Build and sign

```sh
swift build -Xswiftc -warnings-as-errors
swift test --no-parallel -Xswiftc -warnings-as-errors
swift build -c release -Xswiftc -warnings-as-errors
swift format format --in-place --recursive Package.swift Sources Tests
swift format lint --strict --recursive Package.swift Sources Tests
codesign --force --sign - --entitlements Packaging/virtualization.entitlements .build/debug/macus
.build/debug/macus capabilities
.build/debug/macus --help
```

VZ requires `com.apple.security.virtualization` on the daemon executable. Development signing is ad hoc. Production signing/notarization is a future release task. Apple APIs detect unsupported hardware/policy; nested support is never inferred from the model name.

## Macus command

`macus` is the single command built by this SwiftPM package. `serve` runs the foreground daemon; runtime commands control the outer VM and client setup configures the standard Incus CLI. Workload commands belong to `incus`. Invocation and transport limits are in [how the macus command works](cli-internals.md).

Local source installation requires Swift and the mise-pinned Elixir/Erlang and Go toolchains. It installs `<prefix>/bin/macus` and the paired server release at `<prefix>/libexec/macus`:

```sh
Packaging/install-local.sh --prefix /absolute/isolated/prefix
```

Before building anything, it refuses:

- a relative path, a symlinked or non-file/non-directory destination, or an existing `<prefix>/libexec/macus` that is not a Macus release (it holds no `macus-build.json`);
- a checkout without a git revision;
- a missing or unverified pinned dependency. The release build needs the cassette for the opsmaru_incus version `server/mix.lock` locks, and the GitHub CLI (`gh`, signed in) to get and check it:
  - without `--cassette`, it downloads `opsmaru_incus-<version>.tama-cassette` and its `.sha256` from the upmaru/opsmaru-incus `v<version>` GitHub Release, and nothing else; a missing release or asset is refused;
  - with `--cassette /absolute/opsmaru_incus-<version>.tama-cassette`, that file must be named for the locked version and have the release's `.sha256` beside it;
  - either way the file must match its `.sha256`, and `gh attestation verify --repo upmaru/opsmaru-incus` must accept it, so only a cassette built by the opsmaru-incus release workflow is bundled.

  The downloaded files stay in the installer's temporary directory. Only the build fetches the cassette: installed startup imports the bundled file at the pinned SHA-256 and never downloads one.

Both components get one identity: the version in `server/mix.exs` and the checkout's `HEAD`. A checkout with uncommitted changes gets a warning, because both still record `HEAD`. The Swift build embeds that identity as `MacusVersion` and `MacusSourceRevision` in the executable's Info.plist. The release is built with `MIX_ENV=prod`, `MACUS_SOURCE_REVISION`, `MACUS_CASSETTE_SHA256` (from the `.sha256`) and `MACUS_CASSETTE_PATH`. Its `Macus.Release.bundle_cassette/1` step bundles that file as the only cassette, replacing anything `server/priv/cassettes` holds for other versions.

`--release /absolute/release` installs an already assembled release instead of building one. Either way, the staged executable and release are verified before the prefix changes:

- the executable carries the virtualization entitlement and embeds the identity;
- the release's read-only `macus-build.json` records the same version and revision;
- the release bundles exactly the locked `opsmaru_incus` and its cassette at the recorded SHA-256;
- it has one ERTS, its `bin/macus` launcher, and distribution off.

A release built from another revision, or one missing its library or cassette, is refused with nothing installed. Both are then staged and verified beside their destinations, and a copy of any installed executable is kept, before either is replaced. The release and then the executable are replaced by renames and verified again in place; the kept pair is removed only after both pass. Any failure from staging onward puts the previous release and executable back (or removes a first install's partial pair), so a failed update never leaves a release beside an executable from another revision. `Integration/scripts/test-install.sh` (part of `check.sh`) exercises each refusal, a complete install, a reinstall that cannot stage the executable and one restored after its final check fails, in isolated prefixes, using a fixture cassette.

The unified executable receives the virtualization entitlement for serve mode. The command does not create runtime state or register or activate a launch agent; `macus start` does that explicitly. Ad-hoc development signatures are not notarized production artifacts. A future release package or formula must include both components and real checksums; none is published here.

## Git Flow

The long-lived branches are `main` for released history and `develop` for
integration. The server change uses `feature/elixir-server` from `develop`.
Publishing a feature branch does not finish it or mark hardware acceptance
complete.

Create `feature/<name>` from `develop` and merge completed, validated features back into `develop`. Create `release/<version>` from `develop`; finish the validated release into both `main` and `develop` and tag it on `main`. Create urgent `hotfix/<name>` branches from `main` and finish them into both long-lived branches. Branch publication and finishing are separate actions; release readiness requires the acceptance evidence in OpenSpec.

Use normal Git commands or a Git Flow client with these branch names. Local `gitflow.*` configuration records `main`, `develop`, `feature/`, `release/`, `hotfix/` and `support/`; the repository does not require a Git Flow CLI.

## Prebuilt exOS appliances

A fresh `macus start` downloads the published LTS image pinned in
`Integration/catalog/exos-26.05-lts-2.json`. Macus verifies the archive and raw
disk, then passes the expected format 2 image record into the NoCloud seed.
The guest verifies the running kernel and booted Nix system before initializing
storage and starting Incus. Existing runtimes continue to use their own disks,
and explicit upgrades acquire the pinned exOS LTS image.

[macus-appliance](https://github.com/upmaru/macus-appliance) builds and stages
separate LTS and Stable images as drafts. For each new image ID, follow the
[local hardware runbook](../Integration/qualification/README.md#prebuilt-draft-appliances)
before publication. After publication, record the matching public URL, measured
sizes, digests, locked Nix inputs, build provenance and qualified package pins
in the catalog. Run `python3 Integration/scripts/check-catalog.py --write` to
update the embedded entry, then verify a fresh isolated start through the
published URL. LTS is currently the sole shipped channel.

The [Alpine acceptance records](acceptance.md#original-alpine-appliance) describe the prototype and its original workflow.

Embedded guest scripts come from `Integration/guest`. Check the generated payload and catalog from the repository root.

```sh
python3 Integration/scripts/sync-guest-payload.py --check
python3 Integration/scripts/check-catalog.py
```

## Start acceptance runner

`Integration/scripts/start-acceptance.py` is opt-in and does not boot hardware unless `--hardware` is passed. Its `--report` path is validated before any directory creation or executable invocation. A report inside the state directory, installation prefix, ordinary Incus configuration, or a symlink is refused so runtime disks and configuration cannot be overwritten by the report. The runners that take `--incus-conf` (workload, restart, remote, upgrade and Linux) also refuse a report inside that selected client directory, so its `config.yml` and `client.key` cannot be replaced. Put the report in a separate directory.

It runs only the installed pair: `<prefix>/bin/macus` and the server release beside it at `<prefix>/libexec/macus`. `--macus` may only name that executable. Without `--opt-in` it refuses before it reads, creates or runs anything. With `--opt-in`, and before anything runs or any state is created, it checks the installed pair by reading it:

- **Paired artifacts:** the identity embedded in the executable equals the release's `macus-build.json`.
- **Pinned dependency:** the release bundles exactly the `opsmaru_incus` that `server/mix.lock` locks, plus only its recorded cassette.
- **Service labels:** the state's runtime and server labels differ from each other and from the default `com.upmaru.macus` and `com.upmaru.macus.server`.

Without `--hardware` it records those checks and stops, so `macus` never runs and VZ never starts. It also never touches the ordinary state or client configuration.

With `--hardware` it also:

1. Creates a fresh `INCUS_CONF`.
2. Writes a gateway port of its own to an owner-private `<state>/server/gateway.json`. It keeps an existing file, and never uses the default port 8443.
3. Removes `MACUS_STATE_DIR` and the fixture seams from the environment.
4. Runs `macus start`.

Success then requires all of the following:

- the reported labels and endpoint port are this state's;
- both plists are in `<state>/launchd` and name this state, the installed executable and the paired release revision;
- `server/` holds owner-private credentials;
- a repeated `macus start` is ready again with the same runtime and server processes and no guest reboot (runtime uptime keeps counting);
- the standard `incus` client's remote in that `INCUS_CONF` names exactly the published endpoint, is `trusted`, and `incus list` works;
- public runtime control over HTTPS, pinned to the published certificate: with a `runtime.read` token `GET /runtime/status` is ready; with a `runtime.write` token `POST /runtime/start` on the ready runtime returns it unchanged; a `runtime.read` token's `POST /runtime/stop` is refused with 403 and the runtime stays up. The tokens are issued with `macus server token issue` into a private temporary directory and revoked afterwards;
- `:opsmaru_incus` adds no listener and no service: only this state's two labels exist, the server's process tree listens only on the gateway address, and `macus serve` has no network sockets;
- the default jobs, their plists and the default endpoint are unchanged. The runner only reads these, with `launchctl print` and `stat`.

The report keeps package evidence (the pair checks) and guest evidence (the hardware checks) in separate `evidence` sections. It leaves the isolated runtime running; stop it with `macus --state-dir STATE runtime stop`.

```bash
python3 Integration/scripts/start-acceptance.py --opt-in --hardware \
  --state-dir /tmp/macus-accept --prefix "$(brew --prefix macus)" \
  --report .integration/start-acceptance.json
```

A run that is refused, or that stops before `--hardware`, is not hardware acceptance.

## Workload acceptance runner

`Integration/scripts/workload-acceptance.py` (task 11.3) runs against a state that `start-acceptance.py` already started, with that run's installed pair and isolated `INCUS_CONF` (its report's `incus_conf`). It has the same opt-in steps. Without `--opt-in` it touches nothing. With `--opt-in` it checks the report path, refuses ordinary state, prefix and client configuration, and checks the installed pair. Without `--hardware` nothing reaches the guest. With `--hardware` it first requires the client's remote to name exactly this state's published endpoint; until then it changes nothing.

```bash
python3 Integration/scripts/workload-acceptance.py --opt-in --hardware \
  --state-dir /tmp/macus-accept --prefix "$(brew --prefix macus)" \
  --incus-conf "$(python3 -c 'import json;print(json.load(open(".integration/start-acceptance.json"))["incus_conf"])')" \
  --incus "$(command -v incus)" --remote macus \
  --report "$PWD/.integration/workload-acceptance.json"
```

Through the standard client and the gateway it checks the following:

- **Workload:** it creates one system container (`--image`, default `images:alpine/3.22`), then reuses and keeps it.
- **Exec:** native exec returns stdout, stderr, the exit status and stdin.
- **Console:** an attached console receives what the instance writes to `/dev/console`, then detaches with Ctrl-A q.
- **Events:** a lifecycle event arrives for a snapshot made while `incus monitor` runs.
- **Binary transfers:** 8 MiB of random bytes are pushed, hashed in the guest, then pulled back unchanged.
- **MCP:** `search` and `execute` work over the shared Incus and Macus runtime operations, each with only the scopes it needs.

It also checks that these are refused without affecting the guest:

- no bearer token, an unknown one, or a revoked one (401);
- a token that lacks the scope (`not_found`, not dispatched);
- a missing or empty confirmation (`confirmation_required`, not dispatched), or a wrong one (`operation_error`, nothing deleted);
- a gateway-untrusted client certificate, or a bearer token, on native list, exec and delete routes (403).

The guest's marker file, snapshots, instance status and runtime state must be identical before and after the run. Tokens are revoked afterwards.

The runner never stops, restarts or force-stops the VM. The only thing it deletes is the snapshot it created itself, through the confirmed MCP delete.

It creates the workload with `incus create` and `incus start` rather than `incus launch`. The client always sends `"start": true`, and it starts the instance a second time unless the server advertises `instance_create_start`. Before `opsmaru_incus` 0.2.7 the gateway didn't advertise it, so `incus launch` reported "already running" after the container had started ([opsmaru-incus#88](https://github.com/upmaru/opsmaru-incus/issues/88)). Macus now advertises it, but the runner keeps `create` and `start` so its evidence stays comparable with the 11.3 run, which used a pair built with 0.2.6.

Every child process gets an empty stdin, because `incus snapshot create` and `incus create` read YAML from a stdin that is not a terminal. If a command stalls anyway, the report keeps its `--debug` log, a goroutine dump and a TLS probe of the gateway.

## Access log acceptance runner

`Integration/scripts/access-log-acceptance.py` (`add-gateway-access-log` task 5.1) runs against a state that `start-acceptance.py` already started, with that run's installed pair, isolated `INCUS_CONF` and remote. It refuses to run without `--opt-in` and refuses the ordinary state and client configuration. Before sending anything it also refuses unless the remote's address and `--url` both equal the `url` in the state's `server/endpoint.json`.

```bash
python3 Integration/scripts/access-log-acceptance.py --opt-in \
  --state-dir /tmp/macus-accept --prefix "$(brew --prefix macus)" \
  --incus-conf "$INCUS_CONF_FROM_START_REPORT" --incus "$(command -v incus)" --remote macus \
  --url https://127.0.0.1:PORT --certificate "$INCUS_CONF_FROM_START_REPORT/servercerts/macus.crt" \
  --report "$PWD/.integration/access-log-acceptance.json"
```

Through the standard client it runs `incus list`, `launch`, `exec`, `file push` and an SFTP listener mount read with `sftp`, then sends one request from an untrusted certificate carrying a marked bearer value, query and header. It then reads the log with `macus server logs` and requires one record per exchange with the expected caller, status, outcome and bytes, streams recorded at their end, ids from one boot without a gap, 0600 files in a 0700 directory, only the documented keys, and none of the marked values. It creates one throwaway instance and leaves it and the runtime in place.

## Restart acceptance runner

`Integration/scripts/restart-acceptance.py` (task 11.4) restarts only the server job of a state that `start-acceptance.py` started and `workload-acceptance.py` gave a kept workload. It takes the same arguments as the workload runner (without `--image`) and has the same opt-in steps: nothing without `--opt-in`, the pair and path checks without `--hardware`, and no restart until the client's remote is proved to be this state's endpoint.

```bash
python3 Integration/scripts/restart-acceptance.py --opt-in --hardware \
  --state-dir /tmp/macus-accept --prefix "$(brew --prefix macus)" \
  --incus-conf "$(python3 -c 'import json;print(json.load(open(".integration/start-acceptance.json"))["incus_conf"])')" \
  --incus "$(command -v incus)" --remote macus \
  --report "$PWD/.integration/restart-acceptance.json"
```

It restarts the server job three ways:

- **Crash:** `launchctl kill SIGKILL` while an MCP exec is running in the guest; launchd relaunches the job.
- **Explicit restart:** `launchctl kickstart -k` of the server job.
- **Missing job:** `launchctl bootout` of the server job. `macus runtime status` must then report `unavailable` and name `macus start`, because the client never falls back to the private runtime socket. `macus start` must register the job again.

Around each restart only the server pid may change. The runtime job's pid, the guest kernel's boot id, the kept instance's volatile UUID and init pid, and its marker file must stay the same, and the runtime uptime must only grow. Native `incus list` and an MCP list, with tokens issued before the restart, must work afterwards.

It also checks how interrupted calls are reported:

- **Zero-wait mutation:** an unnamed snapshot with `wait_seconds: 0` must report its native operation as `running`, never `completed`. Polling that id through `incus_operation_get` must reach `Success`.
- **Call in flight during the crash:** the client gets no reply, so the call claims no completion. The runner records the exec's native operation while it runs, then reads the same id through the relaunched server. The command's first effect must happen exactly once.
- **No replay:** after all three restarts there is still exactly one new snapshot and one run of the interrupted command.

The runtime job is never stopped, restarted or relaunched. If the missing-job check fails, `macus start` still registers the job again before the run goes on. Afterwards the runner deletes its snapshot (through the confirmed MCP delete) and its exec log, then requires the guest state to match what it was before. Tokens are revoked.

## Remote acceptance runner

`Integration/scripts/remote-acceptance.py` (task 11.5) proves access from a genuinely separate client. It runs against the same kind of state as the restart runner, and takes the same arguments plus:

- `--bind-address`: this Mac's private or CGNAT address that the client can reach. Loopback, wildcard, multicast and public addresses are refused.
- `--client-remote`: your own `incus` remote for another Incus server, which hosts the client. Unix sockets, loopback, image servers and this Macus are refused.
- `--client-name` and `--client-image` (default `macus-remote-115` and `images:alpine/3.22`).
- `--lock`: the `server/mix.lock` of the installed pair's own revision, when it differs from this checkout's.
- `--remote-opt-in`: without it, nothing is rebound, launched or enrolled; only the pair, the paths, the bind address and this state's own remote are checked.

```bash
python3 Integration/scripts/remote-acceptance.py --opt-in --remote-opt-in \
  --state-dir /tmp/macus-accept --prefix "$(brew --prefix macus)" \
  --incus-conf "$(python3 -c 'import json;print(json.load(open(".integration/start-acceptance.json"))["incus_conf"])')" \
  --incus "$(command -v incus)" --remote macus \
  --bind-address 100.64.0.10 --client-remote otherhost \
  --report "$PWD/.integration/remote-acceptance.json"
```

The client is a throwaway container the runner launches on `--client-remote` with your own incus client. It only creates a name that doesn't exist yet, installs the distribution's `incus-client` and Python, copies in `Integration/scripts/remote-client-probe.py`, and deletes the container at the end, but only if it is still the one it created. Nothing else on that server is touched; the runner compares its instance list before and after.

With `--remote-opt-in` the runner:

1. Rebinds the gateway to `--bind-address` with a throwaway P-384 certificate naming that address, and restarts only the server job. The server must then listen on that address alone.
2. From the client, checks:
   - **TLS identity:** a TLS 1.3 handshake pinned to that certificate, with its SHA-256 matching `endpoint.json`, and a refused handshake for another name. Anonymous `GET /1.0` must answer `untrusted` with no server environment.
   - **Native enrollment:** `incus remote add` with a single-use token from `macus server trust token issue`. The remote must pin the gateway certificate and the token must record the client's certificate. A second client must fail to reuse the token.
   - **Native access:** `incus list`, `incus exec` of the kept marker and `/1.0` reporting `trusted` with the gateway's address.
   - **Combined scopes:** one bearer token with `incus.read` and `runtime.read` reads `/runtime/status`, searches and runs read operations in both cassettes over `/mcp`, and is refused `incus_instance_exec`, `macus_runtime_start`, `PUT /runtime/config` and native routes. Requests without a token get 401.
   - **Revocation:** the bearer token stops working within seconds. Removing the enrolled certificate ends an open `incus exec` and leaves the client `untrusted`. A revoked enrollment token can't be redeemed.
3. Always restores the original `gateway.json` and restarts the server job again. Loopback must answer and the client must no longer connect. Any client certificate or enrollment token left over from a failed check is removed.

The VM, the runtime job and the kept workload are never stopped or restarted, and their identity must match before and after. The report keeps remote evidence under `evidence.remote`, with `loopback_evidence: false`.

Gateway trust is read with a plain `GET /1.0/certificates?recursion=1` that presents the owner's client certificate. The standard `incus config trust list` sends an empty `filter=`, which servers older than this fix refuse, and `incus query` sends a JSON body (`""` without `--data`), which the certificate and discovery handlers of `opsmaru_incus` before 0.2.8 refuse ([opsmaru-incus#91](https://github.com/upmaru/opsmaru-incus/issues/91)). The plain request works against either. The runner records what `incus config trust list` returns under `findings`.

## Upgrade acceptance runner

`Integration/scripts/upgrade-acceptance.py` (task 11.6) changes the installed package under a started state with a kept workload, following [Upgrade, rollback and removal](../Packaging/homebrew/README.md#upgrade-rollback-and-removal) without running Homebrew. It takes the restart runner's state, `--incus-conf`, `--incus` and `--remote` arguments, plus:

- `--old-candidate` and `--new-candidate`: two installed pairs of different revisions, each `bin/macus` with its `libexec/macus` release (for example from `Packaging/install-local.sh --prefix`). Each must pass the pair checks against its own revision's lockfile: `--old-lock`, and `--new-lock` (default: this checkout's `server/mix.lock`).
- `--package-root`: a short isolated directory, never Homebrew's prefix, a system path or ordinary user data. Candidates are poured into `ROOT/Cellar/macus/<version>_<revision>`, and `ROOT/opt/macus` links to the installed one, as Homebrew lays out a keg. The runtime plist therefore names the stable `ROOT/opt/macus/bin/macus`.
- `--hardware`: without it, only the two candidates are checked.

```bash
python3 Integration/scripts/upgrade-acceptance.py --opt-in --hardware \
  --state-dir /tmp/macus-accept --package-root /tmp/macus-pkg/root \
  --old-candidate /tmp/macus-pkg/candidates/old --new-candidate /tmp/macus-pkg/candidates/new \
  --old-lock "$PWD/.integration/mix.lock-old" \
  --incus-conf /absolute/isolated/incus-conf --incus "$(command -v incus)" --remote macus \
  --report "$PWD/.integration/upgrade-acceptance.json"
```

It runs six transitions in order: adopt (the running pair to the old candidate in the package root), upgrade, rollback, upgrade again, removal and reinstall. Each package change stops the runtime through the server, unloads the server job and then the runtime job, and removes only owned plists: the server plist always, and both for adopt (the old runtime plist names a path outside the package root) and removal. Removal then deletes the opt link and every keg, and requires both jobs unloaded, no plist, a closed gateway port and a released runtime disk.

After every start the runner requires:

- the runtime disks (same files), settings, server credentials and trust, and the client configuration unchanged, and the same gateway certificate;
- the server plist registered for the installed revision, and the runtime plist naming the stable opt path, byte-identical across every transition;
- the kept workload with the same `volatile.uuid` and data;
- the client still trusted without enrolling again, and bearer tokens issued before the first transition still accepted over `/runtime` and `/mcp`.

On the new candidate it also checks product fixes on hardware: `incus query` of gateway trust, `incus config trust list`, `macus --json server config show` with a stored `gateway.json`, and `incus launch` of a throwaway instance (deleted afterwards). The first failure stops the sequence and keeps the state, the package root, the plists and the workload as they are.

## Linux acceptance runner

`Integration/scripts/linux-acceptance.py` (task 11.7) boots Linux workloads through the public gateway of a state started from an installed package. It takes `--state-dir`, `--prefix` (the installed package, for example `ROOT/opt/macus`), `--lock`, `--incus-conf`, `--incus`, `--remote`, `--report`, `--fixture` (default `Integration/fixtures/linux-acceptance.json`) and `--hardware`.

With `--hardware` it stops the runtime and starts it again from the installed package. The guest kernel's boot id must change, and `/1.0` must report a trusted Linux guest and its Incus server. It then creates the fixture's own project (refused if it already exists). If the gateway does not advertise the `projects` API extension, which the standard client requires for `--project` (the case with opsmaru_incus 0.2.8 and earlier, [opsmaru-incus#94](https://github.com/upmaru/opsmaru-incus/issues/94); 0.2.9 advertises it), it records that under `findings` and uses the isolated state's default project, refusing any workload name that already exists. It launches each fixture workload with the standard client: a system container, an OCI container through the fixture's own OCI remote in the isolated client configuration, and a nested virtual machine. Each must reach `Running` and pass the fixture's readiness command, with its expected output, within the fixture's timeout. A workload whose capability (`oci`, `vm`) the runtime does not report is recorded under `skipped` with the reported capabilities, never as a pass. The run succeeds only if every workload booted and passed readiness or was skipped for a capability the fixture requires, and the gateway check ran. Cleanup removes the fixture's OCI remote only if this run added it.

Boot, readiness, gateway (HTTP) and capability evidence are recorded separately under `evidence`. On success the workloads, the project and the OCI remote are removed. On failure they, the state and the server logs are kept.

## Integration acceptance

Install a standard native Incus client separately, or point `--incus` at a verified local binary. The runtime has no client dependency. The runner configures a standard `unix:` remote in an isolated client directory, because macOS clients have no implicit local server. It creates uniquely named workloads/remotes and removes workloads on success; failures preserve instances and diagnostics.

Configure dedicated read-only and writable share fixtures before creating the test runtime. Use only disposable directories: the runner writes uniquely named files and removes those files afterward. For example, create `.integration/share-fixtures/readonly` and `writable`, allow the privileged test container to access them with mode 0777, and add these entries to the prepared configuration using absolute paths:

```json
"shares": [
  {"name": "readonly", "path": "/absolute/project/.integration/share-fixtures/readonly", "read_only": true},
  {"name": "writable", "path": "/absolute/project/.integration/share-fixtures/writable", "read_only": false}
]
```

The ready-runtime test exercises an ordinary unprivileged system container, versioned `docker.io/library/alpine:3.23` OCI boot, exec/WebSocket, outbound networking, persistence across an outer restart, stopped-state disk growth verified inside the guest, cached OCI image reuse after restart, and nested VM guest-agent execution where supported. The nested VM explicitly disables Secure Boot because the selected Alpine ARM64 firmware provides the unsigned AAVMF pair, consistent with the v1 scope. A separate privileged container verifies the underlying VZ read-only and writable shares through standard Incus disk devices; this isolates share semantics from unprivileged UID mapping. Configure shares explicitly; no home directory is exposed by default.

```sh
python3 Integration/scripts/acceptance.py \
  --state-dir "$PWD/.integration/state" --incus /absolute/path/to/incus \
  --report .integration/zfs-acceptance.json
```

The opt-in relay regression first holds 80 incomplete Incus requests open while probing control status, guest health and normal Incus API requests. It then leaves one stream of 400 pipelined `/1.0` responses unread for 10 seconds. During that time, new and existing Incus connections, runtime status and guest health must each answer within 1 second, and the stalled stream must then drain completely. Pass `--export-image FINGERPRINT` to also record export throughput for a local image. Run it against an already ready isolated runtime before workload acceptance:

```sh
python3 Integration/scripts/relay-stress.py \
  --state-dir "$PWD/.integration/state" --report .integration/relay-stress.json
```

Host relays use nonblocking readiness notifications. Virtualization.framework services the whole virtio-vsock device on one serial queue, and that queue blocks while writing guest bytes into any host connection descriptor that is full. A host relay that stops reading one guest connection therefore stalls every vsock connection, including new connection requests and health probes.

The guest bridge serves only a flow-controlled relay on vsock port 8443, and its health reports `flow_relay_version: 1`. Each connection carries DATA, CREDIT and END frames. Each direction has a fixed 256 KiB window, and credit is granted only after bytes reach the local peer. As a result, the host drains every guest descriptor while buffering at most one window per direction. The guest bridge is installed once at first boot, so appliances provisioned with an older payload still serve unframed bytes on 8443 and omit the health field. Macus refuses to become ready for them: start stops such a guest gracefully (never forced; if it does not stop within the shutdown timeout it is reported as still running) and names `macus runtime upgrade`. It deletes no runtime data.

Health also reports the guest's identity once Incus is ready. `guest_contract` is a constant in `bridge.py`, raised only when a host can no longer serve an older guest; 1 covers the flow relay. `payload_revision` and `appliance_id` come from `/etc/macus-guest`, which the seed writes beside the payload because the revision is a hash of the payload. `incus_package` is the installed `incus` package as `apk info -v` reports it, read once in the background so health never runs APK. `storage` comes from `/run/tama-storage-backend` and the root's `/etc/tama-storage` record. A field that is missing or malformed is omitted, never guessed.

The bridge also serves the guest side of the planned exOS connection. The daemon relays its private `exos.sock` to it and reports exOS readiness. The server and the clients do not use it yet.

- Port 8446 carries the same flow-controlled relay to `/run/exos-router/router.sock`. Each stream dials the socket afresh, so a router that is absent only closes that stream, and one that appears later is used without a restart. The daemon opens this port only for a guest whose health reports the same `relay_version`.
- Port 8448 answers `GET /inventory` with the project, instance, volume, network and profile names in Incus. It answers any other request with 404 without contacting Incus. If a read fails it answers 503, never a shorter list. Upgrades read these names.
- Health adds an `exos` object: `relay_version`, `router` (`available` or `unavailable`) and `seed`. A missing router or seed never makes the guest unhealthy. From `relay_version`, `router` and the router's own answer the daemon derives `exos.state` in runtime status and health: `ready`, `starting`, `unavailable` or `incompatible`. It asks the router for [`GET /ready`](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/docs/router.md#readiness).
- Port 8449 takes the exOS seed with `PUT /seed`, at most 64 KiB. It holds public values only, and one unknown field, such as a private key, refuses the whole seed. If it lists `targets`, the host ID has to be one of them, because requests about the policy and the journal are for the host. The bridge checks it at least as strictly as exOS does. A seed equal to the installed one changes nothing. Any other replaces `/var/lib/exos-seed/seed.json`, readable by root, in one step and then restarts `exos.service` once, because systemd hands exOS a copy at each start.
- `seed` in health holds `state` and, for an installed seed, `sha256` (of its bytes) and `reader_key_id`. `state` is `absent`, `installed`, `pending` (installed, but exOS has not restarted with it), `invalid` or `failed`. A helper without this field takes no seed until `macus runtime upgrade` replaces the root.

**Access of exOS to Incus.** No released image has the program for this yet. It is [`exos-incus-access`](https://github.com/upmaru/exos/pull/130), which belongs to exOS, checks the signed list of agent projects and is the only part that changes what exOS may do in Incus.

- Port 8449 also takes that list with `PUT /incus-access`, at most 64 KiB. The bridge hands exactly these bytes to `/run/exos-incus-access/control.sock` and answers with the program's own status code and body. It neither reads nor changes the list. If the program gives no answer within 30 seconds, the bridge answers 503 with `access_unavailable`, or `access_absent` for an image without the program.
- Health adds `incus_access` to `exos`: the program's status as it reports it, with the names of projects and the fingerprint of the certificate. The bridge asks for it once a minute and after each list. It adds four states itself: `absent` (systemd knows no `exos-incus-access.service`), `waiting` while there is no seed, because the program does not run then, `unavailable` if the program does not answer, and `unknown` before the first check. While the program does not answer, the bridge asks every 5 seconds. None of this makes the guest unhealthy.
- `GET /incus-access` on port 8449 asks the program at that moment and gives the same object.
- The daemon passes `PUT /exos/incus-access` on its private `runtime.sock` to port 8449. It refuses a list that is too long, and every list while the runtime is not ready, while an upgrade, a rollback or another operation runs, and for an appliance without the program. `GET /exos/incus-access` gives the full report, always a new one. The gateway publishes neither. Runtime health, which it does publish, has only `state` and `reason` in `exos_incus_access`, made from fixed words.

**The baseline of exOS.** No released image takes it yet, so the server sends none there. It is the most that agents can ever get from exOS. `/var/lib/exos-policy` is [exOS's directory](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/openspec/changes/deliver-deployment-policy/design.md#2-the-directory) for it, and the image makes it.

- Port 8449 takes it with `PUT /policy`, at most 256 KiB and one JSON object. The bridge checks nothing else, because exOS does. It writes the exact bytes to a temporary file in the same directory, gives that to `root` and the group `exos` with the mode `0640`, syncs it and renames it to `baseline.json`. A file that already has these bytes, this owner and this mode stays as it is.
- `GET /policy` gives the same answer without a change: `state` (`installed`, `missing` or `unsupported`), `sha256` and `report`. The report is `/run/exos/policy.json`, passed on byte for byte. exOS's own account can write there, so the bridge follows no link and waits for no pipe. What is no JSON object, or longer than 64 KiB, counts as no report.
- **The bridge never restarts exOS for it,** because exOS looks at the file every five seconds. It also needs no seed: on a new root the baseline comes first, so that exOS finds it when it starts with the seed.
- An image without the directory is `unsupported`. The bridge never makes the directory, because the exOS in such an image reads no baseline.
- Neither the baseline nor the report is in health. A log line has only the kind of an error.
- The daemon passes `PUT` and `GET /exos/policy` on its private `runtime.sock` to port 8449. It refuses both while the runtime is not ready and while an upgrade, a rollback, a reset or another operation runs. Before it sends a baseline, it asks the bridge for the state. An earlier bridge answers 404 to that, and the daemon says `unsupported` and sends nothing. It passes an answer on only if it names the bytes that were sent. It never sends a baseline twice. The gateway publishes neither route.
- **In the server, `Macus.ExOS.SeedDelivery` sends it before the seed.** After it has compared the host of the data disk, it calls `Macus.ExOS.BaselineDelivery` at each of its checks. That reads the state and the size of the VM, and `Macus.Store.ExOSBaselines` records what exOS says about the last baseline and decides what to send. At most one is sent in a check, and the next check reads the state first. After a delivery exOS is asked again within 6 seconds.
- The seed waits while it is not known whether the baseline is there. It does not wait for one that the appliance or exOS does not take. With `unsupported` nothing is recorded or sent, and the seed goes as before.
- After `policy_older` or `policy_revision_conflict` the same content gets a revision above `highest_revision`. Any other refusal stays until the content changes, the file is gone or exOS says something else. It also stays while the report is missing, as after each stop of exOS. A report counts only if it is about this host and exactly these bytes.
- **What is new gets into the baseline first, and what the owner no longer wants leaves it last.** exOS refuses every owner grants document with one entry beyond the baseline. `Macus.ExOS.OwnerGrantsDelivery` keeps one record of each document, whoever wrote it, with its state and what it names (`Macus.Store.OwnerGrants`), and `Macus.Store.ExOSBaselines` keeps what the one in exOS names in the baseline until exOS has confirmed owner grants without it. A new project, version or limit gets into the owner grants only while exOS uses the last baseline that Macus made. The two processes wake each other, and each finds its work in the store after a stop.
- **While a baseline is on its way, new things wait and are not refused.** `ExOSBaselines.bounds/1` says under `coming` what it can still bring. `macus mcp client add --allow-changes` then waits up to about 14 seconds, with one look at exOS each second. After that the agreement ends with `policy_baseline_pending`, without a token. `policy_outside_baseline` means a baseline that is in force or refused.
- **An entry of an agent that goes too far is narrowed.** exOS can have one from an earlier data disk. `Macus.ExOS.OwnerGrants.standing/5` compares each entry with the agreement, the agent's projects, the images and the VM in the store, and with the baseline. The narrower entry only takes away. Anything more that the owner wants comes with the next document. `Macus.ExOS.OwnerGrantsDelivery` first records the projects that exOS really has (the event `see`), so Macus signs nothing for an agent with a closed project there. It ends the access with the code `not_in_force` if the store has no agreement for the present route, the agent has no valid token, or exOS has no entry of that agreement, one for somebody else or one without an operation. `Macus.Store.ExOSBaselines.outside/0` says which entries of the owner go beyond the baseline. exOS takes no document of Macus until the owner has corrected those.
- Macus writes one approver entry for each agent project. It records with each document that it sends which of these entries are its own, and takes only those out when a project closes. In a document that Macus did not send, all count as the owner's. `GET /control/exos` lists under `baseline_waiting` what stays in the baseline because such an entry names it. `macus runtime status --json` has the same under `exos_identity`.

**State of exOS on the data disk.** No released image has this yet. An image that keeps it there has the file `/etc/macus-exos-state` and runs `tama-storage.sh exos` in a unit of its own, `tama-exos-state.service`. Without that file the guest behaves as described above, and health adds only `exos.state` with the value `absent`.

- The file has one line `NAME USER-ID VERSION` for each directory: `exos`, `keys` with the number 0, and one for each provider, whose name starts with `exos-`. The step mounts `tama-data/exos/NAME` at `/var/lib/NAME`, and `keys` at `/var/lib/tama-exos`.
- The property `tama:exos-state` of `tama-data` records each name with its highest version (`exos=1,keys=1`). A name in it without a dataset is refused as `state_missing` and never made again.
- The property `tama:exos-host` of `tama-data` holds the host ID of the seed. The step writes it before it makes any state, so there is no state without a host, and it never changes. With a seed for another host the step refuses with `other_host` and exOS does not start, because exOS would end its policy for good. A seed that is missing, damaged or without a valid host names no other host, so the reason is `mount_failed` then. exOS does not start either.
- The step checks everything before it changes anything. Its result is in `/run/tama-exos-state`. It never affects the storage of Incus.
- A problem with one provider leaves only that provider without its directory. Health names it in `refused_providers` with the reason, from the line `refused=` of the result. It is tried again at the next start or seed, because a retry would restart exOS.
- Health adds to `exos`: `state` (`ready`, `absent`, or `refused` with a `reason`), `image_versions`, `state_versions`, `refused_providers` if there is one, and `checkpoint_key`. The last one holds `state` (`present`, `absent` or `damaged`) and `public_key`, read from `/run/tama-exos/checkpoint.pub`. `damaged` means that `exos-checkpoint-key.service` ended with status 65. The helper never opens the private key.
- Health adds `host_id` to `seed`: that property, or `null` for a data disk without one, and for ext4, where exOS never has state. It is missing if the pool cannot be read or has state without a host, and in an image that keeps the state elsewhere. The Mac then sends no seed. The helper reads it at its start, after each restart of exOS and every minute. It refuses a seed for another host with 409 and `other_host`, and changes nothing.
- The dataset `keys` holds the private key that signs the checkpoints of exOS's journal. It is on the data disk so that it survives a new root. So `runtime/data.raw` and each later copy of it (`data.raw` in a backup or in `backups/<id>/failed/`) contain it unencrypted. The state directory and the backups are private to their owner (0700), but a program of the owner can read them. No interface returns the key. It is not the key in `server/exos-signing.key`, with which the server signs its requests to exOS.
- After a new seed the helper restarts `tama-exos.target`, which has to hold the state step, the key step, exOS and its providers. A refused state or a damaged key does not make the seed fail. After `no_space` and `mount_failed` the helper tries again every minute. If exOS then does not start although the state is ready, the seed becomes `pending`, and the Mac sends it again.

The daemon passes `PUT /exos/seed` on its private `runtime.sock` to port 8449 and reports `seed` as `exos_seed` in runtime health. The gateway publishes no route for it. In the server, `Macus.ExOS.SeedDelivery` reads health every 30 seconds and sends the seed when the appliance reports another one. It starts only when `config :macus, Macus.ExOS.SeedDelivery, seed: {module, function, args}` names a source of the seed's values, as a release does with `Macus.ExOS.Identity`. Neither the seed nor a part of it is logged.

Before the daemon sends a seed, it compares `image_versions` in health with `exos_state_versions` of the image's catalog entry, or of the manifest its root was made from if the root is older than the installed package. It then raises `state_versions` in `runtime/storage-identity.json` to them and syncs it to disk. If the versions differ, the record cannot be written, or an upgrade or another operation runs, it sends nothing. An image without `/etc/macus-exos-state` has no versions on either side and leaves the record as it is.

**The list of agent projects in the server.** `Macus.Store.ExOSAccess` keeps each list and each certificate of exOS as a record with its events. It compares the full report of the VM with the projects that the owner named, and says which list the VM should have. The number of a list rises only if the projects, the generation or the revoked certificates change, so a start of the VM makes no record. `Macus.Incus.Access.List` signs a list for one start of the VM, with the key that signs requests. `server/test/fixtures/access-list-v1.json` is exOS's test vector. `Macus.Incus.Access.Delivery` asks for the full report every 30 seconds and sends the list if it is not in force. It names the same host and gateway as the exOS seed and uses the same signing key, but does not need the reader key. In a release it waits until `Macus.ExOS.SeedDelivery` has found that the data disk has this Mac's host ID or none. For the disk of another installation, or an appliance that cannot name the host of its disk, it asks, records and sends nothing. So no installation sends a list before an image reports its host.

**Which agent has which project.** `Macus.Access.Members` keeps that, `Macus.Access.Projects` changes it for the owner, and `Macus.Access.Requests` keeps what agents asked for. `Macus.Access.Opening` carries out an answer, but no command of the owner gives one yet. `macus mcp client remove` takes the agent out of all its projects.
- `Macus.MCP.ProjectRequest` is the operation `macus_project_request`, with which an agent asks. It exists on the exOS route alone, so no agent of an installed Macus is offered it. It is not in `docs/mcp-operations.md`, because it is in no operation document.
- `Macus.Access.Grants.scope/0` reads the projects of each agent. Each function that writes or compares projects in a grant uses it, so an agent never gets one that the owner did not give to it.
- An agreement to changes stays without a project. It is then in the store alone, and the next project brings it to exOS.
- `macus mcp client list` shows the projects of each agent in `projects`. An upgraded store keeps its projects, and none of its agents has one.
- A repository address is in no event, log or printed record. It can be private.

**Making an agent project in Incus.** `Macus.Incus.Project` makes the project of a record that is `opening`, with its mark, number, profile and images, and takes it away after a cancelled opening. `Macus.Access.Opening` calls it.
- It looks before each request and after it, so it can go on after a stop at any point. Between two requests it checks that the opening was not cancelled.
- A project of the same name without the mark `user.macus.agent-project`, or with another number, is not touched.
- `Macus.Access.Images.allowed/0` names the images. Incus copies them from another of its projects. No image server is asked.
- It deletes only what Macus made, and only if nothing else is in the project. It never uses `force`.
- Incus gets the name and the number of a project, and never its repository address.

**Opening an agent project.** `Macus.Access.Opening` is one process that goes through the order of [design decision 4](../openspec/changes/add-agent-repo-projects/design.md#4-opening-a-project). It starts after the owner's yes is in the store, looks again after one second, then less and less often up to 30 seconds, and goes one step further each time.
- `agent_projects.step` says what is there already: nothing, `made` (the project in Incus) or `covered` (the certificate covers it). `Macus.Access.Projects.list/1` follows from it: the list for the certificate has a project from `made` on, and the baseline and the owner grants have it from `covered` on. The three processes that send these documents stayed as they were.
- A project is `covered` and then `active` only with a fresh report of the VM that has the present list and covers the project. So a new start of the VM in between makes it wait.
- Until it is `active`, Macus sends no create for it, and answers `project_not_ready` to the agent that is to have it. Other agents get what exOS says.
- It ends by itself if Incus has somebody else's project of that name, or if no agent of it has a valid token any more. In the first case each agent's request waits for the owner again, and `Opening.name/2` chooses another name. That is possible because Macus never made the project. Once it made one, the name is final.
- A cancelled opening leaves Incus only after the owner grants, the baseline and the list for the certificate no longer have it.
- `Opening.status/1` says what each opening waits for (`incus`, `certificate`, `baseline` or `exos`) and which step in Incus did not succeed.
- On the direct path everything but the owner grants is made. The switch brings those.

**What a project of the owner lacks.** Incus gives a new project an empty profile, so agents could create nothing useful there. When the owner names projects with `macus mcp client projects`, `Macus.Incus.Profile` reads each one and its profile `default`, and the answer has `checks` for those that are not ready.
- It shows the commands for a missing disk or network. The owner runs them. Macus never changes the profile.
- It names settings and devices that the baseline does not allow, and `restricted.images.servers` if a restricted project has a value there. Incus then refuses every create from an image in the project, whatever is on the list. It never shows a value.
- It reads for at most 5 seconds and then finishes the project that it is at. Without an answer of Incus the state is `unknown`, and the projects are named all the same.
- It does not judge the size of the disk. Without a size in the profile, exOS refuses each create that does not name one itself. The check shows no command for that, because Incus applies a new size in a profile at once to the instances that use it.

**Closing an agent project.** There are two commands, which are not in the help before the switch is published:
- `macus mcp client projects` names the projects that the owner made themselves, and closes their others. It never closes one that Macus made. If it names one, the server refuses and changes nothing.
- `macus mcp project close PROJECT` closes exactly one of either kind. The command reads its number and revision first and sends them, so the server refuses if the project was changed or closed meanwhile. If Macus is still opening the project, this cancels the opening. There is no `--json` form yet.

The answer says `cancelled` from the event that the store recorded, not from what the command read before. A project can become `active` in between, and its revision stays the same. After a cancelled opening `Macus.Access.Closing` wakes `Macus.Access.Opening`, which takes the project out of Incus later, and only if nothing but Macus's own things are in it.

`Macus.Access.Closing` records the shorter list of projects and starts both deliveries at once: the list to the VM and the grants to exOS. Neither waits for the other. A project counts as closed when the VM has confirmed a list without it and exOS has confirmed grants without it. Until then `closing` in the answers of the private routes `/control/agent-projects` and `/control/agent-clients` names it with `waiting_for` (`incus`, `exos` or both).
- What is outstanding follows from the records, so it survives a restart: a project in a list that the VM may still have, or in a grant that exOS has not confirmed to be narrower. Until exOS confirms, the server signs no request for the agents concerned.
- An agent with other projects keeps its grants there. The event `narrow` takes only the closed project out of its record, after exOS has confirmed.
- The request waits up to 10 seconds. If the daemon says that the runtime is off, Incus has nothing to confirm. After the next start the VM gets only the new list.
- Before the first switch exOS has access to nothing, so closing waits for nobody. On the direct route no project is reported as closed, because agents reach all of them there without exOS.

**What the owner sees, and another certificate.** `Macus.Incus.Access` asks the daemon for the full report at that moment and turns it into fixed texts for the private route `GET /control/exos-incus-access`. A project, a reason or a field that Macus does not know never gets through. `macus runtime status` prints the problems, and `macus doctor` the rest too. Both print nothing on a Macus that gives exOS no access.
- The owner report, replacement, agent access and switch use the same host comparison as delivery. If the host is unknown or different, the server uses no guest report. A stopped runtime allows the owner to record a request locally.
- The certificate's `confirm` event records `after_revision`. Incus must confirm a later list revoking its fingerprint. A previous revocation cannot count again after a restore.
- `waiting` and `unavailable` are problems only after a minute. `Macus.Incus.Access.Delivery` remembers since when each of its checks has found the same.
- `project_access` of an agent is `working` only where the policy of exOS and its certificate both allow it. The switch to exOS needs the certificate to cover every project (`incus_access`), and names `incus_connection` where no source of the seed is set.
- `POST /control/exos-incus-certificate/replace` with `confirm` records the request, starts the delivery and waits up to a minute. Only the owner's request raises the generation. While a replacement is outstanding, a second one changes nothing, except if the present list is in force and the VM only has damaged files. The new certificate was then lost before Macus saw it. `Macus.Store.ExOSReplacement` records that request.

`sh Integration/scripts/check-exos-access-list.sh EXOS_CHECKOUT` is opt-in. It hands lists and a seed made by Macus to exOS's own check, from a source checkout whose dependencies are already fetched. It downloads nothing and uses no VM and no Incus.

Like the Incus relay, a failed listener on 8446, 8448 or 8449 ends the helper so that it is restarted.

The daemon records what it observes from each ready guest in two files beside the disks, so they move with them; it is their only writer. `runtime/guest-record.json` holds the guest contract, payload revision, appliance ID, Incus package and its source, the versions of the exOS state in the image if it has any, and the Macus package that observed them. Each ready replaces every field with what health reports, so a restored backup or an older guest cannot leave a stale value. The Incus package comes from health, or, when health lacks it, from the state's catalog entry if this package knows it and it is a prebuilt appliance verified against its package manifest at first boot; `server_version` is never used. A guest that answers health without the flow relay is recorded as contract 0. `runtime/storage-identity.json` holds the ZFS pool GUID and layout from a ready guest in phase `ready`, and is never replaced by a different GUID. It also holds `state_versions`, the highest versions of the exOS state that may have changed the data disk, and `state_versions_unknown` after the record was lost or damaged, until the guest reports the record of the pool. `runtime/data-disk-new` marks a data disk whose identity was not recorded yet. Before booting, the daemon refuses a state whose recorded contract is below the minimum it serves, so `macus start` and `restart` fail with `conflict` without booting it; an unreadable or missing record is unknown and the guest is booted and probed. `runtime status` and `start` report `upgrade_available` when the recorded appliance or payload differs from the installed one.

The daemon also holds the upgrade, rollback and backup engine, exposed as `POST /runtime/upgrade/plan`, `POST /runtime/upgrade`, `POST /runtime/upgrade/rollback`, `GET /runtime/backups` and `POST /runtime/backups/prune`, through the server's matching `/runtime` routes and as `macus runtime upgrade` and `macus runtime backups`. Planning (`RuntimeService.upgradePlan`) is read-only. A state is current when its catalog ID and recorded payload revision both match the installed package. Otherwise the plan:
- classifies the upgrade by full Incus package (exactly equal is reversible; newer or unknown is migrating; older, or equal in value but not in text, is refused);
- compares `exos_state_versions` of the catalog entry with the state versions of the data disk, name by name: a higher one makes the upgrade migrating, a lower one refuses it, and a name that only one side has changes nothing. If the versions of the data disk are unknown, the upgrade is migrating. `data_copy_reasons` says which of these applies. A damaged `storage-identity.json` counts as a missing one, and a missing one as unknown unless `data-disk-new` is there;
- names the pool from `storage-identity.json` or, for an older guest, the last `TAMA_STORAGE_ZFS_READY` line in `serial.log`, refusing ext4 or a state with neither;
- requires free space for a fully allocated new root, plus the data disk's allocated size when the volume cannot clone it.

The client stages the cached root and an upgrade seed into `STATE/upgrade-<id>/`. Before anything stops, the daemon checks the staged root's digest against the installed catalog entry and requires the seed ISO to contain exactly the user data this package renders for the planned pool.

Execution (`RuntimeService.upgrade`):
- stops a running guest gracefully only; a timeout moves nothing;
- writes `STATE/upgrade.pending` with every file's device and inode;
- creates `STATE/backups/<id>/` (the staging ID while it still sorts after every backup, otherwise a newer one) and, for a migrating upgrade, clones the data disk there with `clonefile(2)`;
- grows the staged root and renames the old root, firmware store and seed into the backup and the staged root and seed into `runtime/`;
- boots under the `upgrade` operation, with the relay closed and force stop refused until commit;
- requires a compatible guest reporting the same pool, then commits by recording the guest, writing `backup.json`, and removing the staging directory and the intent.

The inventory check takes the names from the guest helper on port 8448. A guest without that port, and the wait for running operations, are read from Incus through an internal relay stream (a socket pair joined to the guest by the same flow-controlled relay). Both work while the relay is closed to clients:
- before the stop, Incus is closed to clients (new streams refused, open ones ended) until the upgrade ends, running task operations are waited for, and a ready runtime's instances, default-pool volumes (without `image` volumes), managed networks and profiles are read per project; failing to read them refuses the upgrade with nothing changed;
- after readiness, the new root must serve the same reads, and every earlier name must still be listed (new names are allowed);
- a runtime that was not ready is not booted to take an inventory, so its comparison is skipped and the result says so;
- both inventories are kept in the backup as `inventory-before.json` and `inventory-after.json`.

Any failure after the intent stops the new root (graceful, then forced) and restores the previous files by identity. New files go to `backups/<id>/failed/`, and a migrated data disk is replaced by its copy. A daemon that starts with `upgrade.pending` does the same before it accepts anything. An unreadable intent, or a rollback that cannot place a file, preserves everything and refuses runtime changes until it is resolved by hand. Runtime reset never removes backups.

Explicit rollback (`RuntimeService.rollback`) restores a named backup, or the latest one that still holds a root. A root never boots against data at a different Incus package or with exOS state of another version. `backup.json` has the versions of the root's image (`root_exos_state_versions`), and the `storage-identity.json` beside it those of the data copy:
- the root alone is restored when its recorded package is known and equals the current data's, and each state version of its image equals that of the data disk or is not on record. If the record is unknown, only a root without state versions goes back alone;
- otherwise the backup's own data copy is restored with it, or the earliest later backup's copy recorded at the root's package with a known record that fits. The record of the copy is restored with it;
- otherwise rollback is refused. Restoring a data copy requires the discard confirmation and names the copy's time.

Rollback only renames, journaled in `STATE/rollback.pending` by device and inode. The state it replaces becomes a new backup (`operation: rollback`), so nothing is deleted and the rollback can be rolled back. A failed rename is undone at once, and an interrupted rollback is undone at the next daemon start. The runtime is left stopped. `RuntimeService.backups` lists every backup with its allocated size and whether it can be restored now. `pruneBackup` removes one only with confirmation and names the backups that would lose the data copy they depend on.

`macus runtime upgrade` activates the runtime and server jobs without booting, under the bootstrap lock, then plans through the gateway. `--dry-run` stops there. Otherwise it prints the class, the copies and the restart notice, acquires the installed appliance into the shared cache, stages it, and posts the staging ID. A refusal before the upgrade journal, including a failed journal write, removes the staged directory, and so does the client when its request certainly never reached the runtime service. `UpgradeCLITests` drives these commands end to end against a real `RuntimeService` behind the fake gateway, including an upgrade after a refused start.

A fatal listener failure exits the entire guest helper so OpenRC can restart it; transient accept failures retry. Guest health becomes available only after the relay listener starts.

Swift tests run with explicit `--no-parallel` so unrelated subprocess fixture startup does not consume another test's short deadline on CI. Concurrency and cancellation tests still launch their own concurrent work and keep their original timing assertions.

The optional native macOS app (add-native-app) is a separate SwiftPM package in `App/` that depends on this one by path, so the commands above, the Homebrew formula and `install-local.sh` never resolve or build it. Build and test it from that directory:

```sh
cd App
swift build -Xswiftc -warnings-as-errors
swift test --no-parallel -Xswiftc -warnings-as-errors
```

`check.sh` builds, tests and lints it too, and `Integration/scripts/check-app-boundary.sh` checks that `macus` links no UI framework and that the app's targets reference no Virtualization.framework symbol.

Unit tests never boot VMs. `Integration/scripts/check.sh` runs debug/release builds of both packages, Swift tests, strict formatting, shell syntax, Python compilation and guest-listener regression tests. GitHub Actions runs these and pinned OpenSpec strict validation on the `xcode-27` macOS ARM64 runner. Hardware acceptance stays opt-in on a physical supported Mac with the virtualization entitlement; hosted CI success does not establish hardware acceptance.

## ZFS qualification

Fresh appliances provision ZFS when the data disk is blank, the data disk is at least 4 GiB, and guest MemTotal is at least 3670016 KiB. The hardware-qualified host configuration is 4096 MiB RAM. The guest check does not reject every host configuration below 4096 MiB. The exOS LTS image boots Linux 6.18.65 with ZFS 2.4.4. A label alone is not a recognized ext4 appliance; repair and writable mount happen only after a read-only `noload` inspection finds the Incus layout. The appliance does not change Incus-owned workload datasets. Workload reservations are requested through Incus pool configuration. Filesystem creation-time reservations are hardware-measured; zvol refreservation remains none. Mixed workloads were measured on 8–11 GiB data disks, not at the 4 GiB guest floor. A storage failure is logged in `/var/log/tama-storage.log` and readiness stays withheld; do not format or replace the disk to clear it. See the [qualification results](zfs-qualification.md).

A root without a storage identity adopts an existing pool only when its seed carries `/etc/tama-storage/adopt` (`pool_guid=` and `layout=` lines). Only an upgrade seed carries it: `SeedPreparation.prepare`, which builds the shared creation seed, never renders it, and `prepare-appliance.py` renders it only with `--adopt-pool-guid`. The GUID only selects the pool. The guest imports it by GUID from the attached disk without force, and requires the same GUID, that exact backing device, the `zfs-v1` layout marker, an Incus `database` and no `.tama-preseed-pending` or `.tama-preseed-started` marker. Only then does it write `pool-guid`, `layout` and `phase=ready` on the root and remove the record. The pool then gets the owned-pool per-boot checks, and bootstrap starts Incus on the existing database without preseed or `mark-ready`. A failed check exports the pool, writes nothing to the root and fails start with `code=storage_adoption_refused`; the record stays for inspection. A root that already has an identity ignores the record, and a record never creates, formats or converts storage. Every qualified root shares one ZFS host identity, so image verification refuses a root that carries `/etc/hostid`.

## Recovery and safety

Keep the state directory private (0700) and sockets/config private (0600). The daemon holds a nonblocking process lock; a second process cannot replace its sockets. Custom symlink roots/endpoints are rejected, while macOS's standard /var and /tmp ancestor aliases are recognized. Darwin limits Unix socket paths to 103 bytes; use a short state path.

After daemon crash, durable configuration is loaded as stopped; readiness is never reused. A boot failure retains disks and a private `serial.log`; inspect it before stopping/retrying. The guest keeps incusd's log in `/var/log/incus/incusd.log` and its stdout/stderr, including Go panics, in `/var/log/incus/incusd.err`. At boot, `tama-incus-guard` (used by bootstrap and `tama-bridge`) restarts a crashed incusd at most twice per boot and copies `incusd| `-prefixed tails of both logs to `serial.log` after `TAMA_INCUSD_CRASHED`; a recovered boot logs `TAMA_INCUSD_RECOVERED`. When restarts are exhausted it emits `stage=failed code=incus_crashed` (or `incus_not_ready` when a live incusd stays unready for 120 s). Start then fails at once with that code, after one automatic guest restart for `incus_crashed`. If storage stop cannot export the pool and incusd's daemon is gone, it terminates processes still holding paths under `/var/lib/incus` (for example an orphaned `dnsmasq`), unmounts incusd's tmpfs mounts there and retries once, logging each step in `/var/log/tama-storage.log`; it never touches Incus datasets or a running incusd. Appliances provisioned before this payload keep their old guest scripts and get none of this guest behaviour. A graceful stop timeout leaves the running guest intact, allowing an explicit forced stop. Do not shrink or replace a live disk. Disk growth and configuration must occur while stopped. The next boot grows a recognized ext4 filesystem or expands the owned ZFS vdev with `zpool online -e`; it does not recreate the pool. A partial create retains its disks for explicit recovery/reset rather than erasing potential data. Reset with DELETE and `confirm=true` only after stopping. It removes `runtime/` (the root and data disks, the firmware store, the boot seed and the records beside the disks), `config.json` and the restart allowance. This destroys all appliance Incus data and, once an image keeps it there, the state of exOS with its signing key and the record of its versions. It keeps `backups/` with their data copies, `server/`, `appliance-cache/` and `serial.log`. Confirmed reset records durable intent before removing files; restart completes interrupted cleanup. Invalid intent or unmarked incomplete state is preserved for explicit recovery.

Guest initialization records persistent pending/started markers on a newly formatted data disk. A failure before preseed begins can retry on reboot. If preseed starts and fails or is interrupted, provisioning refuses to replay it automatically; preserve the disk and inspect diagnostics before explicit recovery/reset. Reused disks without pending initialization keep their existing Incus configuration, including custom pool names.

Do not replace root disks by hand to upgrade Incus or the guest; use `macus runtime upgrade`, which backs up the disks, checks compatibility and rolls back on failure. Replacing disks by hand stays unsupported. The user-facing sequence after a package change is in [Upgrade, rollback and removal](../Packaging/homebrew/README.md#upgrade-rollback-and-removal). Local FileVault and account permissions are the v1 host security basis; no Secure Boot/TPM requirement is imposed.

Human CLI presentation uses the exact Noora 0.57.5 SwiftPM release, locked in
`Package.resolved`. Its library links Rainbow 4.2.2, Logging 1.16.0 and Path
0.3.8. SwiftPM also resolves ArgumentParser 1.8.2 for Noora's example executable;
Macus does not link it or replace its parser. Strict Swift 6 debug and release
builds (`-warnings-as-errors`, Xcode Swift 6.4 toolchain) passed during integration.
Always inject Macus's signal-neutral terminal and stream pipelines into Noora.
