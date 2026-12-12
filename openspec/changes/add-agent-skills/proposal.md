# Proposal

## Why

An agent working through Macus often delegates. It creates an instance as a workspace and starts another coding agent in it, such as Claude Code, Codex or pi. That delegated agent starts with only the skills its folders hold. Today the orchestrating agent has two bad choices: copy the owner's whole skill collection in, or none of it. Every installed skill puts its name and description into the delegated agent's context at the start of every session, and most of them have nothing to do with the task. The rest of each skill loads only when used, but the descriptions alone grow with the collection.

The owner decided on 2026-12-12 that Macus manages agent skills. Choosing a skill is discovery, and discovery belongs to the gateway: Macus authenticates agents and serves `search` and `execute`, while exOS serves no MCP. The skills belong to the owner, live on the Mac, and serve every workspace and every kind of agent. The `add-elixir-server` change already named skill bundles as later Macus work.

## What Changes

- **A skill library owned by the owner.** `macus skills add PATH...` validates one or more skill folders in the [Agent Skills](https://agentskills.io) format (a folder with a `SKILL.md` whose front matter has `name` and `description`) and copies them into `<state-dir>/server/skills/`, stored under each skill's content digest. `macus skills list`, `show` and `remove` manage it. Only the owner adds or removes skills. Agents cannot, because a skill can carry scripts that the delegated agent will run.
- **Skills are searchable through the existing tools.** The server turns the library into a generated cassette, `macus_skills`, with one operation per skill, `skill_<name>`. Its summary and description come from the skill's front matter. tama-dex indexes it beside the other cassettes, so `search` ranks skills by relevance and returns only name, description, digest and size, never the skill's files. The MCP endpoint still advertises exactly `search` and `execute`, and Macus still has no search engine of its own.
- **One call installs a skill into a workspace.** `execute` on `macus_skills`/`skill_<name>` takes an instance, its project, the agent kind (`claude_code`, `codex`, `pi` or the shared `agents` folder) and the agent's home directory. Macus writes the skill into that agent's user-level skill folder in the instance and returns the digest it wrote. A skill appears whole or not at all: it is written to a staging folder and renamed into place. The same digest already there is a success that changes nothing. A different skill with the same name is a conflict and is never overwritten.
- **One read reports what a workspace holds.** `skills_installed` lists the skills Macus installed for one agent folder in one instance, with their digests, so a caller can check a result that may have taken effect.
- **Two new scopes.** Installing needs `skills.install` and `incus.write`. Listing installed skills needs `skills.read` and `incus.read`. Search shows each skill only to callers who could install it.
- **Delivery moves to exOS with the rest of the workload path.** In this change Macus writes through the Incus SFTP endpoint with `opsmaru_incus`, which it already uses for agent operations. When stage 1 of `route-workloads-through-exos` moves agent operations to exOS, skill delivery moves with them to an exOS operation, so exOS applies policy and journals which skill digest went into which workspace. Macus never keeps a direct path beside exOS. The exOS operation is a separate exOS change.

## Capabilities

### New Capabilities

- `agent-skills`: the skill format Macus accepts, the library, the generated cassette, installation into an instance, the installed-skills read, scopes, limits and the move to exOS.

### Modified Capabilities

- `client-cli`: adds the `macus skills` command group, as owner-local administration like `macus server token`.

## Impact

- **Swift:** the `skills` command group in `MacusCLI`, a strict reader for `SKILL.md` front matter, the content digest, the store under `<state-dir>/server/skills/` with its catalog, and docs.
- **Server:** a `Macus.Skills` catalog reader, the `macus_skills` document generator, reloading the cassette when the catalog changes, `Macus.Dex.SkillsExecutor` for `skill_<name>` and `skills_installed`, and the two new scopes in `Macus.Auth.Token`.
- **Dependencies:** no new ones. tama_dex stays at 0.1.x, because the operation IDs fit `tama-operations/1`. The SFTP client is already in `opsmaru_incus`.
- **Guest and exOS:** no change in this change. The follow-up exOS operation for delivery is tracked in the design.
- **App:** no change. `MacusApp` changes nothing except its own enrollment and terminal input, so it cannot add skills. A read-only skills view is possible later.
- **Not in this change:** installing into a project's skill folder inside a checkout, adding skills from a Git URL, agents proposing skills, removing a skill from an instance, skills for Opsmaru cloud workspaces, and delegated agents querying Macus themselves.
