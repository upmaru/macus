# Spec Delta

## ADDED Requirements

### Requirement: Skill sources only from the owner

Macus SHALL run ExOS's `skills.sources.add`, `skills.sources.refresh` and `skills.sources.remove` only for owner commands received on the private owner-only `STATE/server/control.sock`, and SHALL run them as the owner principal. Macus MUST NOT offer these operations through `/mcp` or through any bearer token, and MUST NOT accept a skill source location from an agent.

#### Scenario: Private owner transport

- **WHEN** a different user connects to the control socket or a client requests its routes on the public gateway
- **THEN** the server refuses the request without sending an owner assertion to ExOS.

#### Scenario: Agent searches for source operations

- **WHEN** an external agent searches `/mcp` for adding a skill source
- **THEN** no `skills.sources.*` mutation appears and executing one by ID is refused

### Requirement: Explicit bearer scopes for instance skills

Macus SHALL support `skills.read` and `skills.install` as independent, explicitly issued scopes in `macus server token issue`, token verification and signed gateway assertions. Macus SHALL preserve macus#87’s fixed `delegation` profile, existing credentials and revocation rules. Macus SHALL forward only verified scopes. ExOS SHALL decide source and target access. Macus SHALL allow governed reads of `skills.sources.list` and `skills.list` with `skills.read` and preserve location redaction. No scope SHALL authorize a source mutation through MCP, including in a batch.

#### Scenario: Default client and explicit install credential

- **WHEN** the owner runs `macus mcp client add codex` with macus#87’s default profile
- **THEN** its token has neither skill scope and a host grant alone reveals no install operations

#### Scenario: Explicit install permission

- **WHEN** the owner separately issues a token including `skills.install` and the necessary provisioning scopes and ExOS grants only source `team`
- **THEN** the agent can discover and request approved installs only from `team`

#### Scenario: Read access alone

- **WHEN** a non-owner with only `skills.read` and a matching grant lists sources
- **THEN** the result contains permitted metadata without source locations
- **AND** neither install nor source mutation is available

### Requirement: Mac folders as skill sources

For `--folder`, Macus SHALL map the Mac path to a share path with the same rules as Docker bind mounts and agent mounts, and SHALL pass ExOS only the normalized path relative to `/mnt/tama-shares`. Macus SHALL refuse paths escaping a share through a symbolic link. A folder outside every share SHALL be refused with `not_shared` and guidance, without contacting ExOS. Macus MUST NOT read, copy or upload skill files.

#### Scenario: Folder inside a share

- **WHEN** the owner adds `--folder ~/Code/skills` and `~/Code` is shared as `src`
- **THEN** ExOS receives `src/skills` and reads the folder itself

#### Scenario: Folder outside the shares

- **WHEN** the owner adds `--folder ~/Private/skills` and no share includes it
- **THEN** the command fails with `not_shared`, names how to share the folder, and ExOS is not called

### Requirement: No skill state or delivery in Macus

Macus SHALL keep no instance skill library, index, catalogue document or instance skill files, and SHALL NOT write skills into instances by any path. Skills SHALL reach external agents only through ExOS's catalogue in Macus `search` and through ExOS operations in `execute`.

#### Scenario: ExOS unavailable

- **WHEN** an agent tries to install a skill while ExOS is down
- **THEN** the call fails with `exos_unavailable` and Macus does not fall back to writing into the instance

### Requirement: Preserve ExOS search and execution contracts

Macus SHALL pass through ExOS’s routing source, cassette, operation ID, description and optional `skill` object containing `source`, `name`, `revision`, `digest`, `files` and `bytes` in the maintained MCP search schema, even without input schemas. It SHALL use the returned identity for execution, preserve `expected_digest`, relay pending approval and final results, and never retry dispatched writes.

#### Scenario: Digit-leading name

- **WHEN** ExOS returns `skill.team.n__3d_modeling` from `exos_skills` in `skills_team`
- **THEN** Macus preserves that route and the original metadata naming `team` and `3d-modeling` separately

#### Scenario: Lost reply and verification

- **WHEN** a standalone install returns `outcome_unknown`
- **THEN** no second install is sent and a caller with `skills.read` and instance read access can request `skills.installed` with separate integrity and source state

### Requirement: Review the resolved skills before provisioning

Macus SHALL pass the optional `skills` list (up to 32 entries with original `skill` key and optional `digest`) through macus#87’s existing provider and mount checks. The approval sheet SHALL display the original name, source, revision and digest of every resolved entry from the ExOS preview alongside all existing fields including #87’s agent and toolchain resolution. Macus SHALL preserve any `toolchain` input and SHALL NOT approve an incomplete resolution. Macus SHALL submit only the signed decision bound to the corresponding execution, step and plan digest. A changed selection SHALL require a new preview and approval. Missing or incomplete skill details for a requested selection SHALL disable approval.

#### Scenario: Skills and tools together

- **WHEN** a single request names a profile, a worktree and skills
- **THEN** Macus shows the resolved profile and closure, pinned agent, mount and ordered skills from one ExOS preview
- **AND** missing toolchain authority cannot be satisfied by skill scopes or approval.

#### Scenario: Source refreshed while approval is pending

- **WHEN** the owner reviews a plan for `team/3d-modeling` and the source changes
- **THEN** the sheet retains the approved candidate’s revision and digest without substituting live search data
- **AND** if ExOS reports installation failure, Macus shows the instance, per-skill outcomes and task `not_run` without retrying

#### Scenario: Existing delegation and local helper

- **WHEN** a plan has no selected skills
- **THEN** the existing approval fields and delegation flow remain unchanged
- **AND** `macus skill install` and `macus skill show` continue to manage only the local helper independently of ExOS
