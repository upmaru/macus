# Proposal

## Why

The owner decided on 2026-12-12 that Macus uses post-quantum cryptography by default, wherever it needs cryptography. Traffic recorded today can be decrypted once a large quantum computer exists, so key exchange matters now. Signatures and sealed secrets that Macus defines with exOS can move to post-quantum algorithms now too, because both ends are ours.

`teals` 0.2.0, which the gateway already uses, offers the hybrid TLS 1.3 key exchange `X25519MLKEM768` (X25519 combined with ML-KEM-768) on every connection. OTP 28.1 adds ML-KEM and ML-DSA to `:crypto` when built against OpenSSL 3.5, and OTP 28.3 adds the hybrid groups to `ssl`. Macus pins OTP 27.3 today, which has neither.

## What Changes

- **Hybrid key exchange on the gateway.** The gateway listens on `teals` 0.2.0 and offers `X25519MLKEM768` on every connection: `/runtime`, native `/1.0`, `/mcp`, `/live`, Docker, and the `:443` names that terminate in Macus. Clients that offer it get it. Clients that offer only classical groups still connect.
- **The `ssl` transport too.** The fallback transport offers the hybrid group first once the server runs on OTP 28.3 or later.
- **A post-quantum runtime.** The server, and the ERTS bundled in its release, run on OTP 28.4 or later built against OpenSSL 3.5 or later. The server refuses to start if `:crypto` lacks ML-KEM-768 or ML-DSA-65.
- **Post-quantum formats with exOS.** Macus signs exOS assertions with ML-DSA-65 and seals provider keys with the hybrid X-Wing KEM (ML-KEM-768 + X25519). It has no classical-only fallback for either. The formats are defined by exOS (upmaru/exos#12 and #13).
- **Named exceptions.** Certificates that browsers and outside clients verify stay ECDSA P-384, because those clients cannot verify ML-DSA certificates yet. The traffic these certificates authenticate still uses the hybrid key exchange. Each exception is listed in the docs.

## Capabilities

### New Capabilities

- `post-quantum-crypto`: post-quantum key exchange, runtime, formats and the named classical exceptions.

### Modified Capabilities

None in main specs.

## Impact

- **Dependencies:** `teals ~> 0.2.0`; OTP 28.4+ with OpenSSL 3.5+ in `mise.toml`, CI and the release build.
- **Packaging:** teals' NIF now statically bundles AWS-LC, about 0.6 MB more per target. The release's provenance table and the bundled-NIF checks cover it.
- **Clients:** the `incus` and Docker CLIs built with Go 1.24 or later and current browsers offer the hybrid group by default. Older clients keep working with classical key exchange.
- **Related changes:**
  - `add-model-providers` (macus#87) seals keys in the hybrid format;
  - exos#12 signs assertions with ML-DSA-65;
  - exos#13 defines the hybrid seal.
