# Design

## Context

upmaru/exos `add-agent-skills` defines agent skills in ExOS:

- The owner registers **sources**: a `git` repository pinned to a commit, or a `share` folder pinned to a content snapshot. Only the owner may add, refresh or remove one, and no grant extends that to an agent.
- The `exos-skills` provider fetches and validates sources in a sandbox and stores each skill by digest.
- Core puts each skill in its catalogue as `skill.<source>.<encoded_name>`, visible only to principals allowed to install from that source.
- `agents.provision` takes a `skills` list and binds the resolved digests into the plan the owner approves. Executing `skill.<source>.<encoded_name>` installs one skill into an existing agent or container.
- `exos-incus` writes each skill whole through the confined launcher, and the journal records every install.

Macus's part in that end state is narrow. After stage 1 of `route-workloads-through-exos`, Macus `search` merges ExOS's catalogue and `execute` forwards ExOS operations, so skills appear to external agents with Macus preserving the shared search metadata and the caller’s verified scopes. What ExOS cannot do from inside the appliance is accept the owner's commands on the Mac or understand Mac paths.

## Goals and non-goals

**Goals:** owner commands for skill sources on the Mac; registering a Mac folder as a source; no skill state, index or delivery path in Macus.

**Non-goals:** everything ExOS owns: fetching, validation, storage, catalogue entries, installation, policy and journaling. Also out: agents registering sources, uploading skills through the gateway, and a separate skill management page.

## Decisions

### 1. Owner commands go through `STATE/server/control.sock` and run as the owner

`macus skills` uses the owner-only `STATE/server/control.sock` from macus#87’s `add-server-store`, like `macus models` and `macus agents slot`. The server checks the peer UID before serving `/control` requests. The public gateway never routes these requests and the app never opens this socket. The server runs ExOS's `skills.sources.add`, `skills.sources.refresh`, `skills.sources.remove`, `skills.sources.list` and `skills.list` as the owner principal under the usual signed assertion, and prints ExOS's result. Only the owner can add, refresh or remove sources. Never forward these mutations from `/mcp`, including through batch execution. `skills.sources.list` and `skills.list` are reads governed by `skills.read`. ExOS filters readable sources and withholds source locations from non-owners.

| Command | ExOS operation |
| --- | --- |
| `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]` | `skills.sources.add`, kind `git` |
| `macus skills sources add NAME --folder MAC_PATH` | `skills.sources.add`, kind `share` |
| `macus skills sources refresh NAME` | `skills.sources.refresh`; prints skills added, changed and removed with digests |
| `macus skills sources remove NAME` | `skills.sources.remove` |
| `macus skills sources list` | `skills.sources.list` |
| `macus skills list [--source NAME] [--limit N] [--cursor TOKEN]` | `skills.list` with the optional source filter and page controls |

Each command supports `--json` and the `client-cli` exit codes. Before stage 1, or while ExOS is down, they fail with `exos_unavailable`.

Omit `ref` when `--ref` is absent. ExOS resolves the remote symbolic HEAD, records that branch for refresh and pins the full commit SHA. Relay `ref_unresolved` unchanged. Only git sources accept `--ref`, `--path` and `--allow-private-network`, the last mapping to `allow_private_network` (default false).

`skills.list` accepts optional `source`, `limit` (1–50, default 20) and `cursor`. It returns `{items, next_cursor}` in ascending `(source, name)` byte order. Each item carries `{source, name, description, revision, digest, files, bytes, operation_id}`. Stop at the count or response byte budget, whichever comes first, without splitting an item. Return `limit_exceeded` if even one item cannot fit. `next_cursor` is null at the end. Bind opaque cursors to the caller, target, filter, effective grants and source generation. Reauthorize each page and refuse stale or mismatched cursors with `invalid_cursor`. One CLI invocation prints one page. Human output includes the continuation token when present. JSON preserves the response object. Never enumerate via `GET /catalog` or ranked search.

### 2. Mac folders become share paths

`--folder` resolves the Mac path, follows no symbolic links out of it, and sends only a normalized path relative to `/mnt/tama-shares` (for example `src/skills`) using the containment rules of `map_bind_source` shared with Docker bind mounts and agent mounts. A folder outside every share is refused with `not_shared`, naming the share configuration that would include it. ExOS then reads the folder over VirtioFS and snapshots it when the source is added or refreshed. Macus never reads the skill files itself.

- **Why not upload from the Mac:** it would put a second, gateway-specific transfer path beside ExOS's own, and Opsmaru would need its own. A share is already how ExOS reads owner folders for mounts.
- **Editing a folder source:** changes on the Mac take effect only after `macus skills sources refresh NAME`, so an install never picks up a half-edited skill.

### 3. Keeping `macus skills` apart from the delegation skill

Preserve macus#87’s singular `macus skill install claude|codex [--dir PATH] [--force]` and `macus skill show`. These manage the packaged `macus-delegate` helper on the Mac and work independently of ExOS. Plural `macus skills` manages instance skill sources and inventory. Make the distinction explicit in help and documentation.

### 4. No skill state in Macus

Macus adds no library, cassette, index or executor for instance skills. The fixed `delegation` profile in macus#87 stays unchanged. Owners can explicitly issue a bearer credential with `skills.install` and/or `skills.read` through `macus server token issue --scope` alongside the required delegation scopes. Existing tokens gain nothing. Macus forwards only verified scopes, and ExOS intersects them with current policy. No bearer scope authorizes source mutations. Source restrictions stay in ExOS. An install also requires authority over its target. `skills.installed` needs both `skills.read` and instance read access.

### 5. Discover and execute through the existing gateway

Search returns `skill` metadata `{source, name, revision, digest, files, bytes}` alongside the description and operation ID, even when input schemas are omitted. Extend the maintained MCP search result schema with this optional closed object before enabling skill discovery. Preserve the gateway routing source separately from `skill.source`. For example, route `skill.team.n__3d_modeling` with cassette `skills_team` and source `exos_skills` exactly as received. ExOS owns the ID encoding. Agents use the original `team/3d-modeling` in provisioning. Include this example in shared protocol fixtures. Preserve `expected_digest` on standalone calls, forward standalone approval requests and never retry a dispatched install. Relay `conflict/modified` and `outcome_unknown` from installs. Preserve the independent `integrity` and `source_state` fields from `skills.installed`.

### 6. Extend the macus#87 approval sheet

Forward up to 32 `{skill: "<source>/<name>", digest?}` entries on `agents.provision` without changing the existing model validation or Mac mount translation. The approval preview includes `skills` as an ordered array of `{source, name, revision, digest}`. Show every entry from that exact preview alongside the existing program, resolved toolchain and agent, model, budget, instance, mount, task and requester fields. A changed selection requires a fresh plan and approval. Never regenerate the preview from a later search. An omitted or empty selection retains the #87 workflow. Fail closed if a requested selection cannot be reviewed. Do not read skill files or sign-in volumes. Pass through #87’s optional `toolchain` and preserve its separate grant checks. Macus never derives folder paths from the Mac or resolves the catalogue. ExOS binds the instance UUID, isolates subscription skills, installs before access and waits for the approved mount and runner before sending a task. Preserve partial outcomes and `not_run` on failure.

## Risks and trade-offs

- **No skills before stage 1.** Skills depend on ExOS routing. `agents.provision` does too, so delegated agents gain nothing from an earlier Macus-only path.
- **Shares must cover skill folders.** An owner whose skills live outside every share must share that folder first. The refusal names how.

## Superseded design

The first version of this change kept a skill library in Macus, generated a `macus_skills` cassette and wrote skills into instances over Incus SFTP. ExOS now owns all of that, for the reasons in upmaru/exos `add-agent-skills`, design decision 1.
