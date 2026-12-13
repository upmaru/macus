# Design

## Context

upmaru/exos `add-agent-skills` defines agent skills in ExOS:

- The owner registers **sources**: a `git` repository pinned to a commit, or a `share` folder pinned to a content snapshot. Only the owner may add, refresh or remove one, and no grant extends that to an agent.
- The `exos-skills` provider fetches and validates sources in a sandbox and stores each skill by digest.
- Core puts each skill in its catalogue as `skill.<source>.<name>`, visible only to principals allowed to install from that source.
- `agents.provision` takes a `skills` list and binds the resolved digests into the plan the owner approves. Executing `skill.<source>.<name>` installs one skill into an existing agent or container.
- `exos-incus` writes each skill whole through the confined launcher, and the journal records every install.

Macus's part in that end state is narrow. After stage 1 of `route-workloads-through-exos`, Macus `search` merges ExOS's catalogue and `execute` forwards ExOS operations, so skills appear to external agents with no skill-specific code in Macus. What ExOS cannot do from inside the appliance is accept the owner's commands on the Mac or understand Mac paths.

## Goals and non-goals

**Goals:** owner commands for skill sources on the Mac; registering a Mac folder as a source; no skill state, index or delivery path in Macus.

**Non-goals:** everything ExOS owns: fetching, validation, storage, catalogue entries, installation, policy and journaling. Also out: agents registering sources, uploading skills through the gateway, and app changes.

## Decisions

### 1. Owner commands go through `runtime.sock` and run as the owner

`macus skills` uses the private owner-only `runtime.sock`, like `macus models` and `macus agents slot` (`add-model-providers`, `add-agent-provisioning`). The server runs ExOS's `skills.sources.add`, `skills.sources.refresh`, `skills.sources.remove` and `skills.sources.list` as the owner principal under the usual signed assertion, and prints ExOS's result. The commands never accept a source through `/mcp`: ExOS refuses source operations from any principal other than the owner, and Macus issues no token that could carry them.

| Command | ExOS operation |
| --- | --- |
| `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]` | `skills.sources.add`, kind `git` |
| `macus skills sources add NAME --folder MAC_PATH` | `skills.sources.add`, kind `share` |
| `macus skills sources refresh NAME` | `skills.sources.refresh`; prints skills added, changed and removed with digests |
| `macus skills sources remove NAME` | `skills.sources.remove` |
| `macus skills sources list` | `skills.sources.list` |
| `macus skills list [--source NAME]` | catalogue listing of `skill.*` entries, names and descriptions only |

Each command supports `--json` and the `client-cli` exit codes. Before stage 1, or while ExOS is down, they fail with `exos_unavailable`.

### 2. Mac folders become share paths

`--folder` resolves the Mac path, follows no symbolic links out of it, and maps it with `map_bind_source`, the rule Docker bind mounts and agent mounts already use. A folder outside every share is refused with `not_shared`, naming the share configuration that would include it. ExOS then reads the folder over VirtioFS and snapshots it when the source is added or refreshed. Macus never reads the skill files itself.

- **Why not upload from the Mac:** it would put a second, gateway-specific transfer path beside ExOS's own, and Opsmaru would need its own. A share is already how ExOS reads owner folders for mounts.
- **Editing a folder source:** changes on the Mac take effect only after `macus skills sources refresh NAME`, so an install never picks up a half-edited skill.

### 3. Keeping `macus skills` apart from the delegation skill

`add-agent-provisioning` (macus#87) ships `macus-delegate`, a skill for the agent on the Mac, installed with `macus skill install claude|codex`. Having both `macus skill` and `macus skills` would confuse owners. This change proposes that macus#87 move its commands under the same group as `macus skills delegate install claude|codex` and `macus skills delegate show`, so one group covers skills for the Mac's agents and skills for agents in instances. macus#87 decides; this change does not depend on the outcome.

### 4. No skill state in Macus

Macus adds no file under `<state-dir>/server/`, no cassette, no executor and no scope for skills. Skill operations reach Macus's tools only through ExOS's catalogue, under the scopes and grants ExOS checks. The plan sheet from macus#87 shows a provisioning plan's skills with source, revision and digest, from the plan ExOS returns.

## Risks and trade-offs

- **No skills before stage 1.** Skills depend on ExOS routing. `agents.provision` does too, so delegated agents gain nothing from an earlier Macus-only path.
- **Shares must cover skill folders.** An owner whose skills live outside every share must share that folder first. The refusal names how.

## Superseded design

The first version of this change kept a skill library in Macus, generated a `macus_skills` cassette and wrote skills into instances over Incus SFTP. ExOS now owns all of that, for the reasons in upmaru/exos `add-agent-skills`, design decision 1.
