# Spec Delta

## ADDED Requirements

### Requirement: Skill sources only from the owner

Macus SHALL run ExOS's `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove` only for owner commands received on the private owner-only `runtime.sock`, and SHALL run them as the owner principal. Macus MUST NOT offer these operations through `/mcp` or through any bearer token, and MUST NOT accept a skill source location from an agent.

#### Scenario: Agent searches for source operations

- **WHEN** an external agent searches `/mcp` for adding a skill source
- **THEN** no `skills.sources.*` mutation appears and executing one by ID is refused

### Requirement: Mac folders as skill sources

For `--folder`, Macus SHALL map the Mac path to a share path with the same rules as Docker bind mounts and agent mounts, and SHALL pass ExOS only the share path. A folder outside every share SHALL be refused with `not_shared` and guidance, without contacting ExOS. Macus MUST NOT read, copy or upload skill files.

#### Scenario: Folder inside a share

- **WHEN** the owner adds `--folder ~/Code/skills` and `~/Code` is shared
- **THEN** ExOS receives the matching share path and reads the folder itself

#### Scenario: Folder outside the shares

- **WHEN** the owner adds `--folder ~/Private/skills` and no share includes it
- **THEN** the command fails with `not_shared`, names how to share the folder, and ExOS is not called

### Requirement: No skill state or delivery in Macus

Macus SHALL keep no skill library, index, catalogue document or skill files, and SHALL NOT write skills into instances by any path. Skills SHALL reach external agents only through ExOS's catalogue in Macus `search` and through ExOS operations in `execute`.

#### Scenario: ExOS unavailable

- **WHEN** an agent tries to install a skill while ExOS is down
- **THEN** the call fails with `exos_unavailable` and Macus does not fall back to writing into the instance
