# Spec Delta

## ADDED Requirements

### Requirement: Skill library administration

The client SHALL provide `macus skills add PATH... [--replace]`, `macus skills list`, `macus skills show NAME` and `macus skills remove NAME...` as owner-local administration of `<state-dir>/server/skills/`, with human-readable and `--json` output. They SHALL require an existing state directory and MUST NOT start, restart or contact any service, the runtime or Incus. `add` SHALL validate every given folder before storing any, and store all or none of them. Adding a name the library holds with the same digest SHALL report it unchanged. Adding a name the library holds with a different digest SHALL fail with `conflict` unless `--replace` is given. `remove` SHALL remove skills from the library only and MUST NOT change any instance. Output MUST NOT print skill file contents or source paths in `--json` results.

#### Scenario: Add several skills

- **WHEN** `macus skills add ./pdf-forms ./sql-review` is run and both folders are valid
- **THEN** both skills are in the catalog with their digests and the command exits 0 without contacting a service

#### Scenario: One invalid folder

- **WHEN** `macus skills add ./pdf-forms ./broken` is run and `./broken` has no `SKILL.md`
- **THEN** the command exits 1 naming `./broken` and the catalog is unchanged

#### Scenario: Different skill with an existing name

- **WHEN** `macus skills add ./pdf-forms` is run, the library already holds `pdf-forms` with another digest and `--replace` is not given
- **THEN** the command exits 1 with a `conflict` error naming both digests

#### Scenario: Server stopped

- **WHEN** `macus skills list --json` is run while the Macus server is stopped
- **THEN** it lists the catalog from disk and exits 0
