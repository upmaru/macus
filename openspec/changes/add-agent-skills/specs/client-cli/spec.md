# Spec Delta

## ADDED Requirements

### Requirement: Skill source commands

The client SHALL provide `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]`, `macus skills sources add NAME --folder MAC_PATH`, `macus skills sources refresh NAME`, `macus skills sources remove NAME`, `macus skills sources list` and `macus skills list [--source NAME]`, with human-readable and `--json` output. They SHALL use the private owner-only `runtime.sock` and SHALL report ExOS's result, including its refusals. `--git` and `--folder` SHALL be mutually exclusive, and an invalid combination SHALL exit 2 before any socket is opened. When ExOS is not reachable the commands SHALL fail with `exos_unavailable` and exit 1.

#### Scenario: Add a repository

- **WHEN** `macus skills sources add team --git https://github.com/example/skills --path skills` is run with ExOS available
- **THEN** it prints the pinned commit and the skills found, and exits 0

#### Scenario: Both kinds given

- **WHEN** `macus skills sources add team --git https://example.com/s.git --folder ~/skills` is run
- **THEN** it exits 2 with a usage error and contacts no socket

#### Scenario: Before ExOS routing

- **WHEN** any `macus skills` command runs while ExOS is not reachable
- **THEN** it exits 1 with `exos_unavailable` and Macus changes nothing

#### Scenario: Refresh shows changes

- **WHEN** `macus skills sources refresh team --json` is run after the repository changed
- **THEN** the JSON lists skills added, changed and removed with their old and new digests
