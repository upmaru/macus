# Tasks

Start after `add-server-store` provides the store and control socket, `add-app-distribution` provides the bundled `macus`, Set Up and the command line tool, `add-model-providers` provides `macus models add`, and `add-agent-provisioning` provides the delegation skill. Unit, CLI and app tests do not establish guest behavior; hardware acceptance uses isolated state directories.

This change is in the first release (`add-agent-provisioning`, design decision 9).

## 1. Rules

- [ ] 1.1 Update `AGENTS.md` and `openspec/config.yaml` with the app's bundled-`macus` actions in design decision 10. Verification: strict OpenSpec validation passes.

## 2. Startup

- [ ] 2.1 Add `macus start --progress json` and `--progress-file` with the header and result lines. Verification: tests for each stage state, bytes, a failed stage, Control-C, owner-only mode, distinct run IDs and preservation before replacement under the lock.
- [ ] 2.2 Add `macus start --plan [--json]`. Verification: tests that it writes nothing and takes no lock, for empty, cached and ready states.

## 3. Bridge and tokens

- [ ] 3.1 Add `macus mcp` with pinned TLS, per-request token reads, eight requests in flight, event-stream replies and `macus_unavailable`. Verification: tests against a gateway fixture for search, execute, a notification, a restart on a new port, a revoked token and that no body reaches stderr or logs.
- [ ] 3.2 Add `macus mcp client add|remove|list` and the `delegation` profile, and confirm the printed commands against pinned Claude Code and Codex versions. Verification: CLI tests for modes, no secret in the stored client, revocation of the previous token, exact scopes on initial issuance and rotation for all four combinations of policy drafts and previews, unchanged existing credentials, no skill or toolchain scopes, and a `delegation` token refused `incus_instance_exec` and native routes.

## 4. App

Exercise the Macus adapter in `upmaru/opsmaru-desktop` with Macus fixtures. Qualify the assembled product separately.

- [ ] 4.1 Add the first-run flow with installation detection and the plan on Welcome. Verification: app tests that nothing is written before Set Up and that another installation skips to Connect.
- [ ] 4.2 Run setup detached, follow the progress file and resume on launch. Verification: app tests with recorded progress files for running, ready, failed and interrupted runs, and a test that the app never opens the private sockets.
- [ ] 4.3 Add the progress view: overall bar, steps with explanations, download and phase detail, failure, Try Again and Copy Diagnostics. Verification: app snapshot tests in light and dark appearance.
- [ ] 4.4 Add Connect and Ready. Verification: app tests that Continue needs enrollment, a failed check registers nothing, Copy issues a token only once per client, the clipboard never holds a secret and no file outside the state directory is written.
- [ ] 4.5 With central access disabled, verify local setup and agent pairing require no Opsmaru identity and create no machine registration. Test an unsupported helper version with no mutation.

## 5. Acceptance

- [ ] 5.1 Record the pinned desktop and runtime revisions. On a Mac with isolated state, install `Macus.app`, click Set Up, quit the app during the download, reopen it, finish setup, connect the app, add a model server on the local network, copy the Claude Code command and run it, install the skill, then run `add-agent-provisioning` acceptance 3.3 from that session. Verify Check and Add passes `--base-url` and the default credential needs no direct command grant. Record the time from Set Up to Ready. Verification: hardware acceptance record.
