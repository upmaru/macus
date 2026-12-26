# Allow the app to start, stop and restart an instance

## Why

The project rules say that Macus.app changes nothing, apart from its own enrollment and what the owner types in an instance terminal. `add-native-app` says that a workload control needs its own change. On 25 December 2026 the owner agreed to plan three: start, stop and restart, each with a confirmation. This change alters the rule and nothing else.

The rule was a promise of the app. The gateway never enforced it: it [treats every certificate with the `incus` scope as the owner with full access](../../../server/lib/macus/proxy/host.ex), and the app has such a certificate. So no server code, scope or credential changes.

## What Changes

- **The app may start, stop or restart one instance** after the owner confirms that action for that instance. It sends one request to the public native `/1.0` API with its own certificate.
- **Everything else stays forbidden by this change:** create, delete, configure, snapshot, freeze, file transfer, any change to the runtime or gateway, and credentials for other clients.
- **It never stops a temporary (ephemeral) instance**, because Incus deletes it when it stops.
- **It leaves Docker's instances alone.** It offers no action in the projects `macus-docker` and `macus-containers`, whose instances Macus manages for Docker.
- **`/live` stays read-only.** It gets no client event.

The app side is planned in `upmaru/opsmaru-desktop` as `add-macus-instance-actions`: the dialogs, the request, lost answers and force.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `native-app` (introduced by the unarchived `add-native-app` change): the read-only boundary allows exactly these three actions. `allow-app-instance-creation` later adds the confirmed creation of one instance and keeps these three with their limits.

## Impact

- **Rules, after approval:** one sentence in `AGENTS.md` and four passages in `add-native-app`, two of which also correct the project of the Docker engine. The [design](design.md#exact-wording) has the exact text. `openspec/config.yaml` does not mention the rule and stays as it is.
- **Not changed:** server, gateway, trust, access log format, `/live`, the Swift code and the guest.
- **Order:** the owner approves this change and its new wording is merged before the desktop starts to build. Archive it after `add-native-app`.
- **Later:** stage 3 of `route-workloads-through-exos` adds the three actions to its checks.
