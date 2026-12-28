# Task 1.4: the server's exOS client

Fixture evidence only. No appliance, exOS process, VM or real Incus took part, and nothing in the application uses this client yet. Task 1.4 stays open: no upload has passed through the packaged router yet.

| Part of the task | Code | Tests (`server/test/macus/exos`) |
| --- | --- | --- |
| Signing key and signer, shared vectors | `Macus.ExOS.Key`, `Macus.ExOS.Signer` | `key_test.exs`, `signer_test.exs` |
| Client `exos-*` headers and trailers removed | `Macus.ExOS.Headers` | `headers_test.exs`, `client_test.exs` |
| Mint client on `exos.sock`, one attempt per request | `Macus.ExOS.Client` | `client_test.exs` |
| Canonical host signed and sent | `Macus.ExOS.Client` | `client_test.exs` |
| Inline digests, the signed end record, and the refusal of streamed bodies | `Macus.ExOS.Client`, `Macus.ExOS.Signer` | `client_test.exs`, `signer_test.exs` |
| Channels: join replies, heartbeat, capped reconnect, rejoin from the last cursor | `Macus.ExOS.Channels` | `channels_test.exs` |
| Forged and expired assertions refused | fixture router and verifier | `client_test.exs`, `channels_test.exs` |

The fixture verifier is written from the `gateway-assertions` requirements, shares no code with the signer and agrees with exOS's shared vectors. The Channels fixture is a Phoenix endpoint on a private Unix socket.

## Streamed bodies end with a record

The first version sent the length, digest and signature of a streamed body as HTTP trailers. The exOS router is a Caddy, and they did not pass it. Measured with Caddy 2.7.5 as a reverse proxy between two Unix sockets:

- A request with the three signed trailers was answered 502 before it was complete, with "suspiciously long trailer after chunked body" in Caddy's log. `exos-body-signature` alone is 4,412 characters.
- Shorter trailers were announced to the upstream, but their values did not arrive.
- Inline and empty bodies, the Channels upgrade, a join, events and renewals passed.

`gateway-assertions` now ends such a body with a signed record of 3,365 bytes instead. The client sends it, and the signer agrees with exOS's shared vectors: a valid record, one with a wrong length, one with a changed digest and one for another assertion. The trailers are gone.

**The client refuses these bodies.** One above 4 MiB or of unknown length is `:streaming_unavailable` before a socket is opened. The option `:streamed_bodies` lifts that, and only the tests set it. The refusal stays until upmaru/exos#71 has passed: these uploads from this client, through the packaged router, to a provider that verifies them.

## Not covered

- An exOS or router process, the guest helper and the `exos.sock` relay (tasks 1.1 and 1.2).
- Raw upgrades and Docker hijack through the client (stages 2 and 3).
- A gap when a topic is lost before its first event: exOS's join reply names no position, so the client reports a join without a cursor and the subscriber must read the state again.
