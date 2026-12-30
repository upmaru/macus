# Spec Delta

## MODIFIED Requirements

### Requirement: Bundled helper only on an owner action

The app SHALL run only the `macus` executable inside its own bundle, and only after an explicit owner action that needs it. In the first version these are: checking for an installation and showing the plan, setting up and trying again, copying diagnostics, issuing or revoking the app's own enrollment token, adding, listing, removing or issuing an agent's token, showing or answering one waiting request of an agent, and listing, opening, changing or closing the projects of agents. Opening or relaunching the app, following a running setup, and a new or changed request or project SHALL run nothing. After an answer whose result was lost, the app MAY ask once what became of it. The app MUST NOT run another installation's `macus` or `incus`.

#### Scenario: Relaunch during setup

- **WHEN** the owner reopens the app while setup is still running
- **THEN** the app follows the progress file and starts no process.

#### Scenario: Another macus on the PATH

- **WHEN** a Homebrew `macus` is first on the PATH and the owner clicks Set Up
- **THEN** the app runs the `macus` inside its own bundle.

#### Scenario: Project changes while its page is open

- **WHEN** the live channel reports a change of a project whose page is open
- **THEN** the app starts no process until the owner asks to read again.
