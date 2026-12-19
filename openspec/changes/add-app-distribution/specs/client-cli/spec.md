# Spec Delta

## ADDED Requirements

### Requirement: Service inspection

`macus services inspect --json` SHALL report the selected state directory and which installation, if any, registered services for it. It SHALL inspect both runtime and server jobs and their saved registrations without creating state, starting or stopping processes under management, writing files or contacting runtime endpoints. A successful report SHALL identify the registered runtime executable whenever a registration exists. It MUST NOT authorize a service change.

#### Scenario: No registration

- **WHEN** neither job nor saved registration exists
- **THEN** the result reports `none` and omits the executable

#### Scenario: Registered owner

- **WHEN** the available job and saved registration evidence agrees
- **THEN** the result distinguishes the invoking installation, a different Homebrew installation, another installation and a missing app eligible for stale removal

#### Scenario: Incomplete evidence

- **WHEN** the registration cannot be read, identifies conflicting owners or fails the checks for a missing app
- **THEN** inspection fails without a success result or any change to the services

### Requirement: Service removal

`macus services remove` SHALL stop the selected state's runtime gracefully and unload and delete its two launchd jobs only when they name the executable running the command. Otherwise it SHALL refuse before changing anything and name the registered executable. With `--stale`, it SHALL instead accept jobs of the selected state's own labels whose registered executable is a `macus` inside an application bundle path where no file exists. It SHALL stop the runtime gracefully through the state's control socket before unloading them, and SHALL refuse when that executable exists. It MUST NOT delete the state directory, appliance data, gateway trust, credentials or Incus remotes, and it SHALL succeed without change when no job is registered.

#### Scenario: Another installation's jobs

- **WHEN** `macus services remove` runs from one installation while the state's jobs name another installation's executable
- **THEN** it refuses, names that executable, and the jobs and runtime are unchanged

#### Scenario: Stale registration of a moved application

- **WHEN** `macus services remove --stale` runs while the jobs name `/Applications/Old Macus.app/Contents/Helpers/macus`, which no longer exists, and the runtime started before the move is still running
- **THEN** it stops that runtime gracefully, then unloads and deletes both jobs, keeping all data

#### Scenario: Stale flag with a live executable

- **WHEN** `macus services remove --stale` runs while the jobs name an executable that exists
- **THEN** it refuses, names that executable, and changes nothing

#### Scenario: Data preserved

- **WHEN** the services are removed and `macus start` later runs from any installation
- **THEN** the existing runtime, its instances, gateway trust and Incus remotes are used as they were
