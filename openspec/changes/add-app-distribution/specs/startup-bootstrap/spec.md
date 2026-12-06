# Spec Delta

Builds on the text of this requirement in `add-elixir-server`, which is not yet archived.

## MODIFIED Requirements

### Requirement: One-command first use

`macus start` SHALL verify the complete installed package, acquire and verify the appliance, prepare defaults and local gateway credentials, activate both per-user services, create an absent runtime, provision and boot Linux, and configure the standard Incus client through the public server. Success SHALL require authenticated server availability, live guest/Incus readiness and a successful standard-client check. No separate server install, foreground terminal, source checkout or guest login SHALL be required. With `--without-client`, start SHALL skip Incus client discovery, installation and remote registration, SHALL succeed once both services, the guest and Incus are ready, and SHALL report that no Incus remote was configured and how to configure one; it MUST NOT run Homebrew or change any Incus client configuration.

#### Scenario: Fresh installation

- **WHEN** the installed Macus executable is run with `macus start` on a supported host with internet access and an available Incus client or existing Homebrew
- **THEN** it completes with both services available, a ready runtime and a working named HTTPS Incus remote without another terminal or manual preparation steps

#### Scenario: Guest booted but client failed

- **WHEN** Incus becomes ready but client installation or registration fails
- **THEN** start exits unsuccessfully, identifies the failed stage, and reports that the runtime remains ready so the user can retry safely

#### Scenario: No Incus client and no Homebrew

- **WHEN** `macus start --without-client` runs on a host with neither an Incus client nor Homebrew
- **THEN** it completes with both services and a ready runtime, configures no remote, and names `macus client setup` for later

#### Scenario: Default unchanged

- **WHEN** `macus start` runs without `--without-client` on a host with neither an Incus client nor Homebrew
- **THEN** it fails in preflight as before, before creating a runtime
