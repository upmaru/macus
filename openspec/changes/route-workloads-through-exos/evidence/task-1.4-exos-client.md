# Task 1.4: the server's exOS client

Fixture evidence only. No appliance, exOS process, VM or real Incus took part, and nothing in the application uses this client yet. Task 1.4 stays open because of the finding below.

| Part of the task | Code | Tests (`server/test/macus/exos`) |
| --- | --- | --- |
| Signing key and signer, shared vectors | `Macus.ExOS.Key`, `Macus.ExOS.Signer` | `key_test.exs`, `signer_test.exs` |
| Client `exos-*` headers and trailers removed | `Macus.ExOS.Headers` | `headers_test.exs`, `client_test.exs` |
| Mint client on `exos.sock`, one attempt per request | `Macus.ExOS.Client` | `client_test.exs` |
| Canonical host signed and sent | `Macus.ExOS.Client` | `client_test.exs` |
| Inline digests and signed trailers | `Macus.ExOS.Client`, `Macus.ExOS.Signer` | `client_test.exs`, `signer_test.exs` |
| Channels: join replies, heartbeat, capped reconnect, rejoin from the last cursor | `Macus.ExOS.Channels` | `channels_test.exs` |
| Forged and expired assertions refused | fixture router and verifier | `client_test.exs`, `channels_test.exs` |

The fixture verifier is written from the `gateway-assertions` requirements, shares no code with the signer and agrees with exOS's shared vectors. The Channels fixture is a Phoenix endpoint on a private Unix socket.

## Open: signed trailers do not pass Caddy

The exOS router is a Caddy. Measured with Caddy 2.7.5, the version exOS's gateway integration test names, as a reverse proxy between two Unix sockets over HTTP/1.1:

- Inline bodies and empty bodies arrive and verify.
- The Channels upgrade, a join, events and renewals pass.
- A request with the three signed trailers is answered 502 before it is complete, with "suspiciously long trailer after chunked body" in Caddy's log. A single trailer value of 4,040 bytes passed and one of 4,096 bytes did not. `exos-body-signature` alone is 4,412 characters.
- Shorter trailers are announced to the upstream, but their values do not arrive.

Such a request has no effect, so this fails closed. Bodies above 4 MiB or of unknown length cannot pass this router until `gateway-assertions` or the router changes. That is a decision for the contract, shared with exOS `add-routed-workload-providers` task 1.1.

## Not covered

- An exOS or router process, the guest helper and the `exos.sock` relay (tasks 1.1 and 1.2).
- Raw upgrades and Docker hijack through the client (stages 2 and 3).
- A gap when a topic is lost before its first event: exOS's join reply names no position, so the client reports a join without a cursor and the subscriber must read the state again.
