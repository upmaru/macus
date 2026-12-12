# Spec Delta

## ADDED Requirements

### Requirement: Accepted skill format

Macus SHALL accept a skill as a folder in the Agent Skills format: a folder whose name equals the skill name, holding a `SKILL.md` whose YAML front matter has `name` and `description`. `name` MUST match `^[a-z0-9]+(-[a-z0-9]+)*$` and be at most 64 characters. `description`, after YAML folding, MUST be 1–1024 characters with no control characters. Macus SHALL interpret only `name` and `description` and SHALL pass other front-matter keys and all files through byte for byte. A skill MUST hold at most 256 files, 16 MiB in all and 8 MiB per file, with relative paths of at most 255 bytes and folder depth of at most 8. Symbolic links, devices, sockets and FIFOs SHALL be refused. `.git/` and `.DS_Store` SHALL be skipped and reported. A file named `.macus-skill.json` SHALL be refused.

#### Scenario: Agent-specific keys pass through

- **WHEN** a `SKILL.md` front matter has `name`, `description`, `allowed-tools` and a nested `metadata` map
- **THEN** the skill is accepted and `SKILL.md` is stored unchanged

#### Scenario: Name differs from folder

- **WHEN** folder `pdf-tools` holds a `SKILL.md` whose `name` is `pdf`
- **THEN** the skill is refused naming the mismatch and nothing is stored

#### Scenario: Symbolic link inside a skill

- **WHEN** a skill folder holds a symbolic link at any depth
- **THEN** the skill is refused naming the link's relative path

#### Scenario: Ambiguous front matter

- **WHEN** the front matter repeats `description`, indents with tabs or puts an alias on `name`
- **THEN** the skill is refused with the line number

### Requirement: Owner-only skill library

The skill library SHALL live under `<state-dir>/server/skills/` as a catalog and read-only object trees named by content digest, owned by the owner with folders `0700` and files `0600` or `0700`. A skill's digest SHALL be `sha256:` and the SHA-256 of a manifest of one line per file sorted by path bytes, `<mode> <size> <sha256 hex> <path>`, with mode `0755` for a file with any execute bit and `0644` otherwise. The catalog SHALL hold each skill's name, description, digest, file count, byte count and time added, and MUST NOT record the source path. Only owner-local administration SHALL change the library. No MCP operation, gateway route or application SHALL add, replace or remove a skill. Writers SHALL serialize on a lock, write objects before replacing the catalog atomically, and remove objects no catalog entry names. The library SHALL hold at most 1000 skills.

#### Scenario: Same content added twice

- **WHEN** the owner adds the same skill folder from two different paths
- **THEN** one object is stored and the catalog's digest is the same for both adds

#### Scenario: Agent cannot add skills

- **WHEN** an agent holding every Macus scope searches and executes operations
- **THEN** no operation adds, replaces or removes a library skill

#### Scenario: Interrupted write

- **WHEN** a writer stops after storing an object but before replacing the catalog
- **THEN** the catalog is unchanged and the next writer removes the unreferenced object

### Requirement: Generated skills cassette

The server SHALL index the library in tama-dex as a local `tama-operations/1` cassette named `macus_skills` with source `macus_skills`. It SHALL hold one operation per skill, `skill_<name>` with `-` replaced by `_`, whose summary is the name and description cut to 120 characters and whose description is the skill's description, with scopes `skills.install` and `incus.write`, `x-tama-destructive` false, and the skill's name, digest, file count and byte count in `x-macus-skill`. It SHALL also hold the operation `skills_installed`. Search results SHALL never carry skill bodies or files. Before each `search` and `execute`, the server SHALL reload the cassette in one transaction when the catalog file has changed, with one reload for concurrent callers. An empty library SHALL unload the cassette. An unreadable or invalid catalog SHALL leave the previous cassette in place and report the cassette as failed with guidance. The `/mcp` endpoint SHALL still advertise only `search` and `execute`.

#### Scenario: Search finds a relevant skill

- **WHEN** a caller holding `skills.install` and `incus.write` searches `macus_skills` for "fill PDF forms" and the library holds skill `pdf-forms` described that way
- **THEN** the results include `skill_pdf_forms` with its description, digest and size, and no file contents

#### Scenario: Caller without install scopes

- **WHEN** a caller holding only `incus.read` and `incus.write` searches without a cassette filter
- **THEN** no `skill_*` operation appears in the results

#### Scenario: Library changed while running

- **WHEN** the owner adds a skill while the server runs and a caller then searches
- **THEN** the search sees the new skill without a restart

#### Scenario: Invalid catalog

- **WHEN** `catalog.json` cannot be parsed
- **THEN** searches keep using the previously loaded skills and the cassette status reports the failure with repair guidance

### Requirement: Skill scopes

Bearer tokens SHALL accept the scopes `skills.install` and `skills.read`. Every `skill_<name>` operation SHALL require `skills.install` and `incus.write`. `skills_installed` SHALL require `skills.read` and `incus.read`. `execute` SHALL check these scopes on every call. Tokens issued without these scopes SHALL neither see nor run skill operations.

#### Scenario: Install without incus write

- **WHEN** a caller holding `skills.install` and `incus.read` executes `skill_pdf_forms`
- **THEN** execution is refused for missing scope and nothing is written

### Requirement: Agent skill folders

An install SHALL target the user-level skill folder of one agent kind under a `home` path inside the instance: `claude_code` writes to `<home>/.claude/skills`, `codex` to the Codex user skill folder recorded in the design, `pi` to `<home>/.pi/agent/skills` and `agents` to `<home>/.agents/skills`. `home` SHALL be an absolute normalized path of at most 255 bytes without `.` or `..` segments, default `/root`. Macus SHALL create missing parts of the agent root below `home` with mode `0755` and the requested owner, and MUST NOT change any existing folder. An existing part of the root that is a symbolic link or not a folder SHALL fail with `invalid_target`. A skill named `synced` SHALL be refused for `claude_code`. Macus MUST NOT write into project skill folders inside a working tree.

#### Scenario: Missing agent folder

- **WHEN** a skill is installed for `claude_code` with `home` `/home/dev`, uid 1000 and gid 1000, and `/home/dev/.claude` does not exist
- **THEN** `/home/dev/.claude/skills/<name>` is created and every folder and file Macus created is owned by 1000:1000

#### Scenario: Linked skill folder

- **WHEN** `<home>/.claude/skills` is a symbolic link
- **THEN** the install fails with `invalid_target` and nothing is written

### Requirement: Whole-or-nothing installation

Executing `skill_<name>` SHALL install the skill's current library content into the selected agent folder of the selected instance and project. When `expected_digest` is given and differs from the library's digest, the call SHALL fail with `digest_changed` and the current digest and write nothing. Installs into the same instance, project, agent root and skill name SHALL be serialized. Macus SHALL write the files and a `.macus-skill.json` marker holding the name and digest into a staging folder whose name no agent reads as a skill, verify each file against the stored manifest while it streams, and only then rename the staging folder to `<root>/<name>`. The rename MUST NOT replace an existing folder. A folder already holding a marker with the same digest SHALL return `unchanged` without writing. A folder whose marker holds a different digest SHALL fail with `conflict` and reason `different_digest`, and a folder without a marker with `conflict` and reason `unmanaged`; neither SHALL be changed. A success SHALL return the status, name, digest, agent, path, file count and byte count. A failure before the rename SHALL remove the staging folder. Staging folders older than one hour SHALL be removed by the next install into that root. An instance whose files cannot be reached SHALL fail with `unavailable`. A stored file whose hash differs from its manifest SHALL fail with `store_corrupt`. Each install SHALL have a 120-second deadline and at most 4 installs SHALL run at once.

#### Scenario: First install

- **WHEN** the orchestrator executes `skill_pdf_forms` for instance `ws-1` and agent `pi`
- **THEN** `<home>/.pi/agent/skills/pdf-forms` appears holding the skill's files and marker, and the result is `installed` with the library digest

#### Scenario: Repeated install

- **WHEN** the same skill with the same digest is installed into the same folder again
- **THEN** the result is `unchanged` and nothing is written

#### Scenario: Library changed after search

- **WHEN** the caller passes the digest it saw in search and the owner has since replaced that skill
- **THEN** the result is `digest_changed` with the new digest and nothing is written

#### Scenario: Folder Macus did not write

- **WHEN** `<root>/pdf-forms` exists without a marker
- **THEN** the result is `conflict` with reason `unmanaged` and the folder is unchanged

#### Scenario: Interrupted install

- **WHEN** the instance stops while files are streaming
- **THEN** no `<root>/pdf-forms` folder exists and the result is a failure

### Requirement: Uncertain outcomes are never retried

An install error raised after the rename was sent, such as a lost reply, SHALL be reported as `outcome_unknown` with the target path and digest. Macus MUST NOT repeat a dispatched install by itself. A caller SHALL be able to resolve an uncertain outcome with `skills_installed`.

#### Scenario: Lost reply after rename

- **WHEN** the SFTP connection drops after the rename request is sent
- **THEN** the result is `outcome_unknown` with path and digest, Macus sends no second rename, and `skills_installed` reports whether the skill is present

### Requirement: Installed skills read

`skills_installed` SHALL take an instance, project, agent and home and list the agent root. For each folder with a valid marker it SHALL return the name, digest and whether the library holds that digest (`current`), a different digest (`other`) or no skill of that name (`absent`). Folders without a marker SHALL be listed by name as `unmanaged`. The result SHALL hold at most 1000 entries and MUST NOT include skill contents.

#### Scenario: Mixed folder

- **WHEN** an agent root holds one Macus-installed skill whose library digest has since changed and one folder the user created
- **THEN** the result lists the first with `library: other` and the second as `unmanaged`

### Requirement: One workload path for delivery

Until agent operations move to exOS under `route-workloads-through-exos`, Macus SHALL deliver skills through the Incus SFTP endpoint using its existing Incus client. When agent operations move to exOS, skill delivery and `skills_installed` SHALL move with them to an exOS operation, keeping the library, the cassette and the operations' input and output contract in Macus. Macus MUST NOT keep a direct Incus write path beside exOS. If exOS does not offer skill delivery when agent operations move, skill operations SHALL fail with `unavailable` and reason `exos_unsupported`.

#### Scenario: exOS lacks delivery

- **WHEN** agent operations route through exOS and its catalogue has no skill delivery operation
- **THEN** executing `skill_pdf_forms` fails with `unavailable` and reason `exos_unsupported` and Macus opens no SFTP session

### Requirement: Bounded telemetry

Skill telemetry and logs SHALL carry catalog revisions, counts, statuses and durations, and MUST NOT carry skill names, descriptions, file contents, home paths or source paths.

#### Scenario: Reload telemetry

- **WHEN** the cassette reloads after the owner adds a skill
- **THEN** the telemetry event carries the new revision and skill count and no skill name
