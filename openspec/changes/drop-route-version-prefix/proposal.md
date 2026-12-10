# Proposal

## Why

The owner decided that no Macus endpoint carries a version prefix: each endpoint's namespace is the name of its context. The public gateway already serves the Runtime context at `/runtime`, but the Swift daemon's private control socket still serves the same routes beneath `/v1/runtime`. That is the only self-defined versioned route in Macus, and it makes every public route forward to a differently spelled private one.

## What Changes

- Rule: Macus endpoints carry no version prefix, and a namespace is the name of its context (`/runtime` for the Runtime context). External protocols that Macus serves or consumes keep their own versioning.
- The private control routes move from `/v1/runtime/...` to `/runtime/...`, including `DELETE /v1/runtime` to `DELETE /runtime` and `GET /v1/runtime/events` to `GET /runtime/events`. A public route and the private route it forwards to now have the same method and path.
- The Swift daemon, the private probes of `macus start`, the Elixir server's runtime client, gateway, live runtime channel and Docker engine lookup, the integration scripts, the documentation and the active OpenSpec changes use the new paths.
- No `/v1` alias is kept. There are no releases or tags, and the CLI, daemon and server ship and are upgraded together in one package.
- `macus start` already refuses a daemon that answers 404 for `/runtime/progress` as incompatible. It now does the same for a 404 from `/runtime/status`, and no longer waits out its whole deadline when the daemon of a loaded launchd job is incompatible. An older daemon left running across a package change is reported promptly instead of as a timeout or a second registration.

Unchanged, because they are not Macus endpoint prefixes:

- `MACUS_OBSERVATION v1`, the guest serial line-protocol version.
- The `zfs-v1` storage layout marker and appliance identifiers that end in `-v1`.
- Docker Engine API version paths (`/vX.Y/...`) and native Incus `/1.0`.
- `api_version` and `schema_version` fields inside JSON bodies.
- Archived OpenSpec changes and recorded acceptance evidence in `docs/testing/*.json`, which are historical.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `incus-transport`: the control API is served beneath `/runtime`, and start promptly refuses a daemon without those routes.

## Impact

Swift `RuntimeRoutes`, `RuntimeEventsResponse` and `StartupCoordinator`; Elixir `Macus.Runtime`, `Macus.Runtime.Client`, `Macus.Live.Runtime`, `MacusWeb.Runtime` and `Macus.Docker.Engine`; their tests and fixtures; `Integration/scripts` and `Integration/qualification`; `docs/api.md` and `docs/development.md`. The active `add-elixir-server` change also modifies the `Control API` requirement. Its delta now names `/runtime` too, so archiving the two in either order keeps the new path, but whichever archives second must carry the other's scenarios. Runtime data, guest payloads and public routes are unchanged. Hardware acceptance is not part of this change.
