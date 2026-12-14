# Tasks

Start after macus#87’s `add-server-store` provides the owner control socket, upmaru/exos `add-agent-skills` defines the `skills.sources.*` operations and stage 1 of `route-workloads-through-exos` routes owner operations to ExOS. Coordinate the MCP result schema with exos#23 and the existing credential, approval and delegation contracts with macus#87.

## 1. Commands

- [ ] 1.1 `macus skills sources add|refresh|remove|list` and paged `macus skills list [--source NAME] [--limit N] [--cursor TOKEN]` in `MacusCLI`, with human and `--json` output and the `client-cli` exit codes. Verification: argument tests for mutually exclusive source kinds, git-only flags and invalid limits before opening any socket (exit 2). Test omission of `ref`, explicit branches and `ref_unresolved`.
- [ ] 1.2 `STATE/server/control.sock` handlers that run the ExOS operations as the owner and return ExOS's result unchanged. Verification: control socket tests for a foreign UID and a public gateway request, plus server tests against a stub ExOS for success, each ExOS refusal and `exos_unavailable`, and that `/mcp` never offers source mutations to a bearer token. Test filtered inventory across 500 entries, JSON cursors and invalidation.

## 2. Folder sources

- [ ] 2.1 Map `--folder` with `map_bind_source` and refuse `not_shared` with guidance. Verification: tests shared with Docker bind-mount mapping for a folder inside a share, outside every share, and reached through a symbolic link.

## 3. Gateway and approval

- [ ] 3.1 Accept explicit `skills.read` and `skills.install` in owner token issuance, verification and signed forwarding. Verify macus#87 default, existing and revoked credentials, non-owner redaction, denied batch mutations and independent scope and host-grant failures.
- [ ] 3.2 Adopt the shared MCP result schema. Test exact and ranked discovery with no schemas, the `team/3d-modeling` fixture, source restrictions, routing identity, standalone approval, changed digests, modified contents and lost replies without retry.
- [ ] 3.3 Extend the macus#87 plan sheet. Verify a combined profile, worktree and skills request, independent grants, all resolved entries and existing fields, absent selections, incomplete previews, source refresh, unchanged plan digest submission, provider and mount checks, and failed installation with task `not_run`.

## 4. Docs and checks

- [ ] 4.1 `docs/skills.md` (registering sources, folder sources and shares, refresh, how agents find and install skills through ExOS) and `docs/cli.md`.
- [ ] 4.2 Document explicit scope issuance and keep macus#87’s local `macus skill install` and `macus skill show` working offline. Verify CLI help and offline tests.
- [ ] 4.3 Run `Integration/scripts/check.sh` and strict OpenSpec validation.

## 5. Hardware acceptance (Apple Silicon, isolated state, explicit opt-in)

- [ ] 5.1 With ExOS skills available, add a git source and a Mac folder source with `macus skills`, confirm `macus skills list` shows their skills, refresh the folder source after an edit, and confirm a refused folder outside the shares changes nothing. Review the exact plan in the app and confirm an explicitly scoped external agent can find only permitted skills. Acceptance of installation itself belongs to upmaru/exos `add-agent-skills` task 5.
