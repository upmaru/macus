# Proposal

## Why

An agent working through Macus often delegates: it provisions pi, Codex or Claude Code in an instance and gives it a task. The delegated agent should start with only the skills that fit the task, because every installed skill's name and description costs context in every session.

The owner decided on 2026-12-13 that ExOS owns agent skills: their sources, validation, store, catalogue entries and installation, in upmaru/exos `add-agent-skills`. ExOS creates and provisions the instance, builds the agent images, applies policy and keeps the journal, and the same behaviour then serves Opsmaru hosts and agents inside instances. This replaces the first version of this change, in which Macus kept the library and delivered the files itself.

What is left for Macus is what only the gateway on the Mac can do: give the owner commands to register skill sources, and turn a Mac folder into a path ExOS can read.

## What Changes

- **`macus skills` commands for the owner.** `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]` and `macus skills sources add NAME --folder MAC_PATH` register a source. `macus skills sources list|refresh|remove` manage sources, and `macus skills list [--source NAME]` lists the skills ExOS holds. They use the private owner-only `runtime.sock`, like other owner configuration, and run ExOS's owner-only `skills.sources.*` operations as the owner.
- **Mac folders as sources.** `--folder` maps a Mac path to its share path with the same `map_bind_source` rules as Docker bind mounts and agent mounts, and refuses a folder outside the owner's shares, naming how to share it. ExOS reads the folder over VirtioFS, so no skill files pass through Macus.
- **No skill state in Macus.** Macus keeps no skill library, index, catalogue document or skill files, and has no skill executor. Skills reach agents through the `search` and `execute` tools Macus already serves from ExOS's catalogue after stage 1 of `route-workloads-through-exos`, and through `agents.provision` from `add-agent-provisioning`.
- **No direct path.** Before stage 1, the commands fail with `exos_unavailable` and there are no skills. Macus never installs skills into instances by itself.

## Capabilities

### New Capabilities

- `agent-skills`: what Macus does and does not do for agent skills: the owner commands' route, folder-to-share mapping, and no skill state or delivery path in Macus.

### Modified Capabilities

- `client-cli`: adds the `macus skills` command group.

## Impact

- **Prerequisites:** upmaru/exos `add-agent-skills`; stage 1 of `route-workloads-through-exos` (macus#86); `add-agent-provisioning` (macus#87) for the `skills` input to provisioning in MCP and in the plan sheet.
- **Swift:** the `skills` command group in `MacusCLI`, and the folder-to-share mapping shared with Docker bind mounts.
- **Server:** `runtime.sock` handlers that run ExOS's `skills.sources.*` and `skills.sources.list` as the owner. No new tables, files, cassettes or executors.
- **macus#87:** its plan sheet lists the skills in an `agents.provision` plan with their source, revision and digest. Its `macus skill install claude|codex` installs Macus's own delegation skill on the Mac, which is a different thing from this change's `macus skills`; design decision 3 proposes how to keep the two apart.
- **App:** no change. A read-only skills list on the Models or Agents page can follow.
