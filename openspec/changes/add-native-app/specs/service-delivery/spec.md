# Spec Delta

## MODIFIED Requirements

### Requirement: SwiftPM delivery

The project SHALL build and test with SwiftPM and strict Swift 6 concurrency, with a package named macus, library product Macus and one minimal macus executable serving daemon and client commands. A separate SwiftPM client MAY remain for compatibility tests during migration. The macus package MUST NOT depend on, resolve or build the application or its dependencies, and user-interface code and its dependencies MUST NOT be linked into the Macus library or the macus executable. Debug/release builds, tests, formatting and warnings-as-errors SHALL be canonical commands and SHALL cover the Swift reference package while retained.

#### Scenario: Clean toolchain build

- **WHEN** the documented build and test commands run on the supported toolchain
- **THEN** they succeed without concurrency diagnostics and produce the Macus library and macus executable

#### Scenario: Application product

- **WHEN** Macus assembles the desktop artifact
- **THEN** the macus executable is unchanged and links no user-interface framework or application dependency

#### Scenario: Headless resolution

- **WHEN** the macus package is resolved and built for installation
- **THEN** no application target is built and no application dependency is resolved or fetched

## ADDED Requirements

### Requirement: Optional application delivery

The native macOS application SHALL be assembled from a verified, versioned Apple Silicon executable and resource archive from `upmaru/opsmaru-desktop` by a documented script and SHALL NOT be installed, required or activated by the package that delivers the macus executable and server. Building, installing or removing the application MUST NOT modify state directories, launchd jobs or gateway trust. Signed and notarized distribution of the application SHALL remain future scope and MUST NOT be claimed.

#### Scenario: Package install

- **WHEN** the Macus package is installed
- **THEN** no application is installed and the runtime is fully usable without one

#### Scenario: Application removed

- **WHEN** the application bundle is deleted
- **THEN** the runtime, services, state and gateway trust are unchanged
