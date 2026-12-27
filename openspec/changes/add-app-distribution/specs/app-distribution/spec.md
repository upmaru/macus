# Spec Delta

## ADDED Requirements

### Requirement: Verified product assembly

Macus SHALL pin the `upmaru/opsmaru-desktop` version, revision and archive digest separately from its paired runtime. It SHALL verify the target, declared resources, OS minimum and contract compatibility before signing. Product updates MUST NOT independently replace the desktop inside a registered bundle.

#### Scenario: Compatible input

- **WHEN** the release assembles a verified desktop with a compatible helper and gateway
- **THEN** Macus records both revisions and delivers the same signed and notarized bundle through the DMG and cask without requiring a Rust toolchain

#### Scenario: Incompatible input

- **WHEN** the digest, target, resources or supported versions fail verification
- **THEN** assembly stops before signing or publication and the previous compatible release remains available

### Requirement: Two installation routes

Macus SHALL be installable through the Homebrew formula, which installs the headless runtime, or through `Macus.app`, distributed as a DMG and as a Homebrew cask, which carries the verified desktop and a Swift helper and server built from one Macus revision. Either route alone SHALL provide a working runtime and its command line, and neither SHALL require the other.

#### Scenario: DMG only

- **WHEN** a user without Homebrew drags `Macus.app` from the DMG into Applications and sets up Macus from the application
- **THEN** the runtime is ready and serves the gateway, with no Homebrew, source checkout or other installer involved

#### Scenario: Formula only

- **WHEN** a user installs only the Homebrew formula
- **THEN** every `macus` command works and no application is installed or needed

#### Scenario: Same application from the cask

- **WHEN** the cask is installed
- **THEN** it installs the same notarized `Macus.app` as the DMG, verified against the DMG's recorded SHA-256

### Requirement: Signed and notarized application

A published `Macus.app` and its DMG SHALL be signed with Upmaru's Developer ID Application identity with the hardened runtime and a secure timestamp, notarized and stapled. Every executable and library in the bundle, including the server release's ERTS and native libraries, SHALL be signed by the same team. The runtime executable SHALL carry `com.apple.security.virtualization`; any other entitlement SHALL be limited to what a component is shown to need. Signing and update keys MUST exist only as CI secrets, and a build signed any other way MUST NOT be published.

#### Scenario: Gatekeeper on a clean Mac

- **WHEN** the DMG is downloaded on a Mac that has never run Macus and the application is opened
- **THEN** Gatekeeper accepts it without the user overriding security settings

#### Scenario: Development build

- **WHEN** the application is built without the release identity
- **THEN** it is ad-hoc signed, labelled as a development build and never published

### Requirement: Bundled runtime

`Macus.app` SHALL contain the `macus` executable and its paired server release in a fixed layout inside the bundle, with the same build identity checks as any installation, and the executable SHALL report its own identity, not the application's. Copying the application into Applications MUST NOT register services, create state or start anything.

#### Scenario: Passive copy

- **WHEN** the application is copied into Applications and not opened
- **THEN** no launchd job, state directory or process exists because of it

#### Scenario: Nested identity

- **WHEN** the bundled `macus` reports its build identity
- **THEN** it reports the runtime's version and source revision, which match the bundled release's

### Requirement: Runtime actions from the application

The application SHALL perform runtime actions only by running its own bundled `macus`, after an explicit owner action. The actions are setting up the runtime, installing an update, linking the command line tool, removing the services and enrolling the application. The application SHALL offer all of them except enrollment only for the default state and only from `/Applications` or `~/Applications`, not translocated and not on a disk image. Enrollment SHALL be limited to issuing, and revoking when unredeemed, a token with the `incus` scope bound to the application's own certificate, for the state the application observes. It registers no job, so it SHALL NOT require a stable location. The application process MUST NOT use Virtualization.framework or open the private runtime or Incus sockets, and MUST NOT run any other installation's `macus` or `incus`.

#### Scenario: Running from the disk image

- **WHEN** the owner opens the application directly from the mounted DMG
- **THEN** it offers no runtime action other than enrollment and explains that it must be moved to Applications first

#### Scenario: Enrollment for the observed state

- **WHEN** the owner connects the application to workloads while it observes a state other than the default one
- **THEN** the bundled `macus` asks that state's server for one `incus` token bound to the application's certificate, and no service, job or other state changes

#### Scenario: Setup

- **WHEN** the owner chooses to set up Macus in an application in Applications and no installation serves the default state
- **THEN** the application runs its bundled `macus start --without-client` and shows its progress, and the registered jobs name the bundled executable

#### Scenario: Setup without an Incus client

- **WHEN** setup runs on a Mac with no Incus command line client
- **THEN** the runtime becomes ready without one, and the application reports that no Incus remote was configured and how to add one

#### Scenario: Quit after setup

- **WHEN** the application is quit after setup
- **THEN** the runtime, the server and the instances keep running

### Requirement: Client tools left to the owner

Every setup plan and every start that the application runs SHALL use `--without-client`: at setup, on a retry, when registering a moved copy and after an update. This SHALL NOT depend on what is on the PATH or on how the runtime was first set up. The application SHALL NOT install, connect or change the Incus or Docker command line clients. After setup it SHALL say that it did not connect the `incus` command and name `macus client setup`. After an update it SHALL say that it left the `incus` and Docker settings as they were and name `macus docker setup` for the case that Docker does not answer.

#### Scenario: Incus client on the PATH

- **WHEN** the owner sets up Macus from the application on a Mac with an `incus` executable on the PATH
- **THEN** the plan and the start have the same arguments as without one, and no Incus remote is added

#### Scenario: Incus client installed after setup

- **WHEN** the owner installs `incus` after setup and then confirms an update
- **THEN** the runtime starts again from the new bundle and no Incus remote is added

#### Scenario: Earlier client configuration

- **WHEN** the owner connected `incus` and Docker with `macus client setup` and `macus docker setup` and then confirms an update
- **THEN** the configuration of both clients is byte for byte the same afterwards, and Docker's recorded choices, engine and containers are kept

#### Scenario: Docker needs a repair after an update

- **WHEN** the Docker engine did not come up after an update, or the new version needs a change to Macus's Docker projects
- **THEN** the application changes nothing in Docker, and `macus docker setup` repairs it

### Requirement: Application updates

The application SHALL check a signed update feed over HTTPS and SHALL accept only updates signed with the release's EdDSA key and newer than itself. When its bundled runtime is registered, it MUST NOT install an update without the owner's confirmation, which SHALL state that the runtime and its instances stop. A confirmed update SHALL stop the runtime gracefully and unregister its jobs with the current bundled `macus`, keeping all data, then replace the bundle and start the runtime again with the new bundled `macus`, which registers its jobs for the new revision. The restart SHALL use `--without-client` as setup does, whatever is on the PATH. An appliance upgrade, when the new runtime requires one, SHALL remain a separate confirmed action.

#### Scenario: Update with a running runtime

- **WHEN** an update is available while the bundled runtime runs instances and the owner confirms it
- **THEN** the runtime stops gracefully, the new bundle replaces the old one, and the runtime starts again from the new bundle with its data unchanged

#### Scenario: Update without an Incus client

- **WHEN** a confirmed update runs on a Mac with no Incus client and no Homebrew
- **THEN** the runtime starts again from the new bundle without a client instead of failing preflight

#### Scenario: Update declined

- **WHEN** the owner postpones an update
- **THEN** the runtime keeps running from the current bundle and nothing is replaced

#### Scenario: Appliance upgrade required

- **WHEN** the new runtime refuses to boot the existing state until its appliance is upgraded
- **THEN** the application reports it and offers `macus runtime upgrade` as its own confirmed action, without running it

#### Scenario: Tampered update

- **WHEN** an update's signature does not verify against the embedded key
- **THEN** it is not installed and the current bundle is unchanged

### Requirement: Command line tool link

The application SHALL offer an explicit action that links its bundled `macus` into a directory on the PATH: `/usr/local/bin` after a macOS administrator prompt, or a user directory when the owner declines. It MUST NOT replace an existing file and SHALL refuse, naming it, when another `macus` resolves first on the PATH.

#### Scenario: Homebrew macus present

- **WHEN** the owner asks to install the command line tool while Homebrew's `macus` is on the PATH
- **THEN** no link is created and the application names the Homebrew executable

### Requirement: Coexisting installations

The executable registered for a state SHALL decide which installation serves it. An application whose default state is served by another installation SHALL act only as a client of that runtime, offer no runtime action for it other than its own enrollment and name the installation that serves it. Moving a state from one installation to another SHALL be explicit and SHALL preserve state, data, gateway trust and Incus remotes.

#### Scenario: Formula already serves the state

- **WHEN** the application starts on a Mac where the Homebrew formula's runtime serves the default state
- **THEN** the application connects to that runtime through the gateway and offers no setup, update restart or removal for it

#### Scenario: Moved application

- **WHEN** the registered jobs name a `macus` inside an application bundle path where no file exists
- **THEN** the application reports it and offers to register this copy. After the owner confirms, it removes the stale services with `macus services remove --stale`, which stops a still-running runtime gracefully first, and then sets up from this copy

#### Scenario: Another live copy

- **WHEN** the registered jobs name a `macus` in another copy of `Macus.app` that still exists
- **THEN** the application names that copy, offers no runtime action other than enrollment, and says to remove the services from it

### Requirement: Service removal from the application

The application SHALL offer an explicit action that removes the services registered for its bundled runtime and its own command line link, while keeping the state directory, appliance data, gateway trust and Incus remotes. The cask's uninstall step SHALL remove services the same way, by running the bundled `macus services remove`, and MUST NOT unload jobs by label.

#### Scenario: Cask uninstalled beside the formula

- **WHEN** the cask is uninstalled while the formula's runtime serves the default state
- **THEN** the formula's jobs and runtime are unchanged

### Requirement: Distribution evidence

The release workflow SHALL record, for each published application, the source revision, the DMG's SHA-256, the notarization submission result and the stapling and Gatekeeper checks. Publication of the DMG, the update feed or the cask SHALL happen only for a release the owner authorizes, and the cask SHALL carry the measured SHA-256. Hardware acceptance of the DMG route SHALL be opt-in, use isolated state and be recorded apart from build and notarization success.

#### Scenario: Notarization fails

- **WHEN** the notary service rejects a submission
- **THEN** nothing is published and the workflow keeps the notary log
