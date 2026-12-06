# Spec Delta

## ADDED Requirements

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
