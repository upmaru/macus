# Design

## Context

**Delegated agents.** An orchestrating agent connected to Macus `/mcp` can create an instance and start another coding agent inside it, such as Claude Code, Codex or pi. The orchestrator knows the task. The delegated agent knows only what its workspace holds.

**How agents load skills.** Claude Code, Codex and pi all read the [Agent Skills](https://agentskills.io) format: a folder named after the skill, holding a `SKILL.md` whose YAML front matter has `name` (1–64 lowercase letters, digits and single hyphens, equal to the folder name) and `description` (1–1024 characters), followed by instructions and optional files. At session start each agent puts every installed skill's name and description into its context. The body and other files load only when the agent decides to use the skill. So the start-up cost grows with every installed skill, and a skill that has nothing to do with the task costs tokens in every session.

**Where each agent looks.** Checked against each agent's documentation on 2026-12-13:

| Agent kind | User-level folder | Source | Status |
| --- | --- | --- | --- |
| `claude_code` | `<home>/.claude/skills/<name>/` | [Claude Code skills](https://code.claude.com/docs/en/skills) | documented; changes take effect in a running session |
| `codex` | `<home>/.codex/skills/<name>/` | [Codex build skills](https://learn.chatgpt.com/docs/build-skills) | documented in the build guide; the [skills reference](https://developers.openai.com/codex/skills) names `.agents/skills` for repositories and does not spell out the user path. Spike 1.2 decides |
| `pi` | `<home>/.pi/agent/skills/<name>/` | [pi skills](https://pi.dev/docs/latest/skills) | documented; pi also reads `<home>/.agents/skills/` |
| `agents` | `<home>/.agents/skills/<name>/` | Agent Skills shared folder | read by pi; spike 1.2 records which other agents read it |

Each agent also reads a project folder in the working tree (`.claude/skills`, `.agents/skills`, `.pi/skills`). This change does not write there, because that folder is part of the checkout the delegated agent is working on.

**Macus today.** `/mcp` advertises exactly `search` and `execute`. tama-dex indexes the bundled `opsmaru_incus` cassette and the local `macus` runtime document, and `Macus.Dex.Bootstrap` loads local documents with `Tama.Dex.load/3`, which replaces a cassette's rows in one transaction. Search shows an operation only to a caller holding all of its scopes, and `execute` checks them again. Owner-local administration such as `macus server token issue` writes owner-only files under `<state-dir>/server/` without contacting a service.

**Where the workload path is going.** `route-workloads-through-exos` removes `opsmaru_incus` from Macus. In its stage 1, agent operations and live data go through exOS: `search` merges Macus host operations with the exOS catalogue, and `execute` forwards exOS operations to `POST /executions`. tama-dex in Macus then indexes only Macus host operations.

## Goals and non-goals

**Goals:** an owner-managed skill library on the Mac; finding relevant skills through the existing `search` tool at the cost of names and descriptions only; installing exactly the chosen skills into one agent's folder in one instance, whole or not at all, with a digest the caller can check; never overwriting something Macus did not write; and one workload path, today Incus and later exOS.

**Non-goals:** agents adding or editing skills, skills from Git URLs, project-level installs, removing skills from instances, translating skills between agent dialects, delegated agents calling Macus, Opsmaru cloud workspaces and app changes.

## Decisions

### 1. Macus owns the library and selection; the workload host executes delivery

- **Why Macus:** selection is discovery, and discovery is the gateway's job. Macus authenticates the orchestrator, serves `search` and `execute`, and holds the owner's state on the Mac. One library serves every instance, every agent kind and, once exOS takes over, every target behind Macus.
- **Why not exOS:** exOS serves no MCP and has no index for agents to search. It is the right place to apply policy and journal the write into a workspace, so it gets the delivery step (decision 9). Its planned reproducible workspace manifests (exOS roadmap 6) can then record the skill digests each workspace received.
- **Rejected: copy the owner's whole collection into each workspace.** It is what this change removes: every unrelated description costs tokens in every session, and every installed skill is code the delegated agent may run.
- **Rejected: let the delegated agent fetch skills from Macus.** It would need its own Macus credential inside the workspace and its own way to search. The orchestrator already has both and knows the task.

### 2. Each skill is an operation in a generated cassette

The server generates a `tama-operations/1` document, source and cassette `macus_skills`, with one operation per skill in the library:

| Field | Value |
| --- | --- |
| `operationId` | `skill_<name>`, the name with `-` replaced by `_`. Skill names contain no `_`, so the mapping is one to one, and at most 70 characters fit the v1 grammar `^[a-z][a-z0-9_]{0,127}$` |
| `summary` | `<name>: <description>`, cut at a word boundary to 120 characters with `…` |
| `description` | the skill's description, as written |
| `x-tama-scopes` | `skills.install`, `incus.write` |
| `x-tama-destructive` | `false`: it never replaces or removes anything |
| `x-tama-bounds` | `max_files` 256, `max_bytes` 16777216, `max_wait_seconds` 120 |
| `x-tama-identity` | `status`, `digest`, `path` |
| `x-macus-skill` | `{name, digest, files, bytes}` |
| input and output | shared schemas in `components.schemas` (decision 7) |

The same document holds one fixed operation, `skills_installed` (decision 8). No skill can take that ID, because every skill ID has `_` as its sixth character and `skills_installed` has `s`.

- **Why:** tama-dex already ranks operations by their summary and description with BM25 over FTS5, filters by scopes, bounds results and validates input. A skill entry is exactly the short text the orchestrator needs to choose, and the `mcp-service` rule that Macus has no search engine of its own still holds. With the `cassette` filter set to `macus_skills`, a search returns only skills; without it, skills rank beside operations.
- **Why one operation per skill, rather than one install operation:** the per-skill entry is what makes search rank skills. One operation with a `skills` list would need a second listing operation, and Macus would rank the list itself.
- **Rejected: a new tama-dex profile for skills.** It would change a versioned contract shared with other producers, for no gain over operations.
- **Rejected: a third MCP tool.** It breaks the two-tool contract and adds a ranking path tama-dex does not own.

The library holds at most 1000 skills, so the document stays under tama-dex's 1024 operations and 4 MiB.

### 3. The skill format Macus accepts

- **Folder.** The folder name is the skill name. It holds `SKILL.md` and any other regular files and folders. Symbolic links, devices, sockets and FIFOs are refused, wherever they are. `.git/` and `.DS_Store` are skipped and reported.
- **Limits.** At most 256 files, 16 MiB in all and 8 MiB per file, relative paths of at most 255 bytes and folder depth of at most 8. `.macus-skill.json` is reserved (decision 7).
- **Front matter.** Macus reads only `name` and `description`, with a strict reader in the Swift CLI. The front matter starts at the first line `---`, ends at the next line `---`, and is at most 64 KiB. Top-level keys start in column 0. The values of `name` and `description` may be plain, single-quoted or double-quoted scalars, or `|` and `>` block scalars with optional `-` or `+` chomping. Lines indented under any other key belong to that key and are skipped without being interpreted, so agent-specific keys such as `allowed-tools`, `metadata` or Claude Code's own keys pass through. Tabs in indentation, anchors, aliases or tags on `name` or `description`, and a repeated `name` or `description` are refused, each with the line number.
- **Values.** `name` must match `^[a-z0-9]+(-[a-z0-9]+)*$`, be at most 64 characters and equal the folder name. `description`, after YAML folding, must be 1–1024 characters with no control characters.
- **Not translated.** Files are stored and delivered byte for byte. A skill written for one agent may use keys others ignore. Macus does not rewrite it.
- **Reserved per agent.** Claude Code keeps `<home>/.claude/skills/synced/` for its own use, so a skill named `synced` is refused for `claude_code` installs only.

### 4. Store and catalog

```
<state-dir>/server/skills/
  catalog.json                 schema 1, revision, entries
  objects/<sha256 hex>/        one read-only tree per stored digest
  .lock                        writer lock
```

- **Digest.** `sha256:` and the SHA-256 of a manifest with one line per file, sorted by path bytes: `<mode> <size> <sha256 hex> <path>\n`, where mode is `0755` when the file has any execute bit and `0644` otherwise. Folders are implied by paths. The digest names content, not where it came from, so adding the same folder twice stores it once.
- **Catalog.** `{"schema": 1, "revision": n, "skills": [{name, description, digest, files, bytes, added_at}]}`. It never records the source path, which may name private folders.
- **Permissions.** Folders are `0700` and files `0600` or `0700`, owned by the owner, under the existing safe-ancestry rules of the `server` folder. Object trees are written to a temporary name and renamed into `objects/`.
- **Writers.** The CLI is the only writer. It takes `.lock` with `flock`, writes objects first, replaces `catalog.json` atomically with the next revision, and then removes objects no catalog entry names. A crash leaves at worst an unreferenced object, which the next writer removes.
- **Server.** The server only reads. It verifies every entry's object against its digest when it loads the catalog and leaves out entries that fail, listing them in the cassette's status.

### 5. Reloading the cassette

- At start, `Macus.Dex.Bootstrap` loads `macus_skills` like the `macus` document, from the catalog.
- Before each `search` and each `execute`, the tool module compares `catalog.json`'s device, inode, size and modification time with those it loaded. When they differ it regenerates the document and calls `Tama.Dex.load/3`, which replaces the cassette in one transaction. Concurrent callers wait for the one reload. No polling and no file watcher are needed.
- An empty library unloads the cassette with `Tama.Dex.unload/2`.
- A catalog that cannot be read or fails validation leaves the previous cassette in place and reports the cassette as failed with repair guidance, as `Macus.Dex.Bootstrap` does for other cassettes.
- Telemetry carries the revision and counts, never skill names, descriptions or paths.

### 6. Scopes

`Macus.Auth.Token` accepts two new scopes:

- `skills.install`: install skills into instances. Every skill operation also needs `incus.write`, because it writes into a workload, so the owner can let an agent manage instances without letting it add skills, but never the reverse.
- `skills.read`: with `incus.read`, read which skills an instance holds.

Search visibility follows from these: a caller sees a skill only if it could install it. Tokens issued before this change carry neither scope, so nothing changes for existing agents until the owner issues a token with them.

### 7. Installing a skill

Input, shared by every `skill_<name>` operation:

| Field | Rule |
| --- | --- |
| `instance` | required Incus instance name |
| `project` | Incus project, default `default` |
| `agent` | required, one of `claude_code`, `codex`, `pi`, `agents` |
| `home` | absolute path inside the instance, default `/root`. Normalized, no `.` or `..` segments, at most 255 bytes |
| `uid`, `gid` | owner of what Macus creates, default `0` |
| `expected_digest` | optional; the digest the caller saw in search |

Steps, on the current Incus path:

1. Look up the skill in the loaded catalog. A removed skill is `not_found`. When `expected_digest` is given and differs, return `digest_changed` with the current digest and write nothing.
2. Serialize on `(project, instance, agent root, name)` inside the server, so two installs of one skill into one folder never interleave.
3. Open the instance's SFTP session with `Opsmaru.Incus.file_sftp/2` over the existing `incus.sock` client. An instance that is not running, or a VM without its agent, is `unavailable`.
4. `lstat` `home`: it must be a folder. Below it, create the missing parts of the agent root (for example `.claude` and `.claude/skills`) with mode `0755` and the given owner. Any existing part that is a symbolic link or not a folder is `invalid_target`. Existing folders are never changed.
5. Check `<root>/<name>`. If it is missing, continue. If it holds `.macus-skill.json` with the same digest, return `unchanged`. If its digest differs, return `conflict` with `reason: different_digest` and the installed digest. If it has no marker, return `conflict` with `reason: unmanaged`.
6. Write the files into `<root>/.macus-staging-<random>/<name>` with mode `0644` or `0755` and the given owner, hashing each file as it streams. If any hash differs from the stored manifest, stop and report `store_corrupt`.
7. Write `.macus-skill.json` (`{"schema": 1, "name", "digest", "installed_at"}`), then rename the staged folder to `<root>/<name>` and remove the empty staging folder.
8. Return `{status: "installed", name, digest, agent, path, files, bytes}`.

- **Whole or nothing.** The skill appears in the agent's folder only at the rename. A failure before it removes the staging folder. A staging folder left by a crash has a name no agent reads as a skill, and the next install into that root removes staging folders older than one hour.
- **No overwrite.** The rename must not replace an existing folder. If another writer created `<root>/<name>` since step 5, the rename fails, and Macus repeats step 5 to report `unchanged` or `conflict`. Spike 1.1 confirms Incus SFTP refuses that rename for containers and VMs. If it does not, step 2's lock is the only guard, and the design records that.
- **Never retried.** An error after the rename was sent, such as a lost SFTP reply, is `outcome_unknown` with the path and digest. Like every dispatched error, it may have taken effect. The caller checks with `skills_installed` and Macus never repeats the write by itself.
- **Bounds.** The whole install has a 120-second deadline. At most 4 installs run at once across the server; more wait for a slot within their deadline.

### 8. Reading what an instance holds

`skills_installed` takes `instance`, `project`, `agent` and `home`, and needs `skills.read` and `incus.read`. It lists the agent root and returns each folder with a valid marker as `{name, digest, library}`, where `library` is `current` when the library holds that digest for that name, `other` when it holds a different one and `absent` when it holds none. Folders without a marker are listed by name only, as `unmanaged`. It returns at most 1000 entries and never reads skill contents.

### 9. Delivery moves to exOS

Macus keeps one workload path at a time.

- **Before stage 1** of `route-workloads-through-exos`, the executor uses `opsmaru_incus` as in decision 7.
- **At stage 1**, agent operations go through exOS, and so does skill delivery. The library, the catalog, the generated cassette and steps 1–2 stay in Macus. Steps 3–8 become a call to an exOS operation, which receives the skill's manifest and files, applies policy for the selected target, writes the skill whole into the instance, and journals the target, instance, agent root, name and digest. Macus streams the files without buffering and sends the signed digest trailer defined by `gateway-assertions`, so exOS commits only on a match. The result keeps the shape of decision 7. `skills_installed` becomes an exOS read in the same way.
- **No direct path beside exOS.** If exOS does not offer the delivery operation when stage 1 lands, skill operations report `unavailable` with `reason: exos_unsupported`. They never fall back to a direct Incus write.
- **Ownership.** The exOS operation belongs in an exOS change, tentatively `add-skill-delivery`, coordinated with stage 1. Its requirements stay there. This change only requires that Macus can switch to it without changing the operation's contract.

## Risks and trade-offs

- **Skills are code.** A skill can tell the delegated agent to run its scripts. Keeping the library owner-only and installing only what the orchestrator selects limits what reaches a workspace, but Macus does not review skill content.
- **Agent folders move.** The layout table is a contract with tools that change often. Spike 1.2 pins the versions it checked. A wrong folder makes an install succeed while the agent never sees it, so hardware acceptance checks discovery by the agent itself, not just the files.
- **Codex's user folder is unclear.** The build guide and the reference disagree. If spike 1.2 shows Codex reads only `.agents/skills`, the `codex` kind maps to `<home>/.agents/skills` and the table is corrected before implementation.
- **Stale entries.** Between a catalog change and the next search, a caller may hold an old digest. `expected_digest` turns that into `digest_changed` instead of a silent change.

## Follow-ups

- exOS `add-skill-delivery`, for stage 1 (decision 9).
- Project-level installs into a named working tree, with the checkout's ignore rules.
- Removing a skill from an instance, with the confirmation rules for destructive operations.
- A read-only skills view in `MacusApp`.
- Skills for Opsmaru-managed cloud workspaces, with Opsmaru as the gateway.
