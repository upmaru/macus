# Tasks

A task is checked only when its implementation and its specified verification passed. No hardware acceptance is planned for this change.

## 1. Snapshot

- [ ] 1.1 Create the protected ETS table in `Trust.init/1`, add the trust file and gateway directory stamps, the settled rule and the full reload that records stamps, start second and generation. Verify that an unchanged store is answered with no `read` (a store whose bytes are swapped behind an unchanged stamp is not noticed while settled), and that the first lookup after start runs the full check.
- [ ] 1.2 Route lookups (`lookup/3`, `lookup/4`, `snapshot/1`) through the table, reloading through `Trust` with generation deduplication, a 5 s timeout that trusts nothing, and a direct read when the table does not exist. Verify a hand edit (in place, same second, same size) and an atomic replace are seen on the next lookup, and that a `Trust` process that does not answer trusts nothing.
- [ ] 1.3 Replace the snapshot inside `update/3` before replying. Verify that a certificate removed with `update/3` is refused by the next `Host.authorize/2` and `valid?/3`, and through the native gateway (`incus config trust remove`) on the next request.
- [ ] 1.4 Revalidate every cached store on the `revalidate_interval` (default 30 s) and drop stores whose gateway directory is missing. Verify that an ancestor made group-writable stops trust at the next revalidation, and that a removed state directory leaves the table.
- [ ] 1.5 Verify that an unsafe store trusts nothing through the cache: a trust file made 0644, replaced by a symbolic link, made malformed, and a group-writable gateway directory, each after a successful lookup.

## 2. Measurement

- [ ] 2.1 Wrap lookups in `:telemetry.span/3` (`[:macus, :proxy, :trust, :lookup]`, with `cache` and `result`) and log a warning for a lookup over 250 ms. Verify the events for a hit, a reload and an uncached read, the warning for a slow lookup, and that neither carries a certificate, fingerprint, entry or path.

## 3. Documentation and checks

- [ ] 3.1 Update the `Trust` moduledoc and the wording in `Macus.Proxy.Host`, `Macus.Proxy`, `MacusWeb.LiveSocket` and `Macus.Docker.Peer` that describes reads on every request, and `docs/server.md` (when a hand edit takes effect).
- [ ] 3.2 Run `Integration/scripts/check.sh` and `mise run spec:validate`.
