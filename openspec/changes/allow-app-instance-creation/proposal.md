# Allow the app to create an instance

## Why

A fresh Macus has no instances, and the app cannot make the first one. A connected agent cannot either, because Macus holds no image yet and lets agents name no image server. Only the `incus` command can.

On 26 December 2026 the owner approved a plan in which the app creates one instance at a time from a form: [`add-macus-instance-creation`](https://github.com/upmaru/opsmaru-desktop/tree/5d8d800/openspec/changes/add-macus-instance-creation) in `upmaru/opsmaru-desktop`. The rules here forbid that. This change alters the rule and nothing else. The desktop work starts after it is merged.

## What Changes

- **The app may create one instance** in the project `default`. One page names it, its type, size, image and image source, and the owner confirms that page.
- **The image source is built into the application.** The confirmation covers that one instance. Nothing is stored, and no source is approved for an agent or another client.
- **One request.** It goes through the public native `/1.0` API with the application's own certificate, and is not sent again without a new confirmation.
- **Start, stop and restart stay as they are**, with all their limits.
- **Everything else stays forbidden:** delete, configure, snapshot, freeze, file transfer, any change to the runtime or gateway, and credentials for other clients.
- **Agents still cannot download images.** This answers an open question of `add-first-run-onboarding` for the first version.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `native-app` (introduced by the unarchived `add-native-app` change): the read-only boundary allows this creation besides start, stop and restart.

## Impact

- **Rules:** one sentence in `AGENTS.md`, and notes in the other changes that state the boundary. The [design](design.md#texts) lists them.
- **Tests:** one new fixture test file for what the desktop relies on.
- **Not changed:** server, gateway, trust, access log format, `/live`, the agents' image rules, the Swift code and the guest.
- **Order:** archive this change after `allow-app-instance-actions`, because its requirement replaces that text.
