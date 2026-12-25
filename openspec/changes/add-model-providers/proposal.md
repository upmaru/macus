# Proposal

## Why

Agents that run inside an instance need models. Their programs (pi, Codex, Claude Code) expect a provider URL and a key, and a key placed in an instance travels with every snapshot, copy and published image. The owner already holds these keys on the Mac and should decide who may spend them.

upmaru/exos#13 (`add-agent-gateway`) adds a model relay to the appliance: it holds provider keys sealed to it, admits each request against a grant and budget, and records usage without content. Macus is where the owner registers providers, sets budgets and sees spend. Some owners also run models on the Mac itself (Ollama, LM Studio), which an instance cannot reach.

## What Changes

- **Provider registry.** The owner adds Anthropic, OpenAI, OpenRouter, OpenAI-compatible and local Mac providers with `macus models add|set|remove`, reading keys from stdin. Macus keeps keys owner-private and never returns them on any route; only a fingerprint is shown.
- **Sealed provisioning.** Macus seals each key to the ExOS agent gateway's public key and provisions it to the ExOS `models` context with base URL, enabled models and prices. ExOS core never sees the key.
- **Budgets.** Per-agent daily and total budgets in tokens or cost, and an overall cap, provisioned as ExOS model grants.
- **Read-only view.** `GET /runtime/models` and a `models` topic on `/live` give providers, fingerprints, enabled models, budgets, spend per agent and sign-in slots with their holder, state, `last_checked_at` and optional `expires_at`. The app shows them on a Models page and points the owner to `macus models` for changes.
- **Local model bridge.** The Swift runtime listens on guest-to-host vsock port 8447 and forwards only to the URLs of owner-registered `local` providers: a model server on the Mac (Ollama, LM Studio) or on the owner's local network (vLLM, llama.cpp or SGLang on a Mac Studio or DGX Spark). Each has a concurrency limit, so a small server is not overloaded.

## Capabilities

### New Capabilities

- `model-providers`: the provider registry, key custody, sealed provisioning, budgets, the read-only view and the local model bridge.

### Modified Capabilities

None. The `/runtime` route and `/live` channel gain read-only resources under their existing credentials.

## Impact

- **Prerequisites:** macus#86 (`route-workloads-through-exos`) for the Macus-to-ExOS path, and upmaru/exos#13 (`add-agent-gateway`).
- **Swift:** a vsock listener in `Sources/Macus/Virtualization`.
- **Server:** key storage, sealing, the `macus models` control-socket commands and the read-only resources.
- **App:** a read-only Models page.
