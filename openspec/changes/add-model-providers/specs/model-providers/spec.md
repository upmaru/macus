# Spec Delta

## ADDED Requirements

### Requirement: Provider registry

Macus SHALL let the owner add, change and remove model providers of kind `anthropic`, `openai`, `openrouter`, `openai-compatible` or `local` with `macus models add|set|remove` over the owner-only `STATE/server/control.sock` from `add-server-store`, reading keys only from stdin. A key passed as an argument SHALL be refused.

#### Scenario: Add a provider

- **WHEN** the owner pipes an Anthropic key into `macus models add anthropic --kind anthropic --models <list>`
- **THEN** the provider is registered and shown with a key fingerprint.

#### Scenario: Key as argument

- **WHEN** the owner passes a key as a command-line argument
- **THEN** the command refuses and stores nothing.

### Requirement: Key custody

Macus SHALL store provider keys owner-private and encrypted, and SHALL NOT return a key on any route, log, event or channel. Responses SHALL identify a key by fingerprint only.

#### Scenario: Read the registry

- **WHEN** a client reads `GET /runtime/models`
- **THEN** each provider shows its fingerprint and no key.

### Requirement: Sealed provisioning to ExOS

Macus SHALL seal each provider key to the ExOS agent gateway's recipient key from `GET /models/recipient` and provision it with `PUT /models/providers/{id}`, re-sealing when the recipient key changes, and SHALL send `DELETE` when the owner removes the provider. The seal SHALL be exOS's `exos-seal/1` with the X-Wing KEM (ML-KEM-768 + X25519); Macus SHALL refuse a recipient key that is not X-Wing with `recipient_not_post_quantum` and send nothing.

#### Scenario: Classical recipient key

- **WHEN** `GET /models/recipient` returns an X25519-only key
- **THEN** Macus refuses with `recipient_not_post_quantum`, sends no key, and the provider stays pending.

#### Scenario: Gateway reinstalled

- **WHEN** the recipient key changes
- **THEN** Macus re-seals and re-provisions every provider key.

#### Scenario: ExOS unavailable

- **WHEN** ExOS is unreachable while the owner adds a provider
- **THEN** the provider is saved as pending, shown as not provisioned, and provisioned when ExOS returns.

### Requirement: Budgets

Macus SHALL let the owner set per-agent daily and total budgets and an overall daily cap, in tokens or cost, with owner-editable prices per model, and SHALL provision them as ExOS model grants.

#### Scenario: Budget lowered

- **WHEN** the owner lowers an agent's daily budget below today's spend
- **THEN** that agent's next model request is refused by ExOS with `budget_exhausted`.

### Requirement: Read-only model view

`GET /runtime/models` with `runtime.read` and the `models` topic on `/live` SHALL provide providers, fingerprints, enabled models, prices, budgets, spend per agent and sign-in slots with their holder, state (including `quarantined`), `last_checked_at` (cached when unattached) and optional `expires_at`. The app SHALL show them read-only and point to `macus models` for changes.

#### Scenario: Live spend

- **WHEN** an instance agent's model request completes
- **THEN** the Models page's spend for that agent updates without polling.

#### Scenario: App cannot change providers

- **WHEN** the app is used to view the Models page
- **THEN** it offers no control that changes a provider, key or budget.

### Requirement: Local model bridge

The Swift runtime SHALL listen on guest-to-host vsock port 8447 and SHALL forward a connection only to the base URL of the `local` provider named in its path, through the flow-controlled relay. A `local` provider's URL SHALL resolve, when added and on every connection, to a loopback address or an address on the Mac's local network (private IPv4, IPv6 unique-local or link-local). Connections naming no registered `local` provider, or resolving to any other address, SHALL be closed without forwarding. Macus SHALL hold at most the provider's `max_concurrency` connections open to it and close extras with `provider_busy`. With `--check`, `macus models add` SHALL also request the server's model list before saving and SHALL save nothing if the server does not answer or does not list every named model (`model_not_served`).

#### Scenario: Ollama on the Mac

- **WHEN** the agent gateway forwards `/llm/local-ollama/` over vsock 8447
- **THEN** Macus forwards it to the owner's registered Ollama loopback URL.

#### Scenario: DGX Spark on the network

- **WHEN** the owner adds `local-spark` at `http://spark.local:8000/v1` serving `qwen4-35b-a3b` with `--max-concurrency 2` and the agent gateway forwards `/llm/local-spark/`
- **THEN** Macus resolves `spark.local` to its private address and forwards the request.

#### Scenario: Check before saving

- **WHEN** the owner adds `local-spark` with `--check` and the server lists no `qwen4-35b-a3b`
- **THEN** `macus models add` fails with `model_not_served` and no provider is registered.

#### Scenario: Name pointing at the internet

- **WHEN** a registered local provider's name resolves to a public address at connection time
- **THEN** Macus closes the connection without forwarding.

#### Scenario: Unregistered target

- **WHEN** a connection on 8447 names a provider that is not registered as `local`
- **THEN** Macus closes it without opening any connection on the Mac.
