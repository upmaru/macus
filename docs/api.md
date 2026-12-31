# Local API contract

The bundled `macus` client calls the [public runtime API](#public-runtime-api) over the Macus server's pinned HTTPS endpoint for `runtime`, `doctor`, setup readiness and every lifecycle, progress and health request of `macus start`, reads the control socket only to identify an already-serving daemon while `macus start` activates the services, and registers the standard Incus CLI with the server's HTTPS endpoint. See [the CLI reference](cli.md). It does not add daemon routes or implement workload operations. Behind the server, the Swift daemon serves two owner-only Unix sockets in its state directory, default `~/.tama/incus-mac`. `runtime.sock` controls the outer VM ([private runtime API](#private-runtime-api)). `incus.sock` carries unmodified Incus HTTP, WebSockets, exec, events and streaming operations. They are the server's backend, not a client interface. Possession of either socket grants privileged control of the Linux appliance, so keep them owner-only. The daemon opens no TCP listener and no SSH is used. The server opens the HTTPS gateway on loopback by default and may also open opt-in native Docker port mirrors on loopback.

## Docker Engine API

The same gateway serves Docker's `/_ping`, versioned `/vX.Y/...`, and BuildKit
upgrade routes `/grpc` and `/session` when the transport is `teals`. Docker
clients authenticate with a Docker-scoped TLS client certificate. See
[Docker client setup](cli.md#docker-client-setup) and the
[gateway Docker routes](server.md#docker-engine-api).

The owner route `/docker/engine` uses Macus bearer credentials. GET requires
`runtime.read`. POST requires `runtime.write`. An empty body or `{}` ensures
the engine and preserves the forwarding preference. The credential prepared
for the owner-local CLI also accepts `{"forward_ports":true}` to enable
forwarding during setup or `{"forward_ports":false}` to persist disablement
and close the Macus listeners. That credential receives an additional
`forwarding` object with `state` (`disabled`, `unavailable`, or `ready`),
optional `reason`, the `listeners` and `unsupported` arrays, and
`nested_publications: "guest_only"`. Each listener
reports its Mac port, status, and optional reason and upstream failure count.
See [published ports](docker.md#shares-and-published-ports).

## Public runtime API

The Macus server (see [the Macus server](server.md)) publishes the runtime API over its authenticated HTTPS gateway at `/runtime`, with no version in the path. It forwards the Swift lifecycle routes and handles Compose enrollment in the gateway. Every request needs a Macus bearer token (`Authorization: Bearer macus.<id>.<secret>`) with the route's scope, checked before the body is read or the private socket is used. An unknown path is 404 and a known path with another method is 405 with an `Allow` header, also before any private request.

| Method | Public path | Private route | Scope | Body |
| --- | --- | --- | --- | --- |
| GET | `/runtime/status` | `GET /runtime/status` | `runtime.read` | None |
| GET | `/runtime/capabilities` | `GET /runtime/capabilities` | `runtime.read` | None |
| GET | `/runtime/health` | `GET /runtime/health` | `runtime.read` | None |
| GET | `/runtime/config` | `GET /runtime/config` | `runtime.read` | None |
| GET | `/runtime/progress` | `GET /runtime/progress` | `runtime.read` | None |
| POST | `/runtime/create` | `POST /runtime/create` | `runtime.write` | Complete configuration |
| POST | `/runtime/start` | `POST /runtime/start` | `runtime.write` | Empty, or `{"remaining_seconds":N}` |
| POST | `/runtime/stop` | `POST /runtime/stop` | `runtime.write` | Empty or `{"force":false}` |
| POST | `/runtime/stop` | `POST /runtime/stop` with `{"force":true}` | `runtime.delete` | `{"force":true,"confirm":"force-stop"}` |
| POST | `/runtime/restart` | `POST /runtime/restart` | `runtime.write` | None |
| PUT | `/runtime/config` | `PUT /runtime/config` | `runtime.write` | Complete configuration |
| DELETE | `/runtime` | `DELETE /runtime` with `{"confirm":true}` | `runtime.delete` | `{"confirm":"delete-runtime"}` |
| POST | `/runtime/upgrade/plan` | `POST /runtime/upgrade/plan` | `runtime.read` | None |
| POST | `/runtime/upgrade` | `POST /runtime/upgrade` | `runtime.write` | `{"staging_id":"20261124T120000Z-0a1b2c3d"}` |
| POST | `/runtime/upgrade/rollback` | `POST /runtime/upgrade/rollback` | `runtime.write` | Empty, or `{"backup_id":ID}` |
| POST | `/runtime/upgrade/rollback` | `POST /runtime/upgrade/rollback` with `{"discard_data_since_upgrade":true}` | `runtime.delete` | `{"discard_data_since_upgrade":true,"confirm":"discard-data"}` |
| GET | `/runtime/backups` | `GET /runtime/backups` | `runtime.read` | None |
| POST | `/runtime/backups/prune` | `POST /runtime/backups/prune` with `{"confirm":true}` | `runtime.delete` | `{"backup_id":"20261124T120000Z-0a1b2c3d","confirm":"prune-backup"}` |
| POST | `/runtime/docker/compose/enroll` | Handled by the gateway | `runtime.write` | `{}` or `{"prefix":"myapp"}` |

An enrollment success returns `{"project":NAME}` with the newly reserved name. Macus saves the project's native placement before returning the name.

The gateway reads each body itself, at most 1 MiB (413 beyond that); no global parser runs on `/runtime`, `/1.0` or `/mcp`. `create` and `PUT config` need a complete schema 1 configuration object with exactly the fields below (`seed_path` optional, shares with `name`, `path` and optional `read_only`); a missing, unknown or mistyped field is a 400 `invalid_configuration` before dispatch, and the original bytes are forwarded so Swift applies its own range, path and state validation. A start budget is forwarded unchanged and the gateway's deadline covers it. Destructive requests need the confirm tokens shown; anything else is a 400 `confirmation_required` before dispatch. Upgrade, backup and staging IDs must have the form `YYYYMMDDTHHMMSSZ-` followed by 8 lowercase hex digits; anything else is a 400 before dispatch. `upgrade` names an upgrade the local client staged inside the state directory, so it is useful only to a client on the same host. `backups/prune` without `confirm` is forwarded as `{"confirm":false}`: Swift removes nothing and its 400 names the backups that depend on that one.

Swift's responses keep their status and JSON bytes, including the error envelope and 409 conflicts. The one change is that a runtime status object (from status, from mutations that answer with one, and the `status` of an upgrade or rollback result) loses the private `incus_socket` and `exos_socket` paths and gains the gateway's public endpoint and separate readiness:

```json
{
  "api_version": 1,
  "state": "ready",
  "last_error": null,
  "uptime_seconds": 42,
  "server_ready": true,
  "runtime_ready": true,
  "server_endpoint": {
    "url": "https://127.0.0.1:8443",
    "certificate_fingerprint": "<sha-256 of the gateway certificate>"
  },
  "incus_endpoint": {
    "url": "https://127.0.0.1:8443",
    "certificate_fingerprint": "<sha-256 of the gateway certificate>"
  }
}
```

The gateway answers whether or not the guest is ready: status stays readable and start stays available while the runtime is absent, stopped, starting or failed, and workload requests at `/1.0` fail with the shared gateway's bounded 502 "Backend is unavailable" instead of claiming readiness. When the Swift service itself cannot be reached, status is a 503 `unavailable` error that still carries `"server_ready": true` and `"runtime_ready": false`. Transport failures are 503 `unavailable` or 504 `timeout` with an `outcome` of `not_dispatched`, `read_only` or `unknown`; a request that may have been accepted (`unknown`) is never resent. The gateway keeps your connection open until a long request such as `start` or `upgrade` is answered, so set your client's own timeout to match. Revoking the bearer token ends an in-flight request within 5 seconds, but the Swift runtime keeps doing whatever that request started.

```sh
TOKEN="$(cat /Users/me/macus.token)"
curl --cacert "$STATE/server/gateway.crt" -H "Authorization: Bearer $TOKEN" \
  https://127.0.0.1:8443/runtime/status
curl --cacert "$STATE/server/gateway.crt" -H "Authorization: Bearer $TOKEN" \
  -X POST -d '{"remaining_seconds":600}' https://127.0.0.1:8443/runtime/start
```

### Host prerequisites

Macus never changes the runtime implicitly. Directory shares, resources and timeouts are configuration, and `PUT /runtime/config` requires a stopped VM: while it runs, Swift answers 409 `conflict` ("Configuration requires a stopped VM") and the gateway passes that through without stopping, restarting or changing anything. To add a share, stop the runtime, replace the complete configuration with the new share, then start it. Share paths must be existing absolute directories on the host; the guest exposes them under `/mnt/tama-shares/<name>`, and workloads use them only through standard Incus disk devices. Host support (Apple virtualization, nested virtualization) and live Incus evidence are read from `GET /runtime/capabilities`; nothing is provisioned to satisfy them.

## Private runtime API

The Swift daemon serves these routes on `runtime.sock`. They are the private backend of the public API above. `macus start` reads `GET /runtime/status` and `GET /runtime/progress` here only to identify a compatible daemon while it activates the service; it creates, boots and checks the runtime through the public API.

| Method | Path | Payload / response |
| --- | --- | --- |
| GET | `/runtime/status` | State, socket paths, uptime, optional last error and, once a ready guest of the state has been recorded, `upgrade_available` (its appliance or guest payload is older than the installed package's). `exos` holds exOS readiness: `state` (`ready`, `starting`, `unavailable` or `incompatible`) and, unless ready, `detail`. `problems` lists what the guest refused in the exOS state on the data disk, and is absent if there is nothing: `name` (`exos`, `keys` or a provider such as `exos-incus`), `reason` (`unsupported_storage`, `no_space`, `state_missing`, `state_unsafe`, `state_newer`, `root_state_present`, `mount_failed`, `other_host`, `checkpoint_key_damaged` or `other`) and `detail`, a sentence with what the owner can do. It can name a provider while exOS itself is `ready`. None of it changes the runtime's own `state` |
| GET | `/runtime/capabilities` | Host support and live Incus/workload evidence |
| GET | `/runtime/health` | Live guest protocol, Incus version/extensions and KVM, and guest identity: `guest_contract`, `payload_revision`, `appliance_id`, `incus_package` (full APK version with release, such as `7.0.1-r2`) and `storage` (`backend`; for ZFS also `pool_guid`, `layout`, `phase`). Identity fields are absent from older guests, and a field the guest cannot read is absent; absent means unknown. `exos` is as in status. `exos_seed` names the exOS seed on the appliance and never holds it: `state` (`absent`, `installed`, `pending`, `invalid` or `failed`) and, for an installed one, `sha256` and `reader_key_id`. `host_id` is the exOS host that the data disk belongs to, and `null` for a disk without one. Without the field it is not known. `exos_seed` is absent from appliances that take no seed. `exos_incus_access` says whether exOS can use Incus: `state` (`waiting`, `ready`, `refused`, `absent`, `unavailable` or `unknown`) and, if refused, `reason` (`state_damaged`, `not_valid`, `entry_removed`, `entry_exchanged`, `listener_conflict`, `listener_unavailable`, `incus_unavailable`, `no_authority` or `other`). It can be a minute old, names no project and no certificate, and is absent from appliances that take no list of agent projects |
| PUT | `/exos/seed` | The complete exOS seed, at most 64 KiB; answers with `exos_seed`, where `state` is `unchanged` if the appliance already had it, and without `host_id`. A seed for another host than the one of the data disk is a `conflict`. For the server only: the public API has no such route |
| PUT | `/exos/incus-access` | The signed list of agent projects, at most 64 KiB, passed on unchanged; answers with the same object as the next line. For the server only: the public API has no such route |
| GET | `/exos/incus-access` | All that the appliance reports about the access of exOS to Incus, asked for at this moment: `state`, `reason`, `start`, `certificate` (`fingerprint`, `generation`, `not_after`), `revision`, `generation`, `projects`, `skipped` and `corrected`. An appliance without the feature gives `state` `absent`. Without a ready runtime, during an operation or if the guest does not answer, it is an error 503. For the server only as well, because it names projects |
| PUT | `/exos/policy` | The baseline for exOS, one JSON object of at most 256 KiB, stored byte for byte; answers with the same object as the next line. **`200` alone does not mean that it is stored: only `state` `installed` with its `sha256` does.** An appliance with the same bytes changes nothing, and exOS never restarts for it. It can come before the seed. After an error `503` it may be stored or not, and the daemon does not send it again, so read the state first. For the server only: the public API has no such route |
| GET | `/exos/policy` | The baseline on the appliance at this moment: `state` (`installed`, `missing`, or `unsupported` for an appliance that takes none), `sha256` of its bytes or `null`, and `report`, which is exOS's own [report](https://github.com/upmaru/exos/blob/6cee675d91adbf1120f44fd5c574fa36fde3e0e1/openspec/changes/deliver-deployment-policy/design.md#4-the-report) unchanged, or `null` if there is none. `installed` says nothing about exOS: only the report says whether it has read these bytes and whether they are in force. Without a ready runtime, during an operation or if the guest does not answer, both requests are an error 503. For the server only as well |
| GET | `/runtime/config` | Complete configuration |
| GET | `/runtime/progress` | Read-only boot snapshot; not live readiness |
| POST | `/runtime/create` | Complete configuration; creates verified writable root and persistent data |
| POST | `/runtime/start` | Empty body, or optional `{"remaining_seconds":N}` |
| POST | `/runtime/stop` | Optional `{"force":false}`; waits for graceful shutdown |
| POST | `/runtime/restart` | No body; graceful stop, then start |
| PUT | `/runtime/config` | Complete replacement; only when stopped |
| DELETE | `/runtime` | `{"confirm":true}`; only when stopped; destroys Incus state |
| POST | `/runtime/upgrade/plan` | No body; read-only plan for upgrading to the installed appliance: `current`, the from and to catalog IDs and payload revisions, `upgrade_class` (`reversible` or `migrating`), the recorded and target Incus packages, the pool identity (`storage`), `data_copy` (`none`, `clone` or `full`), for a copy its `data_copy_reasons` (`incus_package`, `exos_state`, `exos_state_unknown`) and the free space needed. A refusal (ext4 state, older target Incus package or exOS state, unknown identity, too little space) is an error |
| POST | `/runtime/upgrade` | `{"staging_id":ID}`; verifies the staged root and seed, then replaces the root and boots it under the operation `upgrade`. Returns `backup_id`, the class, `data_copy`, the `inventory` comparison and the runtime status. Any failure after the stop restores the previous state |
| POST | `/runtime/upgrade/rollback` | Empty body, or `{"backup_id":ID,"discard_data_since_upgrade":BOOL}`; restores the named or latest restorable backup and leaves the runtime stopped. The replaced state becomes a new backup (`safety_backup_id`) |
| GET | `/runtime/backups` | `{"backups":[...]}`: each backup's ID, status, operation, time, class, catalog IDs, root Incus package, data copy, allocated bytes, whether it can be restored now and what that would restore, and which backups pruning it would make unrestorable |
| POST | `/runtime/backups/prune` | `{"backup_id":ID,"confirm":BOOL}`; removes that backup only when `confirm` is true |

States: `absent`, `stopped`, `starting`, `ready`, `stopping`, `failed`. Start/create/stop are idempotent when their postcondition is already satisfied. Lifecycle/configuration mutations return 409 during another mutation, except explicit force stop cancels an active boot wait; status remains readable. Initial boot allows 600 seconds by default; clients must use a matching response timeout. Stop never silently forces shutdown on timeout. Deletion leaves the externally supplied source image/seed and logs intact. Confirmed deletion records durable intent before touching owned files; daemon restart completes an interrupted reset. Invalid intent or unconfirmed incomplete state preserves data. A readiness failure may leave the outer VM running; explicitly stop it before recovery. Repeated start rechecks guest health before returning ready.

An upgrade holds the mutation gate until it commits or rolls back. During it `operation` is `upgrade`, explicit force stop is refused, and the Incus relay stays closed to the server and clients even after the new guest is healthy; the runtime becomes `ready` only once the upgrade commits. Start refuses a guest whose recorded contract is below the host's minimum with 409 `conflict` before boot. When the daemon starts with `upgrade.pending` or `rollback.pending` present, it undoes that operation before accepting any request and reports it as `last_error`; if it cannot, the state is `failed` and runtime changes are refused until the files are resolved by hand. [Appliance upgrade](cli.md#appliance-upgrade) describes the sequence as the CLI drives it.

Progress is readable while start is still running. `ready` is true only after live guest health, never because a serial marker or process launch occurred. `phase` is an allowlisted provisioning observation such as `image`, `storage`, `incus` or `expected_reboot`. Unknown marker versions are ignored. A legacy bootstrap may restart once after the current boot emits `MACUS_OBSERVATION v1 stage=kernel_transition state=expected_reboot` and the guest actually stops. The allowance is durable, is not replenished by a daemon restart, and is not a second start request. Stale serial lines do not authorize a restart. Explicit force stop cancels a pending restart. A current-boot `stage=failed` observation ends start at once with `unavailable`, naming the code and keeping disks and the running guest. For `code=incus_crashed` only, start first shuts the guest down (graceful, forced after `min(shutdown_timeout_seconds, 60)` s) and boots it once more within the same budget, reporting phase `incus_recovery`; a second crash in the same start fails. Once the current boot has reported `storage`, `incus` or `ready`, 300 s with neither health nor new serial output fails start with `timeout`. An empty start body keeps the saved readiness limit. A valid `remaining_seconds` value from 1 to 3600 bounds that boot and the expected restart by the smaller of the budget and the saved limit, without writing configuration. Invalid or unbounded budgets fail before boot.

```json
{
  "api_version": 1,
  "schema_version": 1,
  "state": "starting",
  "ready": false,
  "operation": "start",
  "phase": "packages",
  "elapsed_seconds": 12,
  "expected_reboot": false,
  "detail": null,
  "last_error": null
}
```

JSON uses snake_case. Configuration schema 1 requires every nonoptional field shown below. `seed_path` may be omitted or null; `read_only` defaults to true within a share. Swift initializer defaults and the generated template do not imply omitted-field defaults for configuration JSON; API clients can use the generated `config.json`:

```json
{
  "schema_version": 1,
  "cpu_count": 4,
  "memory_mib": 4096,
  "data_disk_gib": 32,
  "appliance_manifest_path": "/absolute/appliance/manifest.json",
  "seed_path": "/absolute/appliance/seed.iso",
  "nested_virtualization": true,
  "shares": [],
  "readiness_timeout_seconds": 600,
  "shutdown_timeout_seconds": 60
}
```

A share is `{"name":"workspace","path":"/absolute/project","read_only":true}`. Names contain ASCII letters, digits, `_` or `-`, up to 36 bytes; paths must be existing directories. The guest exposes them under `/mnt/tama-shares/<name>`; callers use standard Incus disk devices to pass them to workloads. Shares never appear implicitly.

Resource bounds: 1–64 CPUs (also limited by VZ), 512–262144 MiB RAM (also limited by VZ), 1–16384 GiB data, 1–1800 second readiness and 1–300 second shutdown. Updates cannot change appliance/seed identity or shrink data. Growing the disk preserves bytes. The next boot grows recognized ext4 or expands an owned ZFS vdev; it never shrinks or recreates a pool.

Error envelope: `{"error":{"code":"conflict","message":"A runtime mutation is already in progress"}}`. Codes: `invalid_request`/`invalid_configuration` (400), `not_found` (404), `conflict` (409), `unavailable`/`io` (503), `timeout` (504). Invalid JSON yields 400. Control requests use HTTP/1.0 or 1.1 with one request per connection, at most 16 KiB headers and 1 MiB body. Chunked transfer and duplicate lengths are rejected. Incus traffic has its own stream socket and does not inherit control HTTP restrictions.

## tama-machine integration

On Linux, connect directly to native Incus. On macOS, run `macus start` (or rely on its launchd jobs), then use the server's public endpoint from `server/endpoint.json` and pin its `certificate_fingerprint`. Read capabilities and status, create with the appliance configuration if absent and start, all through the [public runtime API](#public-runtime-api) with a bearer token of the right scopes. Then talk to `incus_endpoint` as an ordinary HTTPS Incus server with a client certificate the gateway trusts. Existing Incus SDKs work unchanged. Do not create a second workload API, and do not connect to the private sockets.

```sh
STATE="$HOME/.tama/incus-mac"
macus server token issue --principal tama --scope runtime.read --scope runtime.write \
  --expires-in 30d --output /Users/me/tama.token
TOKEN="$(cat /Users/me/tama.token)"
curl --cacert "$STATE/server/gateway.crt" -H "Authorization: Bearer $TOKEN" \
  https://127.0.0.1:8443/runtime/status
curl --cacert "$STATE/server/gateway.crt" -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' \
  --data-binary @/absolute/appliance/config.json https://127.0.0.1:8443/runtime/create
curl --cacert "$STATE/server/gateway.crt" -H "Authorization: Bearer $TOKEN" \
  -X POST -d '{"remaining_seconds":600}' https://127.0.0.1:8443/runtime/start
```

`--cacert` works for the generated default identity; with an operator certificate, verify the fingerprint from `server/endpoint.json` instead. Register the macOS Incus CLI, which has no implicit local server, with `macus client setup`. It adds an HTTPS remote for the endpoint, enrolls the client certificate with a bound single-use token and changes the default remote only with `--set-default`. Use a dedicated `INCUS_CONF` directory for test clients:

```sh
macus client setup --remote macus --set-default
incus list
```

Another machine enrolls with a token from `macus server trust token issue` and plain `incus remote add` (see [the Macus server](server.md)). A remote that still points at `unix:$STATE/incus.sock` from before the server is reported as a conflict, not changed; remove it with `incus remote remove NAME` or choose another `--remote`.

The runtime performs no instance/image/profile/project/network/storage/remote/transfer translations. Standard Incus artifacts remain portable to remote Incus hosts.
