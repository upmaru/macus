# Proposal

## Why

An agent working through Macus often delegates: it provisions pi, Codex or Claude Code in an instance and gives it a task. The delegated agent should start with only the skills that fit the task, because every installed skill's name and description costs context in every session.

The owner decided on 2026-12-13 that ExOS owns agent skills: their sources, validation, store, catalogue entries and installation, in upmaru/exos `add-agent-skills`. ExOS creates and provisions the instance, resolves the versioned agent through upmaru/exos#24, applies policy and keeps the journal, and the same behaviour then serves Opsmaru hosts and agents inside instances. This replaces the first version of this change, in which Macus kept the library and delivered the files itself.

What is left for Macus is what only the gateway on the Mac can do: give the owner commands to register skill sources, and turn a Mac folder into a path ExOS can read.

## What Changes

- **`macus skills` commands for the owner.** `macus skills sources add NAME --git URL [--ref REF] [--path PATH] [--allow-private-network]` and `macus skills sources add NAME --folder MAC_PATH` register a source. `macus skills sources list|refresh|remove` manage sources, and `macus skills list [--source NAME]` lists the skills ExOS holds. They use the private owner-only `STATE/server/control.sock`, like other owner configuration, and run the matching ExOS operations with signed owner assertions. Omit `--ref` to pin the remote default branch. `macus skills list` uses paged `skills.list` with optional `--limit` and `--cursor`.
- **Mac folders as sources.** `--folder` maps a Mac path to its share path with the same `map_bind_source` rules as Docker bind mounts and agent mounts, and refuses a folder outside the owner's shares, naming how to share it. ExOS reads the folder over VirtioFS, so no skill files pass through Macus.
- **Explicit permissions.** Owners may issue `skills.read` and `skills.install` with `macus server token issue`. Keep macus#87’s fixed `delegation` profile unchanged. Source changes always require the owner command path.
- **Reviewable plans.** Extend macus#87’s approval sheet with each selected skill’s original name, source, revision and digest from ExOS alongside the resolved agent and toolchain. Preserve its existing local `macus skill` commands.
- **No skill state in Macus.** Macus keeps no skill library, index, catalogue document or skill files, and has no skill executor. Skills reach agents through the `search` and `execute` tools Macus already serves from ExOS's catalogue after stage 1 of `route-workloads-through-exos`, and through `agents.provision` from `add-agent-provisioning`.
- **No direct path.** Before stage 1, the commands fail with `exos_unavailable` and there are no skills. Macus never installs skills into instances by itself.

## Capabilities

### New Capabilities

- `agent-skills`: what Macus does and does not do for agent skills: the owner commands' route, folder-to-share mapping, and no skill state or delivery path in Macus.

### Modified Capabilities

- `client-cli`: adds the `macus skills` command group.

## Impact

- **Prerequisites:** upmaru/exos `add-agent-skills`; stage 1 of `route-workloads-through-exos` (macus#86); `add-server-store` (macus#87) for the owner control socket and `add-agent-provisioning` for the `skills` input to provisioning in MCP and in the plan sheet.
- **Swift:** the `skills` command group in `MacusCLI`, and the folder-to-share mapping shared with Docker bind mounts.
- **Server:** `STATE/server/control.sock` handlers that run ExOS's `skills.sources.*` and `skills.list` as the owner, bearer scope validation, and the shared MCP skill metadata schema. No new skill tables, files, cassettes or executors.
- **App and macus#87:** add resolved skills to the existing approval sheet. Keep the local `macus-delegate` helper separate from ExOS instance skills. No new app management page or installation path.
