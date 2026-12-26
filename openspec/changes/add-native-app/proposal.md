# Proposal

## Why

Everything Macus knows is reachable only from a terminal. An owner who wants to see what is running, who is using the gateway and what the agents inside an instance are doing must combine `macus runtime status`, `incus list`, `incus exec … ps` and, once `add-gateway-access-log` lands, `macus server logs --follow`. None of these stays on screen, and none shows the three together.

Two things are missing:

- **A place to look.** A native macOS application can present runtime state, instances, the processes inside them and the access log in one window.
- **A way to be told.** The server answers questions; it does not announce changes. A client that wants current state must ask repeatedly. The server is a Phoenix application with `Macus.PubSub` already supervised and unused. Phoenix Channels over that PubSub give every observer the same real-time feed, with the server watching each source once however many clients are connected.

The existing project rules allow an optional Swift client. Update the client packaging rules before switching to GPUI. The runtime, services and headless installation stay independent of any desktop toolkit.

## What Changes

- **A live channel on the gateway.** The server mounts one Phoenix Channels socket at `/live`. Topics carry runtime state, the instance list, one instance's processes and resource use, and gateway access records as they are written. Each source is observed once by the server and published on `Macus.PubSub`; observation runs only while a topic has subscribers. The channel is read-only: it accepts no client event that changes anything.
- **The channel uses the gateway's existing credentials.** The `runtime` topic needs a bearer credential with `runtime.read`, as `/runtime` does. Topics that carry Incus data need a client certificate that gateway trust grants the `incus` scope, as native `/1.0` does; a `docker`-scoped certificate opens none of them. The `access` topic needs the owner-local credential, so it is readable by exactly who can read the log file. Revocation closes the socket within the existing bound, through a sweep of live sockets like the one that already ends Docker relays. No new scope or credential type.
- **The Swift daemon announces state changes.** A private streaming route on `runtime.sock` emits each change of runtime state, operation, phase or last error, so the server does not sample status.
- **An optional `Macus.app`.** Macus packages the Apple Silicon build of `upmaru/opsmaru-desktop`, a complete Rust and GPUI Kit client shared with Omacus. The client never uses Virtualization.framework or owns launchd jobs. Closing it leaves the local runtime running. No central account is required.
- **The app does not poll.** Overview, instance list and process views are driven by channel pushes. It reconnects when the server publishes its endpoint, not on a timer.
- **It has its own gateway identity.** The app generates its own key and certificate and enrolls it through the existing single-use bound enrollment token, after the owner confirms once. The owner can revoke it without affecting the `incus` CLI.
- **Inside an instance.** A live process list with known agent programs grouped first, with their working directory, age and resource use; and an interactive terminal over the native exec WebSocket.
- **Access log.** A live, filterable table. Live rows come from the `access` topic; history, and everything while the server is stopped, comes from the log files. Each record gains an `id` so the two are merged without duplicates.
- **Read-only in this change.** The app does not start, stop, create, delete or configure instances, and does not start, stop, reset or upgrade the runtime. The terminal is the one place the owner can act, and what they do there is their own Incus exec session. `allow-app-instance-actions` later allows a confirmed start, stop and restart, and `allow-app-instance-creation` the confirmed creation of one instance.
- **Project rules.** Keep the application outside the headless package and retain the public gateway boundary. Update the Swift reference checks when the shared client is ready.

## Capabilities

### New Capabilities

- `native-app`: the optional macOS application, its connection and identity, its views and its read-only boundary.

### Modified Capabilities

- `server-gateway` (introduced by the unarchived `add-elixir-server` change): adds the live channel, its authorization and its bounds. `/live` joins `/runtime`, `/1.0` and `/mcp` as a public route.
- `incus-transport`: adds the private runtime state stream.
- `service-delivery` covers separate application assembly. The `macus` executable and headless installation are unchanged.

## Impact

- **Depends on** `add-elixir-server` (gateway, trust, enrollment; implemented, unarchived), `add-gateway-access-log` (the log, its `id` key and its Swift reader; implemented) and the certificate scopes and `teals` transport from `add-docker-engine` (its tasks 3.2, 3.6 and 3.8; implemented, change still open). Desktop integration also needs a compatible upstream artifact and the checks in tasks 1.4 and 4.6. `add-docker-engine`'s remaining server tasks do not touch the gateway handler chain, so the two proceed in parallel; task 2.1 is rerun if that chain changes.
- **Server:** `MacusWeb.LiveSocket` and channels for `runtime`, `instances`, `instance:*` and `access`; publication of each access record from `Macus.Proxy.AccessLog`; `Macus.Live` observers (runtime stream reader, Incus events subscriber, per-instance process stream) under a supervisor that starts them on first subscriber and stops them after the last; registration with the bearer stream revocation watchers, and `Macus.Live.Revocation`, a certificate sweep of live sockets. No new dependency: Phoenix Channels and PubSub ship with Phoenix.
- **Swift daemon:** `GET /runtime/events` on `runtime.sock`, and `Macus.Runtime.Client` support for reading it.
- **Client ownership.** The desktop project owns the workspace, client state, platform adapters and UI tests. Macus owns its public gateway, compatibility fixtures and acceptance of the packaged client. The existing SwiftUI package remains a reference during migration.
- **Packaging.** Macus verifies a pinned desktop archive and assembles an ad-hoc signed client for development. The headless formula and `install-local.sh` fetch no desktop dependencies. See `add-app-distribution` for the bundled runtime and signed release.
- **Guest:** not changed.
- **Documentation:** `docs/app.md`, `docs/api.md` (the live channel and its topics), `docs/server.md`, `docs/architecture.md`, `README.md`, `AGENTS.md`, `openspec/config.yaml`.
- **Acceptance.** Replay the same gateway fixtures against the shared client. Record isolated Apple Silicon acceptance separately from Swift tests and release qualification.
