# Tasks

Record portable checks and opt-in hardware acceptance separately.

## 1. Existing signing and TLS

- [ ] 1.1 Retain `teals ~> 0.3.0`. Verify AWS-LC NIF provenance and the bundled native artifacts. Test the default transport with hybrid-only, X25519-only and both mixed preference orders using explicit shares.
- [ ] 1.2 After 2.1 configure OTP `ssl` with hybrid support and client preference. Run the same negotiation matrix on both transports for the gateway, Docker, optional remote and control-name listeners. Verify preview passthrough separately.

## 2. Runtime

- [ ] 2.1 Pin OTP 28.4+ and OpenSSL 3.5+ in development, CI and the release. Verify library linkage, capabilities and the recorded OpenSSL version on a clean installation.
- [ ] 2.2 Gate startup before store changes. Stub each missing algorithm separately and assert `crypto_not_post_quantum` with the missing name and unchanged state.

## 3. Formats with ExOS

- [ ] 3.1 Qualify the existing Teals 0.3.0 ML-DSA-65 signer and verifier across the runtime upgrade. Check the shared assertion and trailer vectors, altered inputs, Ed25519 refusal and header values at 20,480 bytes and one byte over.
- [ ] 3.2 Exercise #87’s X-Wing `exos-seal/1` against ExOS #13 vectors, wrong provider IDs, re-sealing and `recipient_not_post_quantum` without a provider update.

## 4. Documentation and acceptance

- [ ] 4.1 Document certificate exceptions, client group ordering and the separate runtime milestone in `docs/server.md`.
- [ ] 4.2 On explicitly selected isolated hardware, test the installed release with OpenSSL 3.5, Incus and Docker. Record actual negotiated groups and each client’s offered preferences, existing enrollment and the assertion interoperability results.
