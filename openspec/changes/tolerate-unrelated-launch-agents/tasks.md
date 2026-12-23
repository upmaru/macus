# Tasks

## 1. Conflict scan

- [x] 1.1 Judge property lists in the shared LaunchAgents folder by content when the strict read refuses them, keep every conflict and warn once about files that cannot be checked; verify with startup tests for an unrelated file owned by another user, a symlink, a malformed and an unreadable file, and for foreign, symlinked and unverifiable files that target the state.
- [x] 1.2 Bound how much of such a file is read; verify with a reader test at and above the limit and startup tests for unrelated and state-targeting oversized files.
- [x] 1.3 Describe the scan in `docs/cli.md`; verify the text against the tests.

## 2. Verification

- [x] 2.1 Run `Integration/scripts/check.sh`, including `test-install.sh` on a Mac whose LaunchAgents folder contains an unrelated property list owned by another user, and `mise exec -- openspec validate --all --strict --no-interactive`.
