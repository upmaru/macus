# Tasks

## 1. Spikes (no product code)

- [ ] 1.1 On Apple Silicon with isolated state, open Incus SFTP to a container and to a VM with `Opsmaru.Incus.file_sftp/2`. Confirm that `mkdir`, file writes with mode and ownership, `lstat` and `readdir` work as root inside the instance, and whether renaming a folder onto an existing empty and non-empty folder is refused. Record the result in design decision 7.
- [ ] 1.2 For the current releases of Claude Code, Codex and pi, record the version and confirm in an instance which user-level folders each agent discovers skills from, including `<home>/.agents/skills`. Correct the layout table and the `codex` mapping before implementation if they differ.
- [ ] 1.3 Measure `Tama.Dex.load/3` for a generated `macus_skills` document of 1000 skills with 1024-character descriptions: document size, load time and search time. Confirm the profile accepts the document and that an empty library unloads cleanly.

## 2. Library (Swift CLI)

- [ ] 2.1 Strict `SKILL.md` front-matter reader for `name` and `description`, with fixtures for every scalar form, skipped agent-specific keys and each refusal in design decision 3, reported with line numbers.
- [ ] 2.2 Skill folder walk with the limits and file rules in design decision 3, and the manifest digest in decision 4, with tests that a digest ignores source path and modification times.
- [ ] 2.3 Store under `<state-dir>/server/skills/`: `flock` writer lock, object trees written and renamed into place, atomic `catalog.json` replacement with the next revision, and removal of unreferenced objects. Test a crash between each step.
- [ ] 2.4 `macus skills add|list|show|remove` with human and `--json` output and the exit codes of `client-cli`. Verify that the commands contact no service and work while the server is stopped.

## 3. Cassette (server)

- [ ] 3.1 `Macus.Skills.Catalog`: read and validate `catalog.json`, verify each object against its digest, and report entries left out.
- [ ] 3.2 `macus_skills` document generator: operation IDs, summaries, descriptions, scopes, bounds, identity, `x-macus-skill` and the shared schemas, validated with `Tama.Dex.Profile.validate/1` in tests.
- [ ] 3.3 Load at start through `Macus.Dex.Bootstrap`, reload on catalog change before `search` and `execute` with one reload for concurrent callers, unload when empty, and keep the previous cassette when the catalog is invalid.
- [ ] 3.4 Add `skills.read` and `skills.install` to `Macus.Auth.Token` and `macus server token issue`. Verify that search shows skills only to callers holding `skills.install` and `incus.write`, and that older tokens see no change.

## 4. Delivery (server)

- [ ] 4.1 `Macus.Dex.SkillsExecutor` registered for source `macus_skills`, implementing the install steps in design decision 7: digest check, per-folder lock, SFTP session, root creation, marker check, staged write with streaming hash check, marker, rename and staging cleanup.
- [ ] 4.2 Results and errors: `installed`, `unchanged`, `not_found`, `digest_changed`, `conflict` (`different_digest`, `unmanaged`), `invalid_target`, `unavailable`, `store_corrupt` and `outcome_unknown`. Test each against a scripted SFTP peer, including a lost reply after rename, and verify nothing is retried.
- [ ] 4.3 `skills_installed` with the `library` states and bounds in design decision 8.
- [ ] 4.4 Deadline and concurrency limits, telemetry without names, descriptions or paths, and access-log entries through the existing MCP logging.

## 5. Docs and checks

- [ ] 5.1 `docs/skills.md` (adding skills, the format Macus accepts, agent folders, scopes, how an orchestrator searches and installs), and updates to `docs/cli.md`, `docs/mcp.md`, `docs/mcp-operations.md` and the README.
- [ ] 5.2 Run `Integration/scripts/check.sh` and strict OpenSpec validation.

## 6. Hardware acceptance (Apple Silicon, isolated state, explicit opt-in)

- [ ] 6.1 Add three skills, then search for one through `/mcp` with a token holding `skills.install` and `incus.write`, and install it into a container for `claude_code` and into a VM for `pi`. Confirm each agent, installed in the instance, discovers only that skill.
- [ ] 6.2 Install the same skill again and confirm `unchanged`. Replace it in the library and confirm `expected_digest` gives `digest_changed` and a new install gives `conflict`. Stop the instance mid-install and confirm no partial folder is visible to the agent.

## 7. exOS delivery (after `route-workloads-through-exos` stage 1)

- [ ] 7.1 Coordinate exOS `add-skill-delivery`, then switch the executor's steps 3–8 and `skills_installed` to exOS, keeping the operation contract. Verify skill operations report `exos_unsupported` and never write directly when exOS lacks the operation, and repeat 6.1 and 6.2 through exOS.
