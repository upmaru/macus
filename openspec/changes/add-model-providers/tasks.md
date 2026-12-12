# Tasks

Start after `add-server-store` provides the store and control socket and macus#86 stage 1 connects Macus to ExOS and upmaru/exos#13 provides the `models` context. Unit and protocol tests do not establish guest behavior; hardware acceptance uses isolated state directories.

All of this change is in the first release (`add-agent-provisioning`, design decision 9). The sign-in slot fields of the view stay empty until slots land.

## 1. Registry and custody

- [ ] 1.1 Add `macus models add|set|remove` over the server's control socket (`add-server-store`), reading keys from stdin. Verification: CLI tests, including refusal of a key argument.
- [ ] 1.2 Store keys encrypted and owner-only, and return fingerprints only. Verification: tests that no route, log or event carries a key.

## 2. Provisioning

- [ ] 2.1 Seal keys to the recipient key with X-Wing in `exos-seal/1` and provision providers, budgets and prices to ExOS. Verification: tests against an ExOS fixture and exOS's seal test vectors for add, re-seal on recipient change, pending while unavailable, delete, and `recipient_not_post_quantum` for a classical recipient.

## 3. View

- [ ] 3.1 Serve `GET /runtime/models` and the `models` topic. Verification: protocol tests for authorization and pushed usage.
- [ ] 3.2 Add the read-only Models page to the app. Verification: app tests that no control changes providers.

## 4. Local bridge

- [ ] 4.1 Add the vsock 8447 listener in `Sources/Macus/Virtualization` with the loopback-or-local-network rule, resolution on every connection and `max_concurrency`. Verification: unit tests for public, rebinding and unregistered targets and for `provider_busy`.
- [ ] 4.2 On isolated appliance state, run pi in an instance against a model server on the local network, against one on the Mac and against a relayed provider. Verification: hardware acceptance record with spend shown on the Models page.
- [ ] 4.3 Add `--check` to `macus models add` for `local` providers. Verification: tests for an unreachable server, a missing model and a public address, each saving nothing.
