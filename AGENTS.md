# Project instructions

Use SwiftPM with strict Swift 6 concurrency and native swift-format. Keep the executable small and VZ code inside Sources/Macus/Virtualization. Use OpenSpec for substantial behavior changes; validate planning before implementation and keep hardware acceptance distinct from unit test success. Never implement workload operations Incus already provides, wrap a host VM CLI, or introduce cross-platform requirements.

The runtime, services and installation stay headless and never require an application. An optional native macOS client application (`MacusApp`, with its logic in `MacusAppCore`) is allowed. It is a client of the public gateway only: it never uses Virtualization.framework, owns the VM or a launchd job, opens the private sockets or runs `incus` or another installation's `macus`, and apart from its own enrollment, the owner's input to an instance terminal, a start, stop or restart of one instance that the owner confirmed, and the creation of one instance from an image that the owner chose and confirmed together with its source, sent through native `/1.0`, and the answers to agents' requests and the changes to their projects that the owner confirmed, sent through its bundled `macus`, it changes nothing by itself. It may run only the `macus` inside its own bundle, and each run needs an explicit owner action: checking for an installation, showing the start plan, setting up with `macus start`, reading the runtime status for diagnostics, its own enrollment token, and adding, listing, removing or issuing an agent's token (`add-first-run-onboarding`, decision 10), and showing or answering one waiting request of an agent, and listing, opening, changing or closing agents' projects (`allow-app-agent-requests`, decision 2). Opening or relaunching it runs nothing. Neither `Macus` nor `macus` may depend on it or on UI frameworks. The gateway's public routes are `/runtime`, native Incus `/1.0`, `/mcp` and the read-only `/live` channel.

Canonical checks: Integration/scripts/check.sh and `openspec validate --all --strict --no-interactive`. Hardware acceptance is explicit and opt-in; use only isolated state directories. Preserve Incus data on failures. Exclude `.integration/build` artifacts from commits and do not publish a formula with fake checksums.

Development tools are pinned in `mise.toml`. From the repository root, run `mise trust` and `mise install node npm:@fission-ai/openspec` once. Use `mise exec -- openspec ...` for OpenSpec commands in agents or shells without activation; `mise run spec:validate` runs canonical strict validation. See [development setup](docs/development.md).

## Git Flow

Use `develop` for integration and `main` for released history. Before creating a branch, check existing branches, open PRs and concurrent work for overlap. When updating an existing PR, keep its branch and base unless the user requests a change.

- For features, routine fixes, documentation and OpenSpec changes, create `feature/<description>` from the latest `develop`. Push the feature branch and target `develop` in the PR.
- Start `release/<version>` from `develop` and `hotfix/<description>` from `main`. Target `main` first, then bring the released changes back to `develop`.

Use these names even when an agent defaults to a prefix such as `codex/` or `pi/`. Include the branch and PR base in handoffs. Leave merges, release tags and publication of releases to the user unless explicitly authorized.

Do not treat incomplete hardware acceptance as a release.

## Pull requests

Open agent-authored pull requests as drafts while preparing the change. When the change is ready for hosted review, mark the PR ready yourself before starting the Greptile review loop. Respect a user request to keep a specific PR in draft. If Greptile does not start automatically, comment `@greptileai review`. Address actionable feedback, reply to and resolve review threads, and request another hosted review after fixes if Greptile is idle. Verify Greptile 5/5 on the current head, green CI, and zero unresolved threads before an authorized merge. Leave design proposals for the user to merge.

## Project coordination

Before choosing implementation work, use the `project-coordination` skill if installed from a trusted source. Always check the relevant OpenSpec tasks, dependencies and open pull requests for overlapping work. If the skill is unavailable, proceed using repository guidance and public evidence.

Keep task checkboxes and verification evidence in the repository that owns the work. After a confirmed merge or release, use the skill when available to refresh coordination records. Include only public information in branches, commits, pull requests, comments and shared logs.
