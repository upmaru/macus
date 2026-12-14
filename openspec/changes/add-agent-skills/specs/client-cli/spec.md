# Spec Delta

## ADDED Requirements

### Requirement: Skill source commands

The client SHALL provide `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]`, `macus skills sources add NAME --folder MAC_PATH`, `macus skills sources refresh NAME`, `macus skills sources remove NAME`, `macus skills sources list` and `macus skills list [--source NAME] [--limit N] [--cursor TOKEN]`, with human-readable and `--json` output. They SHALL use the private owner-only `STATE/server/control.sock` and SHALL report ExOS's result, including its refusals. `--git` and `--folder` SHALL be mutually exclusive, `--ref`, `--path` and `--allow-private-network` SHALL require `--git`, and an invalid combination SHALL exit 2 before any socket is opened. When ExOS is not reachable the commands SHALL fail with `exos_unavailable` and exit 1.

#### Scenario: Add a repository

- **WHEN** `macus skills sources add team --git https://github.com/example/skills --path skills` is run with ExOS available
- **THEN** the request omits `ref`, ExOS tracks the remote default branch, and Macus prints the pinned commit and skills found and exits 0

#### Scenario: Unresolvable default branch

- **WHEN** ExOS cannot resolve the repository’s default branch
- **THEN** the command reports `ref_unresolved` and exits 1 without guessing a branch

#### Scenario: Both kinds given

- **WHEN** `macus skills sources add team --git https://example.com/s.git --folder ~/skills` is run
- **THEN** it exits 2 with a usage error and contacts no socket

#### Scenario: Before ExOS routing

- **WHEN** any `macus skills` command runs while ExOS is not reachable
- **THEN** it exits 1 with `exos_unavailable` and Macus changes nothing

#### Scenario: Refresh shows changes

- **WHEN** `macus skills sources refresh team --json` is run after the repository changed
- **THEN** the JSON lists skills added, changed and removed with their old and new digests

### Requirement: Page the skill inventory

`macus skills list` SHALL call `skills.list` once per invocation with optional `source`, `limit` (1–50, default 20) and `cursor`. It SHALL print each returned item and any continuation token, preserving `{items, next_cursor}` in JSON. It SHALL NOT scan the version manifest or use ranked search for inventory.

#### Scenario: Continue a filtered listing

- **WHEN** `macus skills list --source team --limit 20 --json` returns a non-null `next_cursor` and the owner supplies it with the same filter
- **THEN** the next page continues in source and name order and the final page returns `next_cursor` null

#### Scenario: Stale page

- **WHEN** ExOS rejects a cursor after a source refresh
- **THEN** Macus reports `invalid_cursor` and exits 1 without silently restarting the listing
