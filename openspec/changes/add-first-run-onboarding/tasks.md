# Tasks

These tasks are the **first version**: set up Macus from the app and connect the owner's own agent. The later version (design decision 11) has no tasks here.

The [proposal](proposal.md#prerequisites) lists what is met and missing. Sections 2 and 3 need only the merged server store and can start now. Section 4 also needs `add-app-distribution` 4.2 to 4.5. Unit, CLI and app tests do not establish guest behavior; hardware acceptance uses isolated state directories.

## 1. Rules and decisions

- [x] 1.1 Update `AGENTS.md` and `openspec/config.yaml` with the rule in design decision 10, limited to the first version. Verification: strict OpenSpec validation passes.
- [x] 1.2 **Owner decision:** choose what a connected agent may do (design decision 8). Record the choice there and write the exact scopes into the `mcp-bridge` spec. Verification: strict OpenSpec validation passes and the owner has approved the text. The owner chose option C on 2026-12-26: look only, with a switch that allows changes for one agent.

## 2. Startup, in this repository

- [x] 2.1 Add `macus start --progress json` and `--progress-file` with the header and result lines. Verification: tests for each stage state, bytes and their rate limit, a failed stage, a failed host check, a Docker failure, Control-C, owner-only mode, distinct run IDs, a held lock, preservation before replacement under the lock, a refused replacement, no secret in the file, and unchanged output without the new options.
- [x] 2.2 Add `macus start --plan [--json]`. Verification: tests that it writes nothing and takes no lock, for empty, cached and ready states.

## 3. Bridge and tokens, in this repository

- [x] 3.1 Add `macus mcp` with pinned TLS, per-request token reads, eight requests in flight, event-stream replies and `macus_unavailable`. Verification: tests against a gateway fixture for search, execute, a notification, a cancelled request, a full queue, an earlier handshake, a refusal without an ID, a restart on a new port, a revoked token and that no body reaches stderr or logs.
- [ ] 3.2 Add the agent client record with its state graph and `/control` routes to the server store, and `macus mcp client add [--allow-changes]|remove|list`. Change the command in `token_invalid` for a client's own file. Name the oldest Claude Code and Codex versions that should connect (design decision 7) in `docs/mcp.md`, and confirm the printed commands and the connection by running pinned versions of both, with the owner's agreement. Include a start while Macus is down, one while the gateway does not answer and one without a token file, and check that the agent connects afterwards (design, Risks). Keep the bridge running when its token file cannot be used, and limit `server/discover` to 2 seconds. Verification: server tests for the full graph and one event per change, and CLI tests for file modes, no secret in the stored client, revocation of the previous token, the exact scopes of both accesses on first issuance and rotation, changes allowed for one client while another stays look only, a rotation without `--allow-changes` that returns to look only, the access named in the output, a look-only token refused `incus_instance_exec` and an instance change, a bridge started without a usable token file, and a gateway that does not answer `server/discover`.

## 4. App, in `upmaru/opsmaru-desktop`

Built under that repository's own OpenSpec change, with the plan and progress examples recorded by section 2. Record the pinned revision and the packaged result here.

Macus pins desktop `604b5f532ab7fbd690fa8102a371e2cace8480c0`, which has the first run, Connect and Ready. The [packaged result](../../../Packaging/app/README.md#results-for-the-december-26-development-pair) covers the assembled app without a setup, an installation or an agent.

- [x] 4.1 Add the first-run flow: Welcome from files alone, then installation detection and the plan after Get Started. Verification: app tests that opening the app runs no helper, that nothing is written before Set Up, that an unfinished or failed run is shown even with a published endpoint, and that another installation skips to Connect.
- [x] 4.2 Run setup detached, follow the progress file and resume on launch, replacing the attached `start` request. Verification: app tests with recorded progress files for running, ready, failed, interrupted and cached runs, a reused process ID, and a test that the app never opens the private sockets.
- [ ] 4.3 Add the progress view: overall bar, steps with explanations, download and phase detail, failure, Try Again and Copy Diagnostics. Verification: app snapshot tests in light and dark appearance. *Open:* the view is built, and tests check its text and layout in both appearances. No test compares its pictures. They were only looked at.
- [ ] 4.4 **After 3.2.** Add Connect and Ready with the switch from design decision 8. Verification: app tests that Continue needs enrollment, Copy issues a token only once per client, the switch is off by default and changes one agent only, the access shown is the access issued, the clipboard never holds a secret and no file outside the state directory is written. *Open:* Connect and Ready are built and tested for the three kinds of agent. The link to the command line tool, and the endpoint, token and certificate path for clients that connect to an address, are missing. No test checks for files outside the state directory.
- [ ] 4.5 With central access disabled, verify local setup and agent pairing require no Opsmaru identity and create no machine registration. Test an unsupported helper version with no mutation.

## 5. Acceptance

- [ ] 5.1 Record the pinned desktop and runtime revisions. On a Mac with isolated state, install `Macus.app`, click Get Started and Set Up, quit the app during the download, reopen it, finish setup, connect the app, copy the Claude Code command and run it. From that session, list the instances, and check that running a command is refused. Turn on the switch and run one command in a test container. Repeat the connection with Codex. Record the time from Set Up to Ready. Verification: hardware acceptance record.
