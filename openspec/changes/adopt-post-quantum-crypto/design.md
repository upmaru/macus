# Design

## Context

The [Macus signer](https://github.com/upmaru/macus/blob/e319631c/server/lib/macus/exos/signer.ex) and ExOS verifier already agree on the request format. Provider sealing is a separate contract in [Macus #87](https://github.com/upmaru/macus/pull/87) and [ExOS #13](https://github.com/upmaru/exos/pull/13).

## Goals

Preserve enrolled clients and signed requests, qualify hybrid negotiation and ship the native crypto capabilities needed for X-Wing.

## Decisions

### 1. Gateway TLS

Keep `teals ~> 0.3.0` as the default transport, including its AWS-LC NIF. For the OTP `ssl` transport enable `x25519mlkem768`, X25519, P-256 and P-384 and configure client preference. Test actual negotiation on each transport. With usable shares for both groups, hybrid first selects hybrid and X25519 first selects X25519. A hybrid-only client must negotiate hybrid. A classical-only client must still connect. An offer alone does not guarantee selection.

Apply this policy to TLS that terminates in Macus on the gateway port, remote listener and control names on port 443. The SNI relay forwards preview TLS to `exos-caddy` under macus#86. Qualify that handshake at ingress under ExOS #13.

### 2. Runtime and packaging

The OTP 28.4+ and OpenSSL 3.5+ requirement is a separate deployment milestone for native crypto and hybrid TLS. At that milestone require `mlkem768` in `:crypto.supports(:kems)` and `mldsa65` in `:crypto.supports(:public_keys)` before opening listeners or changing state. Report `crypto_not_post_quantum` and the missing algorithm on failure. Keep the Teals signing API and existing key material.

Pin the build in `mise.toml`, CI and release packaging. Record the OpenSSL version loaded by `:crypto` in `macus-build.json`. Check actual library linkage and run the installed release without relying on a developer’s OpenSSL installation. Bundling ERTS alone does not establish that property.

### 3. Gateway signatures

[ExOS #12](https://github.com/upmaru/exos/pull/12) and [Macus #86](https://github.com/upmaru/macus/pull/86) already use `Teals.MLDSA65` from `teals ~> 0.3.0` on OTP 27. Preserve the [gateway assertion contract](https://github.com/upmaru/exos/blob/1d98bd03672414f60565202e32fd5b4c78c03cba/openspec/changes/define-gateway-assertions/specs/gateway-assertions/spec.md) across the runtime upgrade. Sign canonical payload bytes with the `exos-assertion/1` domain, NUL separator and empty ML-DSA context. Send one `exos-assertion: v1.<payload>.<signature>` header with unpadded base64url components and a 20,480-byte value limit. Preserve the separate `exos-body/1` signature over the assertion ID, length and digest for streamed trailers. Verify both against the shared `gateway-assertion-v1.json` fixture.

### 4. Provider keys

Require `GET /models/recipient` to return an X-Wing public key. Bind the provider ID through the ExOS #13 `exos-seal/1` format using X-Wing (ML-KEM-768 + X25519), HKDF-SHA-256 and AES-256-GCM. Reject classical recipients with `recipient_not_post_quantum` before any provider update. Re-seal on key rotation as defined by #87.

### 5. Classical compatibility

List the gateway identity, enrolled Incus and Docker certificates, Macus CA and ingress intermediate in `docs/server.md`. Preserve ECDSA P-384 defaults for compatibility. Keep client certificate authentication separate from key exchange. Incus’s own TLS and the TLS termination at preview ingress are outside this gateway policy.

## Risks and migration

Retain current identities and enrollment. Validate native runtime support before opening the server store or applying migrations. Test the packaged release independently of local unit tests. No fallback to Ed25519 or X25519-only provider encryption is permitted.
