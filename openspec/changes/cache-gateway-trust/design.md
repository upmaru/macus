# Design

## Context

See [proposal.md](proposal.md). `Macus.Proxy.Host.authorize/2` and `valid?/3`, `MacusWeb.LiveSocket` and `Macus.Docker.Peer.resolve/3` call `Macus.Proxy.Trust.lookup/4`. `Macus.Docker.Peer.valid?/3` and the Docker revocation sweep (`Macus.Docker.Revocation`, commit 7265412) call `Trust.snapshot/1` and `lookup_in/3,4`. Each call reads both trust files today:

1. `Macus.PrivatePath.private_dir/2` on the gateway directory: one `lstat`, then one per ancestor up to `/`, plus the `readlink` calls for the macOS `/var` and `/tmp` aliases;
2. `private_entry/3` (one `lstat`), `File.stat/1` and `File.read/1` on each file;
3. a JSON decode and validation of every entry, and a check that no fingerprint is in both files.

`Trust` is a GenServer started once by `Macus.Proxy.child_specs/0` whether or not the server is serving. It serializes `update/3`, which reads, changes and atomically replaces the files (`PrivatePath.replace/2`, with `F_FULLFSYNC`). One process serves every store it is given: the serving gateway has one store, but tests use many state directories with the same process.

opsmaru_incus gives each host callback 1000 ms (`callback_timeout`), and each recheck `min(callback_timeout, recheck_interval / 4)`. In 0.2.10 and 0.2.11 an overrun is a denial or a revocation. That library behavior is not changed here.

## Goals / Non-Goals

**Goals:** a trust lookup that costs a few `lstat` calls and an ETS read while the store is unchanged; no weaker revocation (a removed certificate is refused on the next request); hand edits and unsafe stores still caught on the next lookup; evidence when a lookup is slow.

**Non-Goals:** changing how opsmaru_incus treats an overrun (upstream work); changing the trust file format, scopes, enrollment or bearer tokens; caching `Trust.entries/1` for the certificate administration routes; reproducing the incident's slow host on hardware; making the cache shared across BEAM nodes.

## Decisions

### 1. An ETS snapshot that only `Trust` writes

`Trust.init/1` creates a named, `protected`, `read_concurrency` ETS set. Its name is the process's registered name (`Macus.Proxy.Trust`). Lookups run in the caller and only read it. Every write (a reload, an update, a revalidation) happens in the `Trust` process, so writes are serialized with `update/3` and a snapshot can never be overwritten by an older one.

The key is `{gateway_dir, uid}`. The value holds the result of a full load (`{:ok, snapshot}` or `{:error, reason}`), the stamps taken for that load, whether they are settled (below), the monotonic time the load started and the store it was loaded for.

A cached error is kept like a cached snapshot. An unsafe or malformed store therefore trusts nothing without being re-read on every lookup, and it is re-read when its files change or at the next revalidation (decision 5).

Rejected: a cache inside each caller or the gateway config, which cannot be invalidated by `update/3`; `:persistent_term`, whose global GC on every update is wrong for a value that can change at runtime; leaving the snapshot in GenServer state, which would put every lookup through one process mailbox.

### 2. File stamps decide whether the snapshot still describes the disk

A stamp is taken with `File.lstat(path, time: :posix)` after the macOS alias rewrite `PrivatePath` uses:

- each trust file: `{major_device, inode, type, size, mode, uid, mtime, ctime}`, or `:absent` for a missing file;
- the gateway directory: `{major_device, inode, type, mode, uid}`. Its mtime and size are left out, because writing the enrollment token and redemption files beside the trust files changes them.

A lookup takes the three stamps and uses the snapshot only when they equal the cached ones and the snapshot is settled. Anything else, including an `lstat` error, asks `Trust` to reload.

**Settled.** Erlang reports file times in whole seconds, so a change made in the same second as the read, with the same size and inode (for example an in-place edit with `File.write/2`), would leave the stamp unchanged. As Git does with its index, the stamp is trusted only when the file's `max(mtime, ctime)` is earlier than the second at which the load started. Until then every lookup reloads, so for at most about one second after a change lookups go through `Trust`. ctime is in the stamp because the owner can back-date mtime but not ctime.

**What the stamps catch.** An atomic replace (by `update/3` or an editor) changes the inode. An in-place edit changes the size or ctime. `chmod` and `chown` change the mode or owner, and so does replacing the gateway directory or making it group-writable. All reload at once, and the reload's private-path checks reject an unsafe result.

**What they do not catch at once.** A change to an ancestor of the gateway directory (for example making the state directory group-writable) is not seen by the per-lookup stamps. It is caught at the next reload or revalidation, within 30 s. Every such change still needs an owner or root action, and the trust file itself can be changed only by its owner, which the file stamp detects.

### 3. Reloads go through `Trust`, once per burst

A lookup that cannot use its snapshot notes the monotonic time after its stamp comparison and calls `Trust` with `{:reload, store, since}`. The change it saw happened before `since`. The handler answers from the cached snapshot when that snapshot's load started at or after `since` (so it already reflects the change), or when the snapshot is settled and its stamps still match; otherwise it reloads. A burst of lookups after a change therefore causes one full read, not one per caller. Comparing generations instead would be wrong: a caller could see a change made after another caller's reload and be answered from that older reload.

A reload takes the start second, then the stamps, then runs today's full `load/1`. A change between the stamp and the read is seen by the next lookup, because the file's stamp no longer matches or is not settled.

The call has a 5 s timeout. If `Trust` does not answer, or exits, the lookup trusts nothing for that call. A request is refused and a recheck revokes, exactly as an unreadable store does today. The opsmaru_incus callback budget is shorter than 5 s, so it decides first in practice; the timeout only stops a caller from waiting forever.

If the ETS table does not exist (the `Trust` process is not running), a lookup reads the files directly, as today.

### 4. `update/3` replaces the snapshot before it replies

After `update/3` writes (or tries to write) the files, it reloads the store's snapshot in the same `handle_call`, before replying. Because the reply waits for the reload, a caller that removed a certificate sees it refused on its own next request. A lookup in another process that runs between the file rename and the reload sees a new stamp and calls `Trust`, so it waits for the update to finish and then gets the new snapshot. Until the rename, the old file is the committed store, so the old snapshot is the right answer.

The reload reads back the file just written rather than deriving the snapshot from the written entries. This keeps one code path for building snapshots and reflects the disk exactly, even after a partial failure (one file written, the other refused).

### 5. Revalidation every 30 s

The `Trust` process reloads every cached store every 30 s, with the full checks. This bounds how long an ancestor change, or a fixed unsafe directory, goes unseen. A store whose gateway directory is missing is dropped from the table, so state directories removed by tests or by the owner do not stay cached. The interval can be set with the `revalidate_interval` start option (tests use it). The ancestor check also runs on the first lookup after the server starts, because the table starts empty.

This adds one full read per store every 30 s to the `Trust` process. It is never on a request path, except that a lookup needing a reload at that moment waits behind it.

### 6. Measured lookups

`lookup/3`, `lookup/4` and `snapshot/1` run inside `:telemetry.span([:macus, :proxy, :trust, :lookup], ...)`. Start metadata is `%{}` (plus `scope` for `lookup/4`). Stop metadata adds `cache: :hit | :reload | :uncached` and `result: :ok | :error`. A span that takes more than 250 ms logs one warning with the duration in milliseconds, the scope and the cache value. No certificate, fingerprint, entry or path is in the metadata or the log.

`:telemetry` is already a dependency through Phoenix. Nothing attaches to the event in this change; the warning is logged directly so the next incident leaves evidence without configuration.

### 7. What stays as it is

`Trust.entries/1` and `load/1` (used by the `/1.0/certificates` routes and by `update/3`) keep reading the files directly with the full checks. They run only for administration, and reading the files there keeps those routes exact. `lookup_in/3,4` are unchanged.

## Risks / Trade-offs

- **[A reload while the disk is slow still overruns]** → A reload is as slow as today's lookup. It now happens only after a change or at most once per burst, and the warning records it. The upstream fix is still needed.
- **[Ancestor changes are seen within 30 s, not at once]** → They need an owner or root action, the trust file stamps still catch any change to the store itself, and the documentation says so.
- **[One-second window after each change]** → Lookups in that window reload through `Trust`. Trust changes are rare, and reloads are deduplicated.
- **[Memory]** → One entry per store; the serving gateway has one. Entries of removed state directories are dropped at revalidation.
- **[A clock jump]** → A backward wall-clock jump can leave a snapshot unsettled longer, which only causes extra reloads. A forward jump does not mark a changed file settled before its stamp is compared, because the stamp comparison comes first.

## Migration Plan

No data migration. The table is built on demand after a start or upgrade. A rollback to a Macus without this change reads the same files.

## Open Questions

None.
