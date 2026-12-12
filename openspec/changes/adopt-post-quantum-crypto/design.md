# Design

## Context

Macus uses public-key cryptography in four places:

1. **TLS on the gateway.** The gateway serves everything over one TLS 1.3 listener, `teals` by default and OTP `ssl` as a fallback, with an ECDSA P-384 identity.
2. **Client certificates.** Enrolled Incus clients and the Docker context authenticate with ECDSA P-384 client certificates.
3. **Assertions to exOS.** Macus signs each request it sends to exOS (upmaru/exos#12, currently Ed25519).
4. **Sealed provider keys.** `add-model-providers` seals each provider key to the exOS agent gateway's recipient key (currently X25519).

Everything else is symmetric and already 256-bit: bearer-token verifiers (SHA-256), HMAC-SHA-256, release and catalog digests, and the server store's file permissions.

## Goals

- Every TLS connection the gateway serves offers post-quantum key exchange, with nothing to configure.
- Every signature and sealed secret that Macus defines with exOS is post-quantum.
- Each place that stays classical is named, with its reason.

## Non-Goals

- Refusing classical-only clients. Older `incus`, Docker and Swift clients must keep working.
- ML-DSA certificates. No browser, Go TLS stack or Apple TLS stack verifies them yet.
- Changing Incus's own TLS between Incus clients and Incus. Macus does not patch Incus.

## Decisions

### 1. teals 0.2.0 is the default transport

`teals` 0.2.0 offers `X25519MLKEM768`, X25519, P-256 and P-384, and follows the client's preference. That makes the hybrid group the result for any client that lists it first, which current Go, browser and OpenSSL 3.5 clients do. The certificate policy is unchanged, so existing identities and enrolled client certificates keep working.

### 2. The `ssl` transport prefers the hybrid group too

On OTP 28.3 and later, `ssl` supports the hybrid groups. The fallback transport lists `x25519mlkem768` first, then X25519, P-256 and P-384, so choosing it never drops post-quantum key exchange.

### 3. Runtime: OTP 28.4+ with OpenSSL 3.5

- `mise.toml`, CI and the release build pin OTP 28.4 or later, built and linked against OpenSSL 3.5 or later. The release bundles that ERTS, so an installed server never depends on the host's OpenSSL.
- `macus-build.json` records the OpenSSL version that `:crypto` uses.
- At start, the server checks `:crypto.supports/1` for `mlkem768` and `mldsa65`, and refuses with `crypto_not_post_quantum`, naming the missing algorithm. It does not fall back.

### 4. Formats are defined by exOS

- **Assertions:** ML-DSA-65 over the same canonical payload as today (upmaru/exos#12). A signature is 3,309 bytes, so the assertion no longer fits a 4 KiB header value. exOS defines where it is carried.
- **Sealed provider keys:** the X-Wing KEM (ML-KEM-768 combined with X25519), HKDF-SHA-256 and AES-256-GCM, in exOS's `exos-seal/1` envelope (upmaru/exos#13).
- **No fallback:** Macus refuses to seal to a recipient key that is not X-Wing (`recipient_not_post_quantum`), and never signs an assertion with Ed25519.

### 5. Named classical exceptions

These stay classical, and `docs/server.md` lists them:

- the gateway's TLS identity (ECDSA P-384);
- enrolled Incus and Docker client certificates (ECDSA P-384);
- the Macus CA and the ingress intermediate (`add-network-map`, ECDSA P-384).

Browsers, Go and Apple's TLS stacks verify only classical certificate signatures today. Each exception is revisited when those clients accept ML-DSA. Their connections still use the hybrid key exchange.

### 6. Verification

Key exchange is checked from outside, not trusted from configuration. Tests and acceptance connect with:

- an OpenSSL 3.5 client offering only `X25519MLKEM768`, which must negotiate it;
- a client offering only X25519, which must still connect;
- the real `incus` and Docker CLIs.

## Risks

- **Bundled OpenSSL.** Building ERTS against OpenSSL 3.5 for the release is new packaging work. Mitigation: the release check records and verifies the version, and the start-up check refuses a runtime without ML-KEM or ML-DSA.
- **Larger handshakes.** The hybrid key share adds about 1.1 KB to the ClientHello and 1.1 KB to the ServerHello. That doesn't matter on loopback or on a LAN.
- **Clients that never offer the hybrid group.** They stay classical. Mitigation: documented, with the client versions that offer it.

## Migration

- Existing states keep their certificates and enrolled clients.
- Upgrading the package switches the gateway to teals 0.2.0 and the new runtime at the next start.
- Nothing in the state changes.

## Open Questions

- Whether to offer an opt-in setting that refuses connections without hybrid key exchange, for owners who want it.
