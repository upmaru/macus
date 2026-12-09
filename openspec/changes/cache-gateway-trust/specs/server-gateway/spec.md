# Spec Delta

## ADDED Requirements

### Requirement: Gateway trust lookup without per-request reads

The gateway SHALL answer per-request and per-recheck client-certificate trust from an in-memory snapshot of its trust store that only its trust process writes. While the store is unchanged, a lookup SHALL NOT read or decode the trust files or check the gateway directory's ancestors. It SHALL check only the metadata of the gateway directory and of each trust file. Any change to a trust file's identity, type, size, mode, owner or modification or change time, a change to the gateway directory's identity, type, mode or owner, or a trust file changed within the second its snapshot was taken, SHALL reload the snapshot with the full owner-private path checks and validation before the lookup is answered. A store that is unsafe, oversized or malformed after a reload SHALL trust no certificate. A change the gateway makes to its trust store SHALL replace the snapshot before that change is reported complete, so a removed certificate is refused on the next request and its open streams end within the documented revocation bound. The ancestors of the gateway directory SHALL be checked when a store is first loaded after start, on every reload, and at least every 30 seconds. A lookup that cannot obtain a current snapshot SHALL trust no certificate for that lookup.

#### Scenario: Unchanged store

- **WHEN** a trusted client sends requests while its streams are rechecked and the trust store does not change
- **THEN** the requests are authorized without reading or decoding the trust files or checking the directory ancestors

#### Scenario: Certificate removed through the gateway

- **WHEN** the owner removes a client certificate with `incus config trust remove`
- **THEN** the next request with that certificate is refused, and its open streams end within the revocation bound

#### Scenario: Trust file edited by hand

- **WHEN** the owner removes a certificate from a trust file with an editor, even in place and within the same second as the last read
- **THEN** the next request with that certificate is refused

#### Scenario: Trust file made unsafe

- **WHEN** a trust file is made readable by others, or replaced by a symbolic link, after it was loaded
- **THEN** the next lookup reloads it and no certificate is trusted until the store is safe again

#### Scenario: Ancestor made unsafe

- **WHEN** a directory above the gateway directory is made writable by another user after the store was loaded
- **THEN** no certificate is trusted within 30 seconds

### Requirement: Measured gateway trust lookups

Every gateway trust lookup SHALL emit telemetry with its duration, whether it was answered from the snapshot or reloaded, and whether a certificate was trusted. A lookup that takes more than 250 milliseconds SHALL be logged with its duration. Neither the telemetry nor the log SHALL contain a certificate, fingerprint, trust entry or path.

#### Scenario: Slow reload

- **WHEN** a lookup has to reload the trust store and the reload takes more than 250 milliseconds
- **THEN** one warning records the lookup's duration and that it reloaded, without identifying the certificate
