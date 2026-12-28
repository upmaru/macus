# Proposal

## Why

Macus already signs ExOS requests with ML-DSA-65 and can negotiate hybrid TLS using Teals. The remaining work is to qualify both transports, bundle a runtime with native post-quantum primitives, seal model keys in the format ExOS defines and open what exOS sealed for Macus. exOS refuses every operation until Macus has given it a reader key, so the switch of agents to exOS waits for this runtime.

## What Changes

- Keep `teals ~> 0.3.0` and the existing assertion and streamed-trailer signatures from macus#86 and upmaru/exos#12.
- Support `X25519MLKEM768` on every TLS 1.3 listener terminating in Macus, including control names, Docker and the optional remote listener. Respect client preference and keep classical-only clients working. Preview TLS terminates at ExOS ingress.
- Upgrade the development, CI and release runtime together to OTP 28.4+ with OpenSSL 3.5+. Verify native ML-KEM-768 and ML-DSA-65 availability at startup. This is a pull request of its own, and it needs a `tama_mcp` release that works on OTP 28.
- Coordinate X-Wing provider key sealing in `exos-seal/1` with macus#87 and upmaru/exos#13. Reject classical-only recipients.
- Open `exos-seal/1` with X-Wing, checked against exOS's test vector, for the reader key of `route-workloads-through-exos`.
- Document classical certificates and negotiated classical groups separately from application signatures and seals.

## Capabilities

### New Capabilities

- `post-quantum-crypto` covers TLS negotiation, the runtime, wire compatibility and named exceptions.

### Modified Capabilities

None in main specs.

## Impact

Retain the AWS-LC NIF and its provenance checks. Verify the packaged ERTS and its native libraries on a clean installation. Existing clients keep their identities, enrollment and keys.
