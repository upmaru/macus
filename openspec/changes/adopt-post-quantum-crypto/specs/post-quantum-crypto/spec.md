# post-quantum crypto

## Purpose

Makes post-quantum cryptography the default wherever Macus uses public-key cryptography, and names each place that stays classical.

## ADDED Requirements

### Requirement: Hybrid key exchange

Every TLS listener terminating in Macus SHALL support the hybrid key exchange `X25519MLKEM768` with TLS 1.3. It SHALL follow the client's group preference and SHALL still accept clients that offer only classical groups. This SHALL hold for the `teals` transport and for the `ssl` transport, without configuration.

#### Scenario: Hybrid client

- **WHEN** a client offering only `X25519MLKEM768` connects to the gateway
- **THEN** the handshake completes with `X25519MLKEM768` as the negotiated group.

#### Scenario: Mixed group preferences

- **WHEN** a client supplies usable key shares for X25519 and `X25519MLKEM768` on each transport
- **THEN** each selects hybrid for hybrid-first ordering and X25519 for classical-first ordering.

#### Scenario: Classical client

- **WHEN** a client offering only X25519 connects
- **THEN** the handshake completes with X25519, and the request is served as before.

#### Scenario: Fallback transport

- **WHEN** the gateway runs with `"transport": "ssl"` and a client offers `X25519MLKEM768` first with a matching share
- **THEN** the handshake negotiates `X25519MLKEM768`.

### Requirement: Post-quantum runtime

After the runtime upgrade the server SHALL run on OTP 28.4+ linked to OpenSSL 3.5+. The release SHALL bundle this runtime and verify that `:crypto` provides ML-KEM-768 and ML-DSA-65. The release manifest SHALL record the OpenSSL version that `:crypto` uses. At start, the server SHALL refuse with `crypto_not_post_quantum`, naming the missing algorithm, when either is unavailable.

#### Scenario: Runtime without ML-DSA

- **WHEN** the server starts on a runtime whose `:crypto` lacks `mldsa65`
- **THEN** it refuses to start with `crypto_not_post_quantum` naming `mldsa65`, and changes nothing in the state.

#### Scenario: Agent calls after the upgrade

- **WHEN** an agent runs `search` and `execute` on the installed release with the new runtime
- **THEN** both answer as before the upgrade, also for a tool whose input schema has a pattern.

### Requirement: Post-quantum formats with exOS

Macus SHALL preserve Teals 0.3.0 ML-DSA-65 assertions and signed end records of streamed bodies, enforce the 20,480-byte assertion value limit and seal provider keys with the X-Wing KEM (ML-KEM-768 + X25519) in the format exOS defines. Macus SHALL NOT fall back to a classical-only signature or seal.

#### Scenario: Signing survives the runtime upgrade

- **WHEN** the installed server signs an inline request and a streamed request with its existing key
- **THEN** ExOS verifies both assertions and the end records of streamed bodies under the same wire contract and rejects altered bytes.

#### Scenario: Classical recipient key

- **WHEN** exOS publishes a recipient key that is not an X-Wing key
- **THEN** Macus refuses to seal a provider key to it with `recipient_not_post_quantum` and sends nothing.

### Requirement: Opening content sealed to Macus

Macus SHALL open `exos-seal/1` envelopes with the X-Wing KEM exactly as exOS seals them, and SHALL verify this against a test vector published by exOS.
- It SHALL check the envelope's size before it decodes it, and SHALL accept only this version, four parts, unpadded base64url and the exact lengths of the encapsulation and the nonce.
- It SHALL open an envelope only with the context of the record it belongs to.
- Every failure SHALL give the same error. The error SHALL NOT contain the cause, the envelope, the content or key material.

#### Scenario: Vector of exOS

- **WHEN** Macus opens the envelope in exOS's published vector with that vector's test key and context
- **THEN** the result equals the vector's plaintext byte for byte.

#### Scenario: Envelope of another record

- **WHEN** an envelope is opened with the context of another content ID or host
- **THEN** Macus returns the one error and no content.

#### Scenario: Damaged envelope

- **WHEN** one byte of the encapsulation, nonce or ciphertext is changed
- **THEN** Macus returns the same error as for a wrong context.

### Requirement: Named classical exceptions

Macus SHALL document negotiated classical TLS groups and the following certificate exceptions with their reasons in `docs/server.md` — the gateway TLS identity, enrolled client certificates, the Macus CA and the ingress intermediate. These exceptions SHALL NOT extend to assertion signatures or provider key sealing.

#### Scenario: Default identity

- **WHEN** Macus generates the gateway's default TLS identity
- **THEN** the certificate is ECDSA P-384, as listed in the exceptions
- **AND** connections to it still negotiate `X25519MLKEM768` when the client prefers it and provides the matching share.
