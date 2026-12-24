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

### Requirement: Client-bound enrollment token

`macus server trust token issue --client-fingerprint SHA256` SHALL issue a single-use enrollment token with the `incus` scope that only the client certificate with that SHA-256 can redeem. It SHALL accept only 64 lowercase hexadecimal characters. It SHALL take the address and server certificate fingerprint from the endpoint the selected state published, and SHALL refuse `--address` and `--server-certificate` with it. It SHALL write the token only to the new owner-private `--output` file, SHALL revoke the token when that file cannot be written, and MUST NOT print it. Its JSON result SHALL name the client fingerprint and the selected state directory. The JSON result of `macus server trust token revoke` SHALL also name the selected state directory. Without `--client-fingerprint`, issuing SHALL behave as before.

#### Scenario: Bound token issued

- **WHEN** the owner issues a token for a client fingerprint while the state's server is running
- **THEN** the server records one `incus` token bound to that fingerprint, with the published address and server fingerprint, and the result names its ID, output file, client fingerprint and state directory without the token

#### Scenario: Conflicting or malformed options

- **WHEN** the fingerprint is not 64 lowercase hexadecimal characters, or `--address` or `--server-certificate` is also given
- **THEN** the command fails as a usage error before contacting the server or creating a file

#### Scenario: No server

- **WHEN** the selected state has no published endpoint, or its server is not running
- **THEN** the command fails as unavailable, issues nothing and leaves no output file

#### Scenario: Output cannot be written

- **WHEN** the output file cannot be written after the server issued the token
- **THEN** the token is revoked and the command fails without printing it

### Requirement: Service removal

`macus services remove` SHALL stop the selected state's runtime gracefully and unload and delete its two launchd jobs only when they name the executable running the command. Otherwise it SHALL refuse before changing anything and name the registered executable. With `--stale`, it SHALL instead accept jobs of the selected state's own labels whose registered executable is a `macus` inside an application bundle path where no file exists. It SHALL stop the runtime gracefully through the state's control socket before unloading them, and SHALL refuse when that executable exists. It MUST NOT delete the state directory, appliance data, gateway trust, credentials or Incus remotes, and it SHALL succeed without change when no job is registered. A job that launchd reports as stopping SHALL count as registered: the command SHALL wait within its deadline for the job to go, and SHALL keep both property lists until neither job is registered.

#### Scenario: Job still stopping after it is unloaded

- **WHEN** launchd accepts the unloading of a job and still reports it as stopping
- **THEN** the command waits until the job is gone, then continues and succeeds

#### Scenario: Job already stopping

- **WHEN** `macus services remove` runs while an earlier, interrupted removal's jobs are still stopping
- **THEN** it waits for them, removes what remains and succeeds

#### Scenario: Job that does not stop in time

- **WHEN** a job is still stopping when the command's deadline passes
- **THEN** the command fails, keeps both property lists and can be run again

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
