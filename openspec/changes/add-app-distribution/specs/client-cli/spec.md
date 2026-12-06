# Spec Delta

## ADDED Requirements

### Requirement: Service removal

`macus services remove` SHALL stop the selected state's runtime gracefully and unload and delete its two launchd jobs only when they name the executable running the command. Otherwise it SHALL refuse before changing anything and name the registered executable. It MUST NOT delete the state directory, appliance data, gateway trust, credentials or Incus remotes, and it SHALL succeed without change when no job is registered.

#### Scenario: Another installation's jobs

- **WHEN** `macus services remove` runs from one installation while the state's jobs name another installation's executable
- **THEN** it refuses, names that executable, and the jobs and runtime are unchanged

#### Scenario: Data preserved

- **WHEN** the services are removed and `macus start` later runs from any installation
- **THEN** the existing runtime, its instances, gateway trust and Incus remotes are used as they were
