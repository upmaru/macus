# Proposal

## Why

Every native request and every stream recheck asks `Macus.Proxy.Host` whether the client certificate is still trusted. Today each answer reads the gateway trust store from disk: `Macus.Proxy.Trust.lookup/4` walks the private-path check from the gateway directory up to `/` (about ten `lstat` calls and two `readlink` calls), then runs `lstat`, `stat` and `read` on both trust files and decodes and validates their JSON. With N open streams that is N full reads every 2.95 s, plus one or two per request, each taking a dirty I/O scheduler.

During the native OCI spike on 2026-11-27 (`docs/gateway-incident-2026-11-27.md`, upmaru/macus#37) a slow host pushed this lookup past opsmaru_incus's 1 s host-callback budget. opsmaru_incus 0.2.10 and 0.2.11, which Macus pins, treat an overrun as a denial. The result was bursts of `403 unauthorized` and `revoked`, and every open stream was torn down. The real fix belongs upstream: an overrun should answer 503 and be retried, not denied. But a lookup that does not read files on every call is much less likely to overrun at all, and the lookup gave no evidence of how long it took.

The `Trust` moduledoc promises "Reads happen on every request", and the server-gateway requirements only bound revocation, not how it is done. Changing the mechanism is a behavior change, so it is planned here.

## What Changes

- **The `Trust` process keeps a parsed snapshot of each trust store** in an ETS table that only `Trust` writes. A lookup reads the table and checks the store with one `lstat` of the gateway directory and one of each trust file. It does no `read`, no JSON decode and no ancestor walk while nothing has changed.
- **Any change on disk reloads the snapshot with the full checks.** A trust file whose device, inode, type, size, mode, owner, mtime or ctime differs, a gateway directory whose device, inode, type, mode or owner differs, or a file changed within the second its snapshot was taken, reloads through the `Trust` process. The reload is the full private-path check, read and validation used today, so hand edits and unsafe stores are still caught on the next lookup, and an unsafe or malformed store still trusts nothing.
- **`Trust.update/3` replaces the snapshot in the same call that writes the file.** A removed certificate is refused on the very next request, and the next stream recheck ends its streams, as today.
- **The ancestor check moves off the request path.** It runs on the first lookup of a store after the server starts, on every reload, and every 30 s in the `Trust` process, which also drops snapshots whose gateway directory has gone.
- **Lookups are measured.** Each lookup runs inside `:telemetry.span/3` (`[:macus, :proxy, :trust, :lookup]`), and one that takes more than 250 ms is logged with its duration, scope and whether it reloaded. Neither carries a certificate, fingerprint or entry.
- **`Trust.snapshot/1` uses the same cache**, so the Docker peer rechecks and revocation sweep stop reading files too. `Trust.entries/1` and the certificate administration routes keep reading the files directly.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `server-gateway` (introduced by the unarchived `add-elixir-server` change): adds how gateway trust is looked up per request and recheck, what forces a reload, and that lookups are measured.

## Impact

- **Server:** `Macus.Proxy.Trust` (the ETS snapshot, file stamps, reload, periodic revalidation, telemetry and the slow-lookup log), with its moduledoc; moduledoc wording in `Macus.Proxy.Host`, `Macus.Proxy`, `MacusWeb.LiveSocket` and `Macus.Docker.Peer` where they describe reads on every request.
- **Documentation:** `docs/server.md` (gateway trust: what a hand edit does and when it takes effect).
- **Not changed:** the trust file format and scopes, enrollment and token files, the revocation bound (new requests at once, open streams within 5 s), the public route contract, the shared library and its callback budget, `/runtime` and `/mcp` bearer checks, the Swift side and the guest.
- **Dependency:** none. opsmaru_incus stays at 0.2.11; the upstream fix for overruns is separate work in opsmaru_incus.
- **Acceptance:** server unit tests. No hardware acceptance is needed; the incident's slow-host condition is not reproduced on hardware.
