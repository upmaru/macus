# Tasks

Start after upmaru/exos `add-agent-skills` defines the `skills.sources.*` operations and stage 1 of `route-workloads-through-exos` routes owner operations to ExOS.

## 1. Commands

- [ ] 1.1 `macus skills sources add|refresh|remove|list` and `macus skills list` in `MacusCLI`, with human and `--json` output and the `client-cli` exit codes. Verification: argument tests that invalid combinations exit 2 before any socket is opened.
- [ ] 1.2 `runtime.sock` handlers that run the ExOS operations as the owner and return ExOS's result unchanged. Verification: server tests against a stub ExOS for success, each ExOS refusal and `exos_unavailable`, and that `/mcp` never offers source operations to a bearer token.

## 2. Folder sources

- [ ] 2.1 Map `--folder` with `map_bind_source` and refuse `not_shared` with guidance. Verification: tests shared with Docker bind-mount mapping for a folder inside a share, outside every share, and reached through a symbolic link.

## 3. Docs and checks

- [ ] 3.1 `docs/skills.md` (registering sources, folder sources and shares, refresh, how agents find and install skills through ExOS) and `docs/cli.md`.
- [ ] 3.2 Coordinate the command naming in design decision 3 with macus#87.
- [ ] 3.3 Run `Integration/scripts/check.sh` and strict OpenSpec validation.

## 4. Hardware acceptance (Apple Silicon, isolated state, explicit opt-in)

- [ ] 4.1 With ExOS skills available, add a git source and a Mac folder source with `macus skills`, confirm `macus skills list` shows their skills, refresh the folder source after an edit, and confirm a refused folder outside the shares changes nothing. Acceptance of installation itself belongs to upmaru/exos `add-agent-skills` task 5.
