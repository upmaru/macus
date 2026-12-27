# Proposal

## Why

Today Macus installs only through Homebrew (or a source checkout). Many Mac users do not use Homebrew and expect to install an application by dragging it from a disk image into Applications. Macus should be installable either way: **Homebrew or a DMG**, each a complete route on its own.

A DMG install is an application, so this change reverses two current rules: installation "never requires an application", and the application never runs `macus` or registers launchd jobs (`add-native-app`). It keeps the reasons behind them: the runtime stays headless and independent of any user interface, a Homebrew install never needs the app, and the app process itself never uses Virtualization.framework or the private sockets.

## What Changes

- **Two installation routes.** The Homebrew formula keeps installing the headless runtime (`macus` and the paired server release) exactly as now. A notarized `Macus.app`, distributed as a DMG and also as a Homebrew cask, carries the Swift helper and server from one Macus revision plus a separately pinned Apple Silicon build from `upmaru/opsmaru-desktop` (`add-native-app`). Either route alone gives a working Macus.
- **Developer ID signing and notarization** of `Macus.app` and everything in it, the server release's ERTS and native libraries included, with the hardened runtime. The DMG is notarized and stapled. Signing secrets live only in CI; nothing is published without the owner's authorization, and the cask carries the DMG's real checksum.
- **Runtime setup from the app.** An explicit owner action in the app runs the bundled `macus start` for the default state. The app never reimplements lifecycle: every runtime action is the bundled `macus` executable, whose existing checks and JSON output the app uses. The app refuses to set up a runtime while it runs from the disk image, a translocated path or anywhere but an Applications folder.
- **Start without the Incus CLI.** `macus start` gains an explicit option to finish with a ready runtime when no Incus client is present, leaving `macus client setup` for later, so a Mac without Homebrew can complete setup. The default behaviour is unchanged. The app always uses the option, at setup and after an update, so it never changes the owner's `incus` or Docker settings.
- **In-app updates.** The app checks a signed update feed (Sparkle 2, EdDSA signatures over HTTPS). Installing an update that replaces a registered runtime needs the owner's confirmation and follows the existing upgrade path: graceful stop, replacement, re-registration and start; an appliance upgrade, when required, stays the explicit `macus runtime upgrade`. Homebrew installs keep using `brew upgrade`.
- **Command line tool.** An explicit app action links the bundled `macus` into a directory on the PATH, never replacing another `macus`.
- **Coexistence.** The executable registered for a state decides which runtime serves it. An app whose state is served by another installation (for example the Homebrew formula) is a client of that runtime and offers no runtime action for it.
- **App enrollment.** `macus server trust token issue` gains `--client-fingerprint`, which binds the token to one client certificate. The app uses it to enroll its own certificate when the owner connects it to workloads.
- **Removal.** A new `macus services remove` stops the runtime and unregisters the jobs that name this executable, and only those, preserving state, data, trust and Incus remotes. The app's "Remove Macus services" action and the cask's uninstall step run it.

## Capabilities

### New Capabilities

- `app-distribution`: the DMG and cask routes, signing and notarization, the bundled runtime, runtime actions from the app, updates, the command line link, coexistence, removal and distribution evidence.

### Modified Capabilities

- `service-delivery`: installation may be through the application as well as headless; signed and notarized distribution of the application is no longer future scope.
- `startup-bootstrap`: `macus start` can finish without an Incus client when asked to.
- `client-cli`: `macus services remove`, and `macus server trust token issue --client-fingerprint`.

`native-app` (from `add-native-app`, not yet archived) says the application never runs `macus` or registers launchd jobs. `app-distribution` states the exception for the bundled runtime; task 1.2 turns it into `native-app` deltas once `add-native-app` is archived.

## Impact

- **Rules:** `AGENTS.md` and `openspec/config.yaml` (installation through an application, the app running its bundled `macus`).
- **Swift:** `ServerRelease` and `ServiceExecutable` (the bundle layout), `BuildIdentity` (identity of a nested executable), `StartupCoordinator` (start without a client), a new `services remove` command, and a client-bound `server trust token issue`.
- **Desktop integration.** The upstream macOS adapter presents setup, updates, command line installation, removal and recovery. Macus verifies these against its bundled helper and owns Sparkle packaging and release policy.
- **Packaging:** `Packaging/app/` (bundle assembly with the runtime, DMG, signing, notarization, appcast), a release workflow, and a cask in `upmaru/homebrew-tap`. The formula is unchanged.
- **Documentation:** installation choices, the DMG and cask, updates, removal, and how the two routes coexist.
- **Accounts and secrets:** the Upmaru Apple Developer Program account (Developer ID Application certificate, a notarization API key) and a Sparkle EdDSA key, stored as CI secrets.
- **Depends on** `add-native-app` (the application) and `add-homebrew-tap` (the tap that will carry the cask). It does not change the guest, the gateway, workloads or the Homebrew formula.
