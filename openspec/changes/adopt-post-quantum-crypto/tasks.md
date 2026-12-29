# Tasks

Record portable checks and opt-in hardware acceptance separately.

## 1. Existing signing and TLS

- [ ] 1.1 Retain `teals ~> 0.3.0`. Verify AWS-LC NIF provenance and the bundled native artifacts. Test the default transport with hybrid-only, X25519-only and both mixed preference orders using explicit shares.
- [ ] 1.2 After 2.1 configure OTP `ssl` with hybrid support and client preference. Run the same negotiation matrix on both transports for the gateway, Docker, optional remote and control-name listeners. Verify preview passthrough separately.

## 2. Runtime

A pull request of its own (design decision 2). Order: 2.3, then 2.1 with 2.2 and 2.4, then 2.5. Task 1.2 and section 3 come after it.

- [x] 2.1 Pin OTP 28.4+ and OpenSSL 3.5+ in development, CI and the release. Verify library linkage, capabilities and the recorded OpenSSL version on a clean installation.
  - Done: Erlang 28.5.0.10 and Elixir 1.19.7 in `mise.toml`, which development, CI and the release all use. The release build refuses a `crypto` that is not its own or lacks an algorithm, and records the OpenSSL version in `macus-build.json`. The install test asks the installed release for both, without an Erlang on its path, and `candidate.py` asks the installed bottle.
  - Clean installation: the [Homebrew candidate job on `2384ee5`](https://github.com/upmaru/macus/actions/runs/52522500686) (2026-12-29) removed the source build and installed the bottle. Its log: `Installed server release crypto: OpenSSL 3.5.8 25 Aug 2026, with ML-KEM-768 and ML-DSA-65`. The job fails unless the installed release has both algorithms, reports the version its build recorded, and links nothing outside the system.
  - Release build: the [native checks on `2384ee5`](https://github.com/upmaru/macus/actions/runs/52522500546) started the built release in isolation in the release smoke test, with the same OpenSSL 3.5.8.
- [x] 2.2 Gate startup before store changes. Stub each missing algorithm separately and assert `crypto_not_post_quantum` with the missing name and unchanged state.
- [x] 2.3 In `kritama/tama-mcp`, under its own change: keep tool schemas usable on OTP 28, add OTP 28 to its CI, and release. Then update the locked version here. Verification: its tests on OTP 27 and 28, with a tool whose schema has a `pattern`, compiled and run in separate processes. The owner releases it.
  - Done: `tama_mcp` 0.2.3 is released and locked here. No other package moved.
- [x] 2.4 Keep the answers that change with the runtime. An operator certificate that spells out its curve still gives `unnamed_curve`. Verification: the canonical checks on the new versions, with no test changed to accept a new answer.
  - Done, with one answer that cannot be kept: see "What breaks" in design decision 2 for a client certificate that spells out its curve.
- [ ] 2.5 On one isolated state, install the previous package, the new one and the previous one again. Verify that tokens, clients, keys and the Docker context stay valid each time and that the store is unchanged by the runtime.
  - Not done. It needs the owner's agreement to install three packages. The fixture install test covers only a build, an install and a reinstall of the new release in a temporary prefix, without a state. This change adds no store migration.

## 3. Formats with ExOS

- [ ] 3.1 Qualify the existing Teals 0.3.0 ML-DSA-65 signer and verifier across the runtime upgrade. Check the shared assertion and end record vectors, altered inputs, Ed25519 refusal and header values at 20,480 bytes and one byte over.
- [ ] 3.2 Exercise #87’s X-Wing `exos-seal/1` against ExOS #13 vectors, with one that exOS makes for a provider key, wrong provider IDs, re-sealing and `recipient_not_post_quantum` without a provider update.
- [ ] 3.3 X-Wing and the opening of `exos-seal/1` as in design decision 6. Verification: exOS's vector copied unchanged with its commit, content of 0 bytes to 4 MiB, another context, key, version, part count, padding, length and a changed byte in each part, one error for all of them, and no key, content or envelope in any error or log. `route-workloads-through-exos` 2.17 and 2.19 use it.

## 4. Documentation and acceptance

- [ ] 4.1 Document certificate exceptions, client group ordering and the separate runtime milestone in `docs/server.md`.
- [ ] 4.2 On explicitly selected isolated hardware, test the installed release with OpenSSL 3.5, Incus and Docker, with the streams listed in design decision 2. Record actual negotiated groups and each client’s offered preferences, existing enrollment and the assertion interoperability results.
