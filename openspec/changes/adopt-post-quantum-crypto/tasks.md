# Tasks

Fixture checks, the canonical checks and hardware acceptance are recorded separately.

## 1. Key exchange

- [ ] 1.1 Move the server to `teals ~> 0.2.0`, and update the release provenance and bundled-NIF checks for its AWS-LC NIF. Verification: tests that an OpenSSL 3.5 client offering only `X25519MLKEM768` negotiates it, and that a client offering only X25519 still connects, on `/runtime` and the Docker route.
- [ ] 1.2 List `x25519mlkem768` first in the `ssl` transport's groups. Verification: the same two tests on `"transport": "ssl"`. Depends on 2.1.

## 2. Runtime

- [ ] 2.1 Pin OTP 28.4 or later, built against OpenSSL 3.5 or later, in `mise.toml`, CI and the release build. Bundle that ERTS, and record its OpenSSL version in `macus-build.json`. Verification: the release check reads the recorded version, and `:crypto.supports/1` lists `mlkem768` and `mldsa65` in the installed release.
- [ ] 2.2 Refuse to start with `crypto_not_post_quantum` when either algorithm is missing. Verification: a test with a stubbed `:crypto` capability list.

## 3. Formats with exOS

- [ ] 3.1 Sign exOS assertions with ML-DSA-65 when Macus's exOS executor lands (upmaru/exos#12). Verification: assertions verify against exOS's test vectors, and no Ed25519 path exists.
- [ ] 3.2 Seal provider keys with X-Wing in `exos-seal/1` in `add-model-providers` (upmaru/exos#13), and refuse classical recipients. Verification: round-trip tests against exOS's test vectors and the `recipient_not_post_quantum` refusal.

## 4. Documentation and acceptance

- [ ] 4.1 List the classical exceptions and the clients that offer hybrid key exchange in `docs/server.md`. Verification: review.
- [ ] 4.2 With explicit opt-in and isolated state, confirm that the installed release negotiates `X25519MLKEM768` with the `incus` and Docker CLIs and with an OpenSSL 3.5 client, and X25519 with a classical-only client. Verification: hardware acceptance record.
