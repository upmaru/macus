# post-quantum crypto

## Purpose

Makes post-quantum cryptography the default wherever Macus uses public-key cryptography, and names each place that stays classical.

## ADDED Requirements

### Requirement: Hybrid key exchange

Every TLS listener of the gateway SHALL offer the hybrid key exchange `X25519MLKEM768` with TLS 1.3. It SHALL follow the client's group preference and SHALL still accept clients that offer only classical groups. This SHALL hold for the `teals` transport and for the `ssl` transport, without configuration.

#### Scenario: Hybrid client

- **WHEN** a client offering only `X25519MLKEM768` connects to the gateway
- **THEN** the handshake completes with `X25519MLKEM768` as the negotiated group.

#### Scenario: Classical client

- **WHEN** a client offering only X25519 connects
- **THEN** the handshake completes with X25519, and the request is served as before.

#### Scenario: Fallback transport

- **WHEN** the gateway runs with `"transport": "ssl"` and a client offers `X25519MLKEM768` first
- **THEN** the handshake negotiates `X25519MLKEM768`.

### Requirement: Post-quantum runtime

The server SHALL run on an Erlang runtime whose `:crypto` provides ML-KEM-768 and ML-DSA-65, and the release SHALL bundle that runtime. The release manifest SHALL record the OpenSSL version that `:crypto` uses. At start, the server SHALL refuse with `crypto_not_post_quantum`, naming the missing algorithm, when either is unavailable.

#### Scenario: Runtime without ML-DSA

- **WHEN** the server starts on a runtime whose `:crypto` lacks `mldsa65`
- **THEN** it refuses to start with `crypto_not_post_quantum` naming `mldsa65`, and changes nothing in the state.

### Requirement: Post-quantum formats with exOS

Macus SHALL sign exOS assertions with ML-DSA-65 and SHALL seal provider keys with the X-Wing KEM (ML-KEM-768 + X25519) in the format exOS defines. Macus SHALL NOT fall back to a classical-only signature or seal.

#### Scenario: Classical recipient key

- **WHEN** exOS publishes a recipient key that is not an X-Wing key
- **THEN** Macus refuses to seal a provider key to it with `recipient_not_post_quantum` and sends nothing.

### Requirement: Named classical exceptions

Public-key cryptography in Macus SHALL be post-quantum unless it is listed as an exception in `docs/server.md`, with its reason. The listed exceptions SHALL be certificates that browsers or outside clients verify: the gateway's TLS identity, enrolled client certificates, the Macus CA and the ingress intermediate. Symmetric primitives SHALL use 256-bit strength.

#### Scenario: Default identity

- **WHEN** Macus generates the gateway's default TLS identity
- **THEN** the certificate is ECDSA P-384, as listed in the exceptions
- **AND** connections to it still negotiate `X25519MLKEM768` when the client offers it.
