# Macus server: HTTPS, trust and credentials

The Macus server (`server/`) is the one HTTPS gateway in front of the private
Swift runtime. It serves native Incus at `/` and `/1.0`, the runtime API and
the `/mcp` tools. This page covers where it listens, who it trusts and how
credentials are issued, rotated and revoked. All of its state lives in
`<state-dir>/server/` (0700), outside the package and outside the VM disks in
`<state-dir>/runtime/`.

The `macus server` commands described here are owner-local: they change only
files in `<state-dir>/server/`. They never start, restart or stop a service,
contact the runtime or Incus, touch VM disks or print a secret.

## Local HTTPS (the default)

Without configuration the gateway listens on `127.0.0.1:8443` only and
advertises `https://127.0.0.1:8443`. On its first start it generates its own
identity, an ECDSA P-384 certificate for `localhost`, `127.0.0.1` and `::1`,
in `server/gateway.crt` and `server/gateway.key` (0600). It never regenerates
it: once the server has published `server/endpoint.json`, a missing or
half-missing identity stops the server instead of silently replacing the
certificate clients have pinned.

After binding, the server atomically writes `server/endpoint.json` (0600): its
URL, advertised addresses, listen address, certificate and SHA-256
fingerprint, process ID, start time and build identity. It never contains a
key, token or socket path.

`macus start` also prepares the local CLI's own credential once: a
`macus-local-cli` bearer token with the `runtime.read`, `runtime.write` and
`runtime.delete` scopes, written only to `server/local-cli.token` (0600). Its
record in the server store holds the token's SHA-256 verifier, never the
token. Later starts keep a valid credential unchanged.

## Server store

The server keeps its own records in `server/macus.db` (SQLite, owner-only):
bearer tokens, agent clients, trust tokens, the Docker engine's state,
finished setup runs, the projects for agents, which agent has which one and what
agents asked for, the lists of agent projects, the certificates of exOS in
Incus (never a private key), the exOS host ID and the IDs of reader keys, each
with an append-only history of who changed it. The history of all of them is
in one table, `events`, in the order in which it was written.
Policy, drafts, approvals and journals stay in exOS, and Incus objects stay
in Incus. The `macus server token`, `macus server trust token` and
`macus mcp client` commands change it through the owner-only
`server/control.sock`, which the server serves only to its owner and never
through the gateway. With the server stopped they change nothing and say so;
start it with `macus start`.

The first start with the store imports the earlier `server/bearer-tokens.json`,
`server/trust-tokens.json` (with `trust-token-redemptions.json`) and
`server/docker.json` in one transaction, then renames each to `*.imported`.
Nothing is deleted. A file that is malformed or not owner-private stops the
start with the file and reason, and every file stays in place. A later start
that finds one of those files again refuses to run, so the two sources never
diverge. An earlier Macus finds only the `*.imported` files, so tokens issued
after the upgrade are unknown to it.

Show the current configuration:

```bash
macus server config show
```

### Data disk, backups and reset

Nothing in `server/` is on a VM disk:

| | Contains | Deleting the runtime (`DELETE /runtime`) |
| --- | --- | --- |
| `<state-dir>/server/` | The gateway's identity and trust, `macus.db` and the local CLI token | Keeps it, so tokens and enrolled certificates stay valid |
| `<state-dir>/runtime/` | The Linux system and the data disk with everything in Incus | Deletes it |
| `<state-dir>/backups/` | Earlier Linux systems, and a copy of the whole data disk where an upgrade or a rollback kept one | Keeps it |

The runtime's backups contain no file of `server/`, and a rollback does not
bring back earlier tokens or trust. `DELETE /runtime` needs the
`runtime.delete` scope, a stopped VM and `{"confirm":"delete-runtime"}`.

*Not available yet:* an appliance that keeps the journal of exOS and the private
key that signs it on the data disk. Both are then in each data copy, are deleted
with the runtime, and never enter `server/`. No released appliance does this.

### The exOS host ID and the reader key

*Not in use yet.* Macus makes these only for an appliance that can say which
host its data disk belongs to, and no released appliance can.

- **The host ID** is `macus-` and 32 random characters. Macus makes it once and
  keeps it in `macus.db`. It says nothing about you or this Mac, and it never
  changes.
- **The signing key** is `server/exos-signing.key`. exOS takes requests only
  from this key.
- **The reader keys** are the files in `server/exos-reader/`. exOS seals what
  agents send, the plans and the results with the public half. Only the file
  opens them.

**There is no second copy of a reader key.** If its file is lost, what was
sealed to it can never be opened again, not by Macus, exOS or its authors.
Who asked for what, when and how it ended stays readable, and instances,
volumes, networks and images are not affected. Macus then sends no request of
an agent to exOS until you have brought the file back or
[replaced the key](cli.md#macus-exos-reader-key-replace). It never makes another
key by itself. `macus runtime status` and `macus doctor` say what is wrong.

The runtime's backups hold the appliance's disks and none of these files. A
backup of this Mac should include the whole `<state-dir>/server/`.

**To move to another Mac, stop Macus and take the whole state directory.** What
happens with only a part of it:

| What you have | What Macus does |
| --- | --- |
| The data disk with a new `server/` | Takes the host ID from the disk, so exOS keeps its history. The reader key is reported as missing |
| `server/` with a new data disk | Keeps the host ID and the keys. The history of exOS was on the old disk |
| `server/` and the data disk of different installations | Sends exOS nothing, changes nothing and reports `other_host`. exOS does not start either, because the appliance compares the disk with its seed. Bring back the part that belongs to the other |

### The certificate of exOS for Incus

*Not available yet:* no release gives exOS access to Incus.

exOS uses Incus inside the VM with a restricted client certificate that covers
only the projects named for agents. The appliance makes it and keeps its private
key on the data disk. The server signs the list of projects and records each
list and each certificate, with its fingerprint and end and never its key.

| | Contains | Consequence |
| --- | --- | --- |
| A data copy in `<state-dir>/backups/` | The certificate and its private key, unencrypted | Whoever can read the copy has the key. Replace the certificate if that may have happened |
| `server/macus.db` | Fingerprints, lists and who changed them | Nobody can use Incus with it |

- **Reasons shown to the owner.** `macus runtime status` and `macus doctor` ask
  the server over its control socket for what exOS can use, for each project,
  and what to do. The gateway publishes only a state and a reason from a fixed
  set of words, in runtime health. No token can read more or replace the
  certificate.
- **Replacing.** Only the owner replaces it, with
  [`macus exos incus-certificate replace`](cli.md#macus-exos-incus-certificate-replace).
  Macus warns from 90 days before its end and never replaces it by itself. A
  replaced certificate stays recorded and is refused from then on, also when a
  rollback brings it back. If a backup restores a certificate that was lost,
  replacing it requires a fresh confirmation from Incus. A confirmation from
  before the restore cannot complete the request.
- **Which data disk.** Macus checks the host before using the appliance's report.
  If it cannot verify the running system's disk, it refuses replacement. While
  the runtime is stopped, Macus can record the request locally. Delivery waits
  until the host check succeeds.
- **A lost store.** Without its `macus.db` the server no longer knows earlier
  certificates, so it cannot revoke them. If a key may have been read, look for
  other certificates of exOS in the trust store of Incus and remove them. If the
  files of the certificate are damaged too, replacing it still works.
- **Not post-quantum.** Incus takes no such client certificate. The list of
  projects has an ML-DSA-65 signature.

## LAN or remote HTTPS

LAN access is never automatic. The gateway never binds `0.0.0.0` or `::`,
inspects no interfaces, and changes no router or firewall setting. To serve
another network, choose one address to bind, the URL clients will use, and a
certificate that names that URL's host:

```bash
macus server config set --bind-address 192.168.1.20 \
  --advertised-url https://macus.example.net:8443 \
  --certificate-file /Users/me/certs/macus.example.net.pem \
  --key-file /Users/me/certs/macus.example.net.key
```

That writes `server/gateway.json` (0600):

```json
{
  "advertised_url": "https://macus.example.net:8443",
  "bind_address": "192.168.1.20",
  "certificate_file": "/Users/me/certs/macus.example.net.pem",
  "key_file": "/Users/me/certs/macus.example.net.key",
  "schema_version": 1
}
```

The rules, checked by `macus server config set` and again by the server when
it starts:

- `--bind-address` is an IP literal; `--port` is 1 to 65535 (default 8443).
- A non-loopback bind needs `--advertised-url`, `https://HOST[:PORT]` with no
  path, query or user information, whose host is not a loopback name.
- The generated identity names loopback only, so a LAN or remote URL needs
  `--certificate-file` and `--key-file`, absolute paths given together. The
  key must be an unencrypted EC or RSA key readable only by you (0600); the
  certificate (optionally followed by its chain) must be yours and writable
  by nobody else. At start the server proves the key belongs to the
  certificate, that the certificate is currently valid and that it names the
  advertised host (DNS name or IP address). An EC key and its certificate
  must name their curve (P-256, P-384 or P-521), because TLS 1.3 negotiates
  only named curves. macOS's `/usr/bin/openssl req -newkey ec` writes the
  curve's parameters out instead, so create the key first:

  ```bash
  openssl ecparam -name secp384r1 -param_enc named_curve -genkey -noout \
    -out macus.example.net.key
  openssl req -x509 -new -key macus.example.net.key -sha384 -days 365 \
    -subj /CN=macus.example.net -addext subjectAltName=DNS:macus.example.net \
    -out macus.example.net.pem
  ```

The server reads `gateway.json` only when it starts; `set` and `reset` say so
and restart nothing. `macus server config reset` removes the file, returning
to the loopback defaults at the next start.

A gateway bound to a loopback, private (10/8, 172.16/12, 192.168/16, 100.64/10,
fc00::/7) or link-local address may advertise local addresses and names such
as `macmini`, as native Incus does. A gateway bound to a public address
advertises only public addresses and dotted DNS names.

### TLS implementation

The gateway listens with `teals` (TLS 1.3 on rustls) by default. The Docker
Engine API needs it: Docker clients end their input with TLS `close_notify`
and still read the engine's output, and OTP `ssl` loses that output.

`teals` refuses a few keys OTP accepts. An operator key on P-521, or an RSA
key outside 2048 to 4096 bits, fails the start instead of falling back; the
generated loopback identity (P-384) is always accepted. For such a key, run
`macus server config set --transport ssl` (`"transport": "ssl"` in
`gateway.json`) to listen with OTP `ssl` instead. Both serve the same
certificate files, trust, ALPN and client certificates, and only TLS 1.3,
but on `ssl` the gateway serves Incus only. Like every gateway setting, the
transport takes effect at the next start. Enrolled client certificates with
such keys cannot connect over `teals`; the server names them in its log when
it starts.

## Gateway trust, not guest trust

The gateway terminates TLS on macOS, so it alone decides who may use native
Incus. Its trust store is `server/trusted-certificates.json`. The guest's own
Incus trust store, certificates and addresses never grant or describe access:
an anonymous client sees only the gateway's synthetic identity, and a
certificate the guest trusts but the gateway does not is refused before any
guest request.

Enroll a client with a single-use enrollment token:

```bash
macus server trust token issue --name laptop --address macus.example.net:8443 \
  --server-certificate /Users/me/certs/macus.example.net.pem \
  --output /Users/me/laptop.trust-token
```

The token is written only to the new 0600 `--output` file; move it to the
client and redeem it there with the standard client:

```bash
incus remote add macus "$(cat laptop.trust-token)"
```

It expires after one hour by default (at most 30 days) and enrolls one
certificate once. `macus server trust token list` and `revoke ID` administer
unredeemed tokens. Enrolled certificates are managed with the standard
`incus config trust list` and `incus config trust remove` against the gateway.
`--server-certificate` is the gateway certificate clients pin: the operator
certificate, or `<state-dir>/server/gateway.crt` for the generated identity.

`macus client setup` enrolls the local incus client the same way without an
output file. It issues a five-minute token bound to the SHA-256 fingerprint of
the certificate `incus remote get-client-certificate` reports, and passes the
token to `incus remote add`. The server refuses a bound token from any other
certificate, and does not consume it, so seeing that command line enrolls no
one. A bound token whose certificate is already trusted succeeds without adding
a duplicate entry.

`macus server trust token issue --client-fingerprint SHA256` issues such a bound
token to a file, for a client that enrolls its own certificate. It takes the
address and server fingerprint from `server/endpoint.json` instead of
`--address` and `--server-certificate`.

### Certificate scopes

Each enrolled certificate has one scope. An `incus` certificate is a native
Incus client; a `docker` certificate may use only the Docker Engine API routes
and is refused on every native route that needs a trusted certificate. Every
certificate enrolled before scopes existed is an `incus` certificate. The
scopes are kept in separate files: `server/trusted-certificates.json` for
`incus` and `server/trusted-docker-certificates.json` for `docker`, so a Macus
older than scopes neither treats a Docker certificate as an Incus client nor
refuses its trust store. A fingerprint may appear in only one of them; one in
both makes gateway trust refuse every certificate until the files are fixed.

The server keeps a parsed copy of both files in memory and checks only their
metadata on each request and stream recheck. A change made through the
gateway (`incus config trust remove`, enrollment) replaces that copy before it
is answered. A hand edit, or a change of mode or owner, is read with the full
ownership and permission checks on the next request. A change to a directory
above `server/`, such as making the state directory group-writable, is noticed
within 30 seconds; until those checks pass again no certificate is trusted.
Each lookup emits the `[:macus, :proxy, :trust, :lookup]` telemetry span, and
one that takes longer than 250 ms is logged as a warning in the server log.

A Docker certificate is enrolled only with a bound token whose record in the
server store has the `docker` scope; `macus server trust token list` shows
each token's scope. `incus config trust list` shows Docker
certificates too, as ordinary clients described as `Docker Engine API only
(docker scope)`, because the native listing has no Docker scope. Gateway
trust, not the listing, decides their access, and a rename or description edit
keeps the scope. `incus config trust remove` revokes a Docker certificate:
new requests with it are refused at once and its open Docker streams end
within 5 seconds.

## Native Incus

Native Incus clients use the same HTTPS listener as the runtime API and `/mcp`,
at the canonical paths only: `/`, `/1.0` and `/1.0/*`. There is no `/incus`
prefix or other alias, and nothing else listens. Standard clients such as
`incus` connect unmodified, with no patch or Macus plugin. Requests,
WebSockets and raw upgrades reach the guest's `incus.sock` only after the
client certificate is found in gateway trust. Requests keep their method,
path, query, conditional headers, body and status, and errors arrive in
Incus's own shape. Hop-by-hop headers (`Connection` and the headers it names,
`Keep-Alive`, `TE`, `Upgrade`, `Proxy-*`), credentials and forwarding headers
are not passed on.

| Native path | Through the gateway |
| --- | --- |
| HTTP requests under `/1.0` | Relayed and streamed, including binary uploads and chunked downloads |
| WebSockets (`/1.0/events`, operation channels) | Data and Incus JSON control frames relayed both ways; ping/pong answered locally on each side; close codes and reasons preserved |
| `GET /1.0/instances/NAME/sftp` and `/nbd`, `GET /1.0/storage-pools/POOL/volumes/TYPE/NAME/sftp` and `/nbd` | HTTP/1.1 `Upgrade` switched to a byte tunnel only after the guest itself accepts it; bytes sent along with the handshake and binary traffic are preserved; half-close as below |

Half-close on SFTP and NBD tunnels depends on the gateway's `transport`:

- **Client first:** on `teals` (the default), TLS `close_notify` from the
  client is a half-close. The guest sees end of stream after the bytes sent
  before it, and what the guest writes afterwards still reaches the client. On
  `ssl` (OTP), `close_notify` ends the whole tunnel: the bytes before it still
  reach the guest, but nothing the guest writes afterwards reaches the client,
  so a client that expects more data must keep its write side open.
- **Guest first:** the client receives end of stream and can still send. The
  open direction stays up while data moves and closes once it has been quiet
  for 5 seconds; later bytes don't reach the guest.

A start, stop or restart of an instance is recorded in the
[gateway access log](cli.md#gateway-access-log) as `PUT
/1.0/instances/NAME/state`, whichever client sent it. The record has the
project, the status and the fingerprint of the client's certificate. It holds
no request body, so it doesn't show which of the three was asked for, or
whether a stop was forced. Status `202` means that Incus accepted the request,
not that the action has finished.

Creating an instance is recorded in the same way, as `POST /1.0/instances`. The
record doesn't show the name or the image of the new instance. A `202` comes
before any image download, so the instance may still fail to appear.

The gateway's identity differs from the guest's in four places:

- Anonymous `GET /` and `GET /1.0` are answered by the gateway itself and
  never reach the guest.
- An authenticated `GET /1.0` reports the gateway's certificate and
  advertised addresses instead of the guest's. Its `api_extensions` are
  limited to those the guest reports, the gateway implements and Macus lists
  in its `Macus.Proxy` `api_extensions` configuration (`server/config/config.exs`).
- `/1.0/certificates` manages gateway trust and redeems enrollment tokens. It
  never touches the guest's own trust store.
- If `incus.sock` can't be reached, native requests fail with
  `502 Backend is unavailable`, while `/runtime/status` stays readable (see
  [the API](api.md)).

Copies between Macus and another Incus server are run by a client that can
reach both, such as `incus image copy` or `incus copy`; the two Incus servers
move the data, and Macus advertises only the gateway's address. The other
server has no gateway certificate, so Macus admits it narrowly:

- **Instances, snapshots and volumes:** the other server may open a
  migration operation's WebSocket only when that operation is a running
  migration in the guest and the secret it presents is one of that
  migration's channel secrets. Exec and console sessions are never reachable
  this way. Instance copies use the `container_push` and
  `container_push_target` extensions, and volume copies use
  `storage_api_local_volume_handling` and
  `storage_api_remote_volume_handling`.
- **Images:** the other server may reach only the image's info and export (a
  pull) or the upload and its wait (a push), and only when the secret it
  presents matches an image token or upload operation pending in the guest,
  which the client created through the gateway. A server pushing an image
  may upload only the image itself: a JSON image request in its place (one
  that would make the guest fetch from elsewhere, publish an instance or
  mint a token) is refused with 403 before it reaches the guest. Pushing an
  image from Macus uses the `images_push_relay` extension.

Macus lists all of these copy extensions in its default `api_extensions`,
alongside `api_filtering` and `instance_get_full`, which the standard
client needs to list instances (0.2.6, upmaru/opsmaru-incus#85), and
`instance_create_start`, without which `incus launch` starts the new
instance a second time and fails with "already running" (0.2.7,
upmaru/opsmaru-incus#88). Since 0.2.9 it also lists the extensions of every
other route the gateway relays (projects, storage, networks, all-projects
listings, backups, and instance, file, copy and image options), because the
standard client refuses a command whose extension the server does not
advertise (upmaru/opsmaru-incus#94). The list matches
`Opsmaru.Incus.Gateway.Identity.supported_extensions/0` exactly, and
`gateway_test.exs` pins it, so a library release that implements more shows
up as a failing test rather than a silent change. Clients see each one when
the guest reports it. Clustering, `certificate_token`, `metrics`,
`project_access`, `instance_access` and `console_vga_type` stay hidden.
Backup uploads and exports are bounded by the gateway's 1 GiB stream limit.

The `/mcp` operations never copy between servers. The library leaves out
every client method that names another server and carries its certificate
or secrets (`MigrateInstance`, `MigrateInstanceSnapshot`,
`MigrateStoragePoolVolume`, `ExportImage` and the volume creation from a
migration), and it has not added composite copy, move or rename to its
catalogue. No operation input can name a server, URL, operation or secret,
so an operation can't make the guest dial an address it supplies. The
guest pulls an image for `incus_instance_create` only from a remote the
owner approves by name in `Macus.MCP.IncusHost` `:image_remotes` (HTTPS,
`simplestreams`, `incus` or `oci`); the server comes from that setting,
never from input. With no approved remotes, which is the default, the
operation refuses before the guest is asked.

This applies to `/mcp` only. A native client with a trusted certificate names
the image server in its own request, as `incus launch images:debian/13` does.
The gateway passes that request on unchanged and remembers no server from it,
so it approves nothing for `/mcp`.

Native streams have fixed limits:

| Limit | Value | When it is reached |
| --- | --- | --- |
| Concurrent native exchanges | 64 | The next native request is a `503 Gateway is at capacity`. `/runtime` and `/mcp` are not counted. A finished, failed or disconnected exchange frees its slot |
| Idle stream | 60 seconds without bytes in either direction | The exchange is closed |
| Silent WebSocket client | About 2 minutes without an answer to the gateway's pings | The connection is closed |
| Exchange lifetime | 24 hours | The exchange is closed, even if still active |
| Another Incus server taking part in a copy | 1 hour | Its exchanges close |
| Body per stream | 1 GiB, read 64 KiB at a time | The request or response fails |
| Revocation and expiry | 5 seconds | Open exchanges for a removed or expired certificate close |

A download can take longer than the idle limit, because every byte sent or
received restarts it. A request whose body stops arriving is closed at the
same limit.

The idle limit doesn't end a quiet shell or event stream, because Incus pings
the connections of every `incus exec` and event stream, and each ping restarts
it. Incus doesn't ping consoles, and `incus console` doesn't answer pings on one
of its two connections, so a quiet `incus console` still closes after 60
seconds.

The gateway itself pings every WebSocket client (shells, consoles and event
streams) every 8 seconds. Most WebSocket libraries answer by themselves, as long
as the client keeps reading. A client that sends nothing for about two minutes
is closed, even if it is still running. This can happen to a shell whose output
is held back that long, for example with Ctrl-S or a pager. Downloads, uploads,
file transfers and Docker streams carry no such pings.

A slow reader holds the guest back rather than making the gateway buffer.

The 24 hours apply to every native exchange: shells and consoles, and also
downloads, uploads and event streams that keep moving. Each one holds a slot
until it ends.

If a client vanishes without closing its connection, for example because it
lost its network, its shells and event streams close after about two minutes and
free their slots. It can take longer if a message larger than 256 KiB was on its
way. To end them sooner, remove the client's certificate, which closes its
connections within 5 seconds.

A quiet Docker stream has no pings. TCP keepalive should end one whose client
vanished after a little over two hours: macOS first waits two hours, then sends
6 probes 30 seconds apart. That time is calculated, not tested.

## Docker Engine API

On `teals` (the default), the same listener also serves the Docker Engine
API (`/_ping`, `/vX.Y/...`, `/session`, `/grpc`) to certificates with the
`docker` scope. On `ssl` those paths are unknown paths. Each request is
admitted from the certificate its TLS handshake proved: no certificate, or an
`incus` one, gets a Docker-shaped 403 before anything reaches the engine, and
a request while the engine is not ready gets a 503 that names its state
(`docker not set up: run macus docker setup`, `engine stopped`, and so on).

Eligible standalone creates run in the `macus-containers` Incus project when
the native target is available. Compose, ineligible creates, images, and
builds use the nested engine in `macus-docker`. The gateway routes subsequent
container requests to the instance's owning engine. See
[Docker on Macus](docker.md) for supported workflows.

Bind mounts work only through Macus shares. A bind source must be an
absolute, normalized path inside a share, and it maps to the same path under
the share's guest mount, `/mnt/tama-shares/<name>/...`; symbolic links are
resolved on the Mac and must stay inside the share. Anything else is refused
with a 400 and never reaches the engine.

Once a Docker request has been sent in full, the idle limit no longer ends
it, so its answer may stay silent, as `docker wait`, `docker logs -f`,
`docker events` and slow image pulls do. The answer ends at its own limit
instead, even if it is still sending:

| Request | Limit |
| --- | --- |
| Attached commands, `docker attach` and BuildKit builds | 24 hours |
| Followed logs, events, streaming stats and `docker wait` | 24 hours |
| Image pull, push, load and save, classic builds, `docker cp` and `docker export` | 1 hour |
| Everything else, including creating a container | 5 minutes |

Revoking a certificate ends its streams within 5 seconds. A client that leaves
a quiet attached command is noticed when the command next writes, or at the
limit.

Containers in `macus-containers` do not go through the engine, but the same
limits apply to them.

Docker requests are recorded in the gateway access log as `"protocol":
"docker"`, with the route template as `operation`, including requests
refused before the engine (without their path). The Docker processes run
under their own supervisor: if they fail repeatedly, Docker answers `503
docker unavailable` until the next start, and Incus, runtime and MCP keep
serving.

## Bearer tokens

`/mcp` takes scoped bearer tokens instead of client certificates (see
[the MCP guide](mcp.md)); the `runtime.*` scopes are also for the public
runtime API:

```bash
macus server token issue --principal laptop --scope incus.read --scope runtime.read \
  --expires-in 30d --output /Users/me/laptop.token
```

Scopes are `incus.read`, `incus.write`, `incus.exec`, `incus.delete`,
`runtime.read`, `runtime.write` and `runtime.delete`, plus the native Incus
scopes `incus.native.read`, `incus.native.write`, `incus.native.delete` and
`incus.native.admin`. `macus-local-cli` is reserved.

The `incus.*` scopes reach the shared composite Incus operations. The
`incus.native.*` scopes reach opsmaru_incus's one-to-one native operations
and are granted only when you name them: no other scope implies them, and
without one a native operation is neither listed by `search` nor run by
`execute`. `incus.native.admin` includes the guest's own certificate and
cluster operations. Those edit the trust store inside the guest, which never
grants access through the gateway (see
[Gateway trust, not guest trust](#gateway-trust-not-guest-trust)).

```bash
macus server token issue --principal ops --scope incus.native.read \
  --expires-in 1d --output /Users/me/ops.token
```

Tokens are
`macus.<id>.<secret>`; the store keeps the secret's SHA-256 verifier only, and
`macus server token list` shows neither.

`macus mcp client add NAME` issues the token of an agent client, with the
principal `agent:NAME` and one of two fixed sets of scopes (see
[the MCP guide](mcp.md#with-the-bridge)). `macus server token issue` refuses
that principal. The server issues the token and its client record in one
transaction, the command replaces `clients/NAME.token`, and only then does the
server revoke the client's earlier tokens. If a step fails, every token that
still works has a client record, so the next `add` or `remove` revokes it.

## Rotation and revocation

| Credential | Rotate | Revoke | Takes effect |
| --- | --- | --- | --- |
| Bearer token | Issue a new token, move clients to it, revoke the old one | `macus server token revoke ID` | Next request; open `/mcp` streams close within 5 seconds |
| Agent client token | `macus mcp client add NAME` | `macus mcp client remove NAME` | As above |
| Local CLI token | Revoke its `macus-local-cli` record; the next `macus start` issues a new one | `macus server token revoke ID` | As above |
| Client certificate | Enroll the new certificate, then remove the old one | `incus config trust remove` | Next request; active native exchanges end within 5 seconds |
| Enrollment token | Issue another | `macus server trust token revoke ID` | Next enrollment |
| Gateway certificate | See below | — | At the next server start |

Expiry is enforced the same way: an expired token or certificate is refused
on its next request and its open streams close within the same 5-second bound
(`Macus.Auth.Streams` for bearer streams, the shared gateway's
`recheck_interval` for native exchanges).

To rotate an operator gateway certificate, point the configuration at the new
files with `macus server config set --certificate-file ... --key-file ...` and
restart the server. Clients that pinned the old certificate must pin the new
one, for example by removing the remote and enrolling again with a new token.
The generated identity is replaced only deliberately: stop the server, remove
`server/gateway.crt`, `server/gateway.key` and `server/endpoint.json`, and
start it again; every client must then pin the new certificate.

## Diagnostics

No `macus server` command prints a token or verifier, in human or JSON output.
Secrets exist only in the files an issue command creates and in
`server/local-cli.token`. The server's logs omit credentials: they record each
request's method, path (without its query string) and status, never
authorization headers or bodies, and any logged parameter whose name contains
`token`, `secret`, `password` or `key` appears as `[FILTERED]`.
When sharing diagnostics, include `endpoint.json` and `gateway.json` freely,
but never the token files, `gateway.key`, `dispatch-digest.key` or an operator
key.
