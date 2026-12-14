# Tasks

## 1. Routes

- [x] 1.1 Serve the private control routes beneath `/runtime` in `RuntimeRoutes` and `RuntimeEventsResponse`, and probe `/runtime/status` and `/runtime/progress` from `macus start`; verify the Swift route, transport, startup and upgrade tests use the new paths.
- [x] 1.2 Treat a 404 from `/runtime/status` as an incompatible daemon, like a 404 from `/runtime/progress`, and end the endpoint wait on that error; verify that a fixture daemon answering 404 is refused promptly, with and without a loaded launchd job, and is never replaced.
- [x] 1.3 Call the new private paths from the Elixir runtime client, gateway, live runtime channel and Docker engine lookup; verify the server tests, including the `docs/api.md` table test.

## 2. Consumers and documentation

- [x] 2.1 Update the integration and qualification scripts and their README.
- [x] 2.2 Update `docs/api.md`, `docs/development.md` and the active changes `add-container-dns`, `add-elixir-server` and `add-native-app`; leave archived changes and recorded evidence unchanged.

## 3. Verification

- [x] 3.1 Confirm that a repository search for `/v1` finds only the exclusions listed in the proposal.
- [x] 3.2 Run `Integration/scripts/check.sh` and `mise exec -- openspec validate --all --strict --no-interactive`.
