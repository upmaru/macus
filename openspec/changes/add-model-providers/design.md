# Design

## Context

The ExOS agent gateway relays model requests from programs inside enabled instances, replacing a placeholder credential with the provider key (upmaru/exos#13). Core publishes the gateway's X-Wing (ML-KEM-768 + X25519) recipient key at `GET /models/recipient`, stores sealed keys it cannot read, and admits each request against model grants and budgets. Macus reaches ExOS through the router over vsock 8446 (macus#86).

The app is a gateway client. The "Read-only boundary" of `native-app` lists the few things it may change, and model providers are not among them.

## Goals

- The owner registers providers and keys once, on the Mac.
- No key enters an instance or ExOS core in readable form.
- The owner sees spend per agent.
- Mac-hosted models are usable from instances.

## Non-Goals

- Translating between provider APIs.
- Holding subscription credentials (the owner signs in on a slot inside the appliance, see `add-agent-provisioning`).
- Editing providers from the app.

## Decisions

### 1. Configuration through the CLI

`macus models add <id> --kind anthropic|openai|openrouter|openai-compatible|local --base-url <url> --models <list> [--max-concurrency <n>] [--check]` reads the key from stdin (a `local` server without a key reads none). `set` changes models, prices and budgets; `remove` deletes. The commands use the owner-only `STATE/server/control.sock` from `add-server-store`, like other server administration. For `local` providers `--check` validates the address and confirms the requested models are available before saving. Keys are never accepted as arguments, so they do not land in shell history.

### 2. Key custody

The server stores providers as governed records in its store (`add-server-store`). Keys are kept encrypted with a key held in the owner's login Keychain; only ciphertext reaches the database, and never an event. No route returns a key. Responses, logs and events carry a SHA-256 fingerprint prefix.

### 3. Sealed provisioning

On add, change or reconnect, the server fetches `GET /models/recipient`, seals the key in exOS's `exos-seal/1` envelope (the X-Wing KEM, ML-KEM-768 combined with X25519, then HKDF-SHA-256 and AES-256-GCM; upmaru/exos#13) and sends `PUT /models/providers/{id}`. A recipient key that is not X-Wing is refused with `recipient_not_post_quantum`, and nothing is sent (`adopt-post-quantum-crypto`, macus#91). A changed recipient key (the gateway was reinstalled) triggers re-sealing. Removal sends `DELETE`.

### 4. Budgets and prices

Budgets are per agent per day, per agent total, and an overall daily cap, each in tokens or in cost. Prices per model are owner-entered, with defaults shipped for common models and shown as editable. Budgets are provisioned as ExOS model grants; ExOS enforces them.

### 5. Read-only view

`GET /runtime/models` (bearer `runtime.read`) returns providers, kinds, fingerprints, enabled models, prices, budgets, spend today and in total per agent, and sign-in slots with their holder, state, `last_checked_at` (cached when unattached) and optional `expires_at`. The `models` topic on `/live` pushes usage and budget changes. The app's Models page renders both and shows the `macus models` command for each change.

### 6. Local model bridge

The Swift runtime registers a `VZVirtioSocketListener` on port 8447. Each connection may only reach a provider registered with kind `local`, by ID in the first request line's path (`/llm/local-<id>/`), forwarded to that provider's base URL. Anything else is closed.

- **Where a local server may be.** On the Mac (`127.0.0.1`, `::1`) or on the Mac's local network: private IPv4 ranges, IPv6 unique-local and link-local addresses, or a `.local` name. The name is resolved when each connection opens and the address must still be loopback or private, so a name cannot later point at the internet. Public addresses are refused when the provider is added and when connecting.
- **Concurrency.** Each local provider has `max_concurrency` (default 2). Macus holds at most that many connections open to it and closes extras with `provider_busy`; the agent gateway queues before that point, so this is a backstop.
- **Keys.** A local server may need a key (vLLM `--api-key`). It is sealed and relayed like any other provider key.
- Connections go through the flow-controlled relay so one slow model stream cannot stall the vsock device.

## Risks

- **Keys on two machines.** The appliance now holds sealed and encrypted copies. Removal on the Mac deletes both.
- **Guest-initiated vsock.** Port 8447 is the first guest-to-host listener. It forwards only to owner-registered model servers on the Mac or its local network, never to public addresses, and ExOS denies containers `AF_VSOCK`.

## Migration

No change until the owner adds a provider.

## Open Questions

- Whether prices should be fetched from providers where they publish them.
