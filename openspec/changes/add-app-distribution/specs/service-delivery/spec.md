# Spec Delta

Builds on the texts of these requirements in `add-elixir-server` (Installation) and `add-runtime-upgrade` (Future scope), which are not yet archived.

## MODIFIED Requirements

### Requirement: Installation

One Macus installation SHALL provide the entitled Swift executable and the matching self-contained Elixir release including its pinned shared dependency. Both SHALL support per-user launchd operation without root privileges. The high-level start command SHALL activate both missing compatible services. Installation alone MUST NOT activate services, initialize credentials/runtime state, boot Linux or install the Incus CLI. Prebuilt packages MUST NOT require host Swift, Elixir or Erlang toolchains. The same two services SHALL remain sufficient; no Opsmaru service SHALL be installed. Installation through the Homebrew formula or from source MUST NOT require a GUI application. `Macus.app` (`app-distribution`) SHALL be an equivalent installation whose runtime is the same executable and release inside the bundle.

#### Scenario: Local installation

- **WHEN** the owner explicitly starts the complete installed package
- **THEN** the authenticated public server and owner-private backend endpoints become available without SSH or a VM CLI

#### Scenario: First high-level start

- **WHEN** start finds no compatible daemon for the selected state
- **THEN** it registers and activates both independently supervised per-user services using stable installed paths and waits for authenticated server availability within the original deadline

#### Scenario: Existing foreground service

- **WHEN** a compatible same-user foreground daemon already serves the selected state
- **THEN** start reuses it without installing a competing Swift agent, activates or reuses the matching gateway, and reports each service ownership

#### Scenario: Runtime from the application bundle

- **WHEN** start runs from the `macus` executable inside `Macus.app`
- **THEN** it uses the bundle's paired server release and registers both jobs naming the bundled executable and release, exactly as for any other installation

### Requirement: Future scope

Automatic appliance upgrade, transparent service exposure, DNS, memory ballooning and sleep migration SHALL remain documented future features. Signed and notarized distribution is delivered for `Macus.app` (`app-distribution`); Developer ID signing of the Homebrew formula's bottles SHALL remain future scope. They MUST NOT block the minimal Incus endpoint or introduce workload orchestration. Explicit, user-requested appliance upgrade is provided by the runtime and is not future scope; package installation and upgrade, including an application update, MUST NOT trigger it.

#### Scenario: Scope review

- **WHEN** an agent workload needs orchestration or cloud placement
- **THEN** those operations remain outside this runtime

#### Scenario: Package upgrade

- **WHEN** the package is upgraded and start is run
- **THEN** no appliance upgrade happens unless the user requests it
