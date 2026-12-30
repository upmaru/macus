# Design

## Context

The [Macus signer](https://github.com/upmaru/macus/blob/e319631c/server/lib/macus/exos/signer.ex) and ExOS verifier already agree on the request format. Provider sealing is a separate contract in [Macus #87](https://github.com/upmaru/macus/pull/87) and [ExOS #13](https://github.com/upmaru/exos/pull/13).

## Goals

Preserve enrolled clients and signed requests, qualify hybrid negotiation and ship the native crypto capabilities needed for X-Wing, both to seal provider keys and to open what exOS sealed to the reader key.

## Decisions

### 1. Gateway TLS

Keep `teals ~> 0.3.0` as the default transport, including its AWS-LC NIF. For the OTP `ssl` transport enable `x25519mlkem768`, X25519, P-256 and P-384 and configure client preference. Test actual negotiation on each transport. With usable shares for both groups, hybrid first selects hybrid and X25519 first selects X25519. A hybrid-only client must negotiate hybrid. A classical-only client must still connect. An offer alone does not guarantee selection.

Apply this policy to TLS that terminates in Macus on the gateway port, remote listener and control names on port 443. The SNI relay forwards preview TLS to `exos-caddy` under macus#86. Qualify that handshake at ingress under ExOS #13.

### 2. Runtime and packaging

The OTP 28.4+ and OpenSSL 3.5+ requirement is a separate deployment milestone for native crypto and hybrid TLS. At that milestone require `mlkem768` in `:crypto.supports(:kems)` and `mldsa65` in `:crypto.supports(:public_keys)` before opening listeners or changing state. Report `crypto_not_post_quantum` and the missing algorithm on failure. Keep the Teals signing API and existing key material.

Pin the build in `mise.toml`, CI and release packaging. Record the OpenSSL version loaded by `:crypto` in `macus-build.json`. Check actual library linkage and run the installed release without relying on a developer’s OpenSSL installation. Bundling ERTS alone does not establish that property.

**The upgrade is a pull request of its own, before every other use of the new runtime.** It changes no feature. If something breaks, the cause is then the runtime and nothing else, and it can be taken back alone. The reader key, `exos-seal/1` and the hybrid groups of task 1.2 follow in later ones.

#### What changes

| Where | Today | After |
| --- | --- | --- |
| `mise.toml` | Erlang 27.3.4.16, Elixir 1.19.5 for OTP 27 | Erlang 28.5.0.10, Elixir 1.19.7 for OTP 28 |
| OpenSSL, linked statically into Erlang's `crypto` | 3.5.7 | 3.5.8. No separate file and no Homebrew OpenSSL, before or after |
| ERTS in the release | 15.2.7.12 | 16.4.0.9 |
| CI | Installs what `mise.toml` pins | The same. No workflow changes, but its cache starts empty |
| `macus-build.json` | ERTS version and target | Also the OpenSSL version that `:crypto` reports |
| NIFs of `teals` and `exqlite` | Built for NIF version 2.17 | The same files. OTP 28 has the same NIF version |
| `tama_mcp` | 0.2.1 | A release that works on OTP 28 |
| `docs/development.md`, packaging documents | Name OTP 27 | Name OTP 28 |

`server/mix.exs` accepts Elixir 1.19.7 already, and requires it from now on. OTP 29 also has the algorithms. OTP 28 is the smaller step and the version line that exOS requires.

#### What breaks

Tried in a throwaway copy of `develop` at `49ca6c1`, without a network, with the versions above. The same copy on today's versions passes all 981 server tests.

- **33 of 981 server tests fail**, and everything compiles without a warning. With the first cause below repaired in the copy, one failure is left.
- **32 failures: `execute` on `/mcp` answers with an internal error, on today's path too.** `tama_mcp` saves the finished check of a tool's input as bytes while it compiles. On OTP 28 a compiled regular expression is a reference into the running system, and saved bytes no longer hold it. So every tool with a `pattern` in its input schema fails. The newest release, 0.2.2, has the same code, and its CI runs only OTP 27. This has to be repaired and released there first (task 2.3). Macus cannot work around it.
- **1 failure: another error for one kind of certificate.** An operator certificate that spells out its curve is still refused, but as `invalid_certificate` and no longer as `unnamed_curve`. The owner would lose the hint on how to repair it (task 2.4).

Found while doing it, on `develop` at `976fb61` with `tama_mcp` 0.2.3, where that failure is the only one of 1,177 tests:

- **The cause is wider than that test.** OTP 28 cannot parse any certificate or EC key that spells out its curve, as macOS's own `openssl req -newkey ec` writes them. OTP 27 could.
- **Such an enrolled client would have locked out every client.** The trust store is refused as a whole when one entry does not parse. The entry now stays readable: it can be listed and removed, and every other client keeps its access.
- **That client itself cannot connect.** `teals` always refused it. The optional `ssl` transport accepted it on OTP 27, and on OTP 28 Erlang ends the handshake. The server names it in its log at start, on both transports. Enrolling one is now refused with 400.

What the fixtures do not show, and the pull request has to check:

- **TLS.** On the `ssl` transport OTP 28 also offers ML-KEM groups by default, last in the order. The transport changes with the runtime, even before task 1.2 sets an order. Measured with the listener's options: a client that offers only `X25519MLKEM768` was refused on OTP 27 and connects on OTP 28. With key shares for both groups OTP 28 selects X25519 in either order, so task 1.2 is still needed. `teals` has its own TLS and does not change.
- **Docker and Incus streams.** Half-close, attach, exec and long uploads depend on `ssl`, `ranch` and `gen_tcp` behaviour. Fixtures cover them on both transports. Real clients do not run in the canonical checks.
- **The installed release.** It must start from its own ERTS on a Mac without Erlang, Elixir or OpenSSL, under launchd, signed as today.
- **Going back.** The server store has no new migration in this pull request, so the previous package opens the same state.

#### How it is tested

1. The canonical checks on the new versions, with the release smoke test, which uses no Erlang of the machine.
2. The negotiation matrix of task 1.1 on both transports, before and after, so a changed default is seen and not guessed.
3. Every file in `erts-*` and `lib/*/priv` links only to macOS's own libraries, and `:crypto` in the release reports OpenSSL 3.5 or later with both algorithms.
4. An upgrade and a return on one isolated state: the previous package, the new one, the previous one again. Tokens, clients, keys and the Docker context stay valid.
5. Opt-in hardware acceptance with real Docker and Incus clients: build, attach, exec with half-close, image load, console, and a transfer that runs for minutes.

#### What has to be downloaded

Nothing for this plan. For the pull request:

| File | Source | Size | For |
| --- | --- | --- | --- |
| `otp-aarch64-apple-darwin.tar.gz`, OTP 28.5.0.10 | GitHub release of `erlef/otp_builds` | 71.7 MB | CI and every machine without it |
| `v1.19.7-otp-28.zip` | `builds.hex.pm` | about 8.3 MB | CI and every machine without it |
| The new `tama_mcp` | Hex | about 0.4 MB | CI and every checkout |

### 3. Gateway signatures

[ExOS #12](https://github.com/upmaru/exos/pull/12) and [Macus #86](https://github.com/upmaru/macus/pull/86) already use `Teals.MLDSA65` from `teals ~> 0.3.0` on OTP 27. Preserve the [gateway assertion contract](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) across the runtime upgrade. Sign canonical payload bytes with the `exos-assertion/1` domain, NUL separator and empty ML-DSA context. Send one `exos-assertion: v1.<payload>.<signature>` header with unpadded base64url components and a 20,480-byte value limit. Preserve the separate `exos-body/1` signature over the assertion ID, length and digest for the end record of a streamed body. Verify both against the shared `gateway-assertion-v1.json` fixture.

### 4. Provider keys

Require `GET /models/recipient` to return an X-Wing public key. Bind the provider ID through the ExOS #13 `exos-seal/1` format using X-Wing (ML-KEM-768 + X25519), HKDF-SHA-256 and AES-256-GCM. Reject classical recipients with `recipient_not_post_quantum` before any provider update. Re-seal on key rotation as defined by #87.

### 5. Classical compatibility

List the gateway identity, enrolled Incus and Docker certificates, Macus CA and ingress intermediate in `docs/server.md`. Preserve ECDSA P-384 defaults for compatibility. Keep client certificate authentication separate from key exchange. Incus’s own TLS and the TLS termination at preview ingress are outside this gateway policy.

### 6. Opening `exos-seal/1`

Decision 4 seals. The reader key of [`route-workloads-through-exos`](../route-workloads-through-exos/design.md) decisions 14 and 15 also needs the other direction. That change decides who may open what. This one defines the format.

- One module holds X-Wing (key generation, encapsulation, decapsulation) and one holds the envelope (seal and open). Both use only OTP's `:crypto`: ML-KEM-768, X25519, SHA3-256, HMAC-SHA-256 and AES-256-GCM.
- The envelope is `exos-seal/1.<encapsulation>.<nonce>.<ciphertext and tag>`, each part in unpadded base64url. The encapsulation has 1,120 bytes and the nonce 12. The context is the associated data and part of the key derivation, so an envelope opens only for the record it was made for.
- The size is checked before anything is decoded. Another version, a wrong number of parts, padding, a wrong length and a failed tag give the same error, without the cause and without any input. An exception from `:crypto` is caught, because its arguments can hold key material.
- Content has at most 4 MiB in both directions, the limit of an inline body. A larger envelope is refused by its size. The error is `content_unreadable`, and `recipient_not_post_quantum` for a key that cannot be sealed to.
- Base64url has one spelling here. Bits left over in the last character must be zero, as Elixir does not check them.
- **Test vectors are exOS's.** Macus copies [`exos-seal-v1.json`](https://github.com/upmaru/exos/blob/2907257894ef03ae7efde2b8863ea046ab02ebda/test/fixtures/exos-seal-v1.json) unchanged and names the commit. Apple's CryptoKit made that vector, so it checks both projects against a third implementation. A test opens its envelope, and compares the public key with both private parts. exOS has one vector today, with a context of the journal. For a provider key it needs a second one before task 3.2.
- Tried on OTP 28.5.0.10 with `:crypto` alone: the vector opens to its plaintext.

*Owner choice:* **open in the server, on OTP 28.** There is a second way. CryptoKit has X-Wing since macOS 26, which Macus requires anyway, and it opens the same vector. The Swift daemon could hold the reader key and open content for the server.

| | In the server (recommended) | In the Swift daemon |
| --- | --- | --- |
| Waits for the runtime upgrade | Yes, and for the `tama_mcp` release | No |
| Implementations of the format in Macus | One, which provider keys need as well | Two |
| Who holds the reader key | The process that also serves the gateway | A process without a network port |
| New private interface | None | One that returns opened content |

The upgrade is planned and needed for provider keys in any case, so the second way saves waiting and not work. It becomes the better one if the upgrade is not finished when everything else in stage 1 is. The choice has to be made before the first reader key exists, because the two store it in different forms.

## Risks and migration

Retain current identities and enrollment. Validate native runtime support before opening the server store or applying migrations. Test the packaged release independently of local unit tests. No fallback to Ed25519 or X25519-only provider encryption is permitted.
