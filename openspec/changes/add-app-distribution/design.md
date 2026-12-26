# Design

## Context

Macus installs through a Homebrew formula (`add-homebrew-tap`) or `Packaging/install-local.sh`. Both lay out `<prefix>/bin/macus` (the Swift executable, ad-hoc signed with `com.apple.security.virtualization`) beside `<prefix>/libexec/macus` (the bundled-ERTS server release). `ServerRelease.launcher(forServiceExecutable:)` derives the release from that layout, and `ServiceExecutable.stablePath` registers Homebrew's stable `opt` path, not the versioned Cellar path. Installation is passive: `macus start` writes two per-user launchd jobs naming the executable and the release revision, and refuses a state whose registered job names another executable ("Actual executable conflict").

`macus start` also configures the standard Incus client. When none is on the PATH it installs one with Homebrew, and without Homebrew it stops: "Incus CLI was not found on PATH and Homebrew is not installed".

`add-native-app` adds `Macus.app`, a gateway client that never runs `macus`, never registers launchd jobs and is never required. Its packaging is ad-hoc signed; Developer ID signing, notarization and a cask are its future scope.

The owner wants Macus installable from Homebrew **or** a DMG, with in-app updates, a command line tool offered from the app, and the app also available as a cask. Upmaru has an Apple Developer Program account.

## Goals

- Either route alone installs a working Macus; neither needs the other.
- One application artifact for the DMG and the cask, signed with Developer ID and notarized.
- The runtime stays headless: its processes are the same `macus` and server release whichever route installed them, and it keeps running without the app.
- No lifecycle logic is duplicated: the app runs its bundled `macus`.
- Two installations on one Mac never fight over a state.

## Non-goals

- Changing the Homebrew formula, its bottles or their ad-hoc signing.
- App Store distribution or sandboxing.
- Runtime controls in the app beyond setup, update, the command line link and removal (stop, restart, reset and isolated states stay in the CLI).
- Automatic appliance upgrades.
- Bundling the Incus or Docker command line clients.

## Decisions

### 1. One application, two channels; the formula stays headless

Macus consumes a precompiled `upmaru/opsmaru-desktop` archive containing the Rust and GPUI Kit executable and resources. Its version can advance independently of the Swift helper and Elixir release, which must match each other. The Macus release records the exact pair. The upstream archive is a build input. Only Macus produces the installable application.

Before extraction check the archive against a reviewed SHA-256 pin. Check the expected version, revision, Apple Silicon target, OS minimum, resources and supported gateway and helper contract versions before signing. Reject mismatches, retain the last compatible pair, and never fetch a floating latest build. Attach to an existing formula installation only within its supported range. On mismatch explain which component needs updating and leave that installation untouched. The DMG and the cask (`upmaru/tap/macus-app`) ship that same notarized bundle; the cask points at the DMG and pins its real SHA-256. The formula keeps shipping only the headless runtime.

| Option | Decision |
| --- | --- |
| **App with bundled runtime for DMG and cask; headless formula** | Chosen. Each route is complete; Homebrew users choose headless, the app, or both. |
| App-only DMG; runtime always from Homebrew | Rejected: the owner wants a route without Homebrew. |
| A `.pkg` installer for the runtime | Rejected for now: the owner asked for drag-and-drop; a package installer can be added later from the same signed payload. |
| Runtime installed by the app on first launch into another location | Rejected: two copies to keep in step, and a removal that dragging the app to the Trash cannot see. |

### 2. Bundle layout and identity

```
Macus.app/Contents/
  MacOS/Macus                  pinned Opsmaru Desktop executable
  Resources/                   matching icons and desktop assets
  Helpers/macus                the Swift runtime executable (virtualization entitlement)
  Helpers/macus-server/        the server release: bin/macus, releases/, lib/, erts-*/
  Frameworks/Sparkle.framework
  Info.plist                   com.upmaru.macus.app, SUFeedURL, SUPublicEDKey
```

`ServerRelease.launcher` learns this layout: an executable at `<app>/Contents/Helpers/macus` uses `<app>/Contents/Helpers/macus-server/bin/macus`; every other layout is unchanged. `ServiceExecutable.stablePath` returns the bundle path itself, so the jobs name `/Applications/Macus.app/Contents/Helpers/macus`.

`BuildIdentity` reads `Bundle.main`. For a helper inside an app bundle that may resolve to the app's `Info.plist` rather than the executable's embedded one. The executable must read its own embedded identity; task 2.2 proves it does, or changes it to read the embedded `__info_plist` section directly.

Apple's guidance puts nested code in `Contents/Helpers` (or `MacOS`, `Frameworks`), not `Resources`. Whether `codesign` and the notary service accept a release tree, with `.beam` files and directories, under `Helpers` is the first thing to prove (task 1.3). If they do not, the release moves to `Contents/Resources/macus-server` with every Mach-O inside signed individually before the bundle is sealed, and `ServerRelease` follows.

### 3. Signing and notarization

Every Mach-O in the bundle is signed with the Developer ID Application identity, the hardened runtime and a secure timestamp, innermost first: the ERTS executables (`beam.smp`, `erl_child_setup`, `inet_gethost`, `epmd`, …), the NIF libraries of the release (for example `exqlite` and `teals`), Sparkle and its helpers, `Helpers/macus`, then the app. Entitlements:

- `Helpers/macus`: `com.apple.security.virtualization` only.
- `beam.smp`: `com.apple.security.cs.allow-jit`, because the BEAM JIT maps writable and executable memory, which the hardened runtime otherwise forbids. Task 1.3 confirms what it needs and grants nothing more.
- Everything else, the app included: none. The app is not sandboxed: it reads the state directory and runs its helper.

All code is signed by the same team, so library validation stays on. The DMG is signed, submitted with `notarytool` and stapled, and so is the app inside it. `spctl --assess` and `stapler validate` are part of the release checks.

The Developer ID certificate, the notarization API key and the Sparkle EdDSA private key are CI secrets of a release workflow that runs only for a release tag the owner creates. Development builds stay ad-hoc signed and say so; they are never published.

### 4. The app runs its bundled `macus`

Every runtime action in the app runs `Contents/Helpers/macus` as a child process with machine-readable output and maps its results and errors:

- **Set up:** `macus start --without-client` for the default state, always with that option (decision 5), after the owner confirms.
- **Install the command line tool:** decision 7.
- **Update:** decision 6.
- **Remove Macus services:** `macus services remove` (decision 9).
- **Enroll the app:** `macus server trust token issue --client-fingerprint`, and `macus server trust token revoke` for a token the app could not redeem, after the owner chooses to connect the app to workloads. This covers only the app's own `incus` token, bound to its own certificate, for the state it observes.

The app process itself still never uses Virtualization.framework, never opens `runtime.sock` or `incus.sock`, and observes the runtime only through the gateway as `add-native-app` specifies. The bundled `macus` does everything else, under the same checks as from a terminal. This replaces `add-native-app`'s "never runs `macus`" for the bundled executable only; the app never runs another installation's `macus` or `incus`.

Enrollment differs from the other actions in two ways. It acts on the state the app observes, which need not be the default one, because it only asks that state's running server for a token. It also does not need a stable app location, because it registers no job. The helper never prints the token: it writes it to a new 0600 file that the app names, reads and deletes. The address and server certificate come from the state's published endpoint, so the app cannot ask for a token that points elsewhere.

The app offers the other actions only from a stable location: `/Applications` or `~/Applications`, not translocated (`SecTranslocateIsTranslated`) and not on the read-only disk image. Elsewhere it explains that it must be moved first, because the jobs would name a path that disappears.

### 5. Starting without the Incus client

`macus start --without-client` does everything `start` does up to a ready runtime and a published gateway, then skips Incus client discovery, installation and remote registration. It succeeds with the runtime ready and reports that no Incus remote was configured and how to add one (`macus client setup`). Without the option, `start` behaves exactly as today, so the command line keeps its default.

**The app always uses the option:** for the setup plan, Set Up, Try Again, Use This Copy and the restart after an update. It does not matter whether an `incus` command is on the PATH, or how the runtime was first set up. The app's own connection needs no Incus client: it reaches Incus through the gateway with its own certificate. Connecting the `incus` command is a separate step that the owner takes with `macus client setup`.

*Changed from the first draft,* which left the option out when an Incus client was on the PATH. That had three problems (upmaru/macus#147):

- It disagreed with `add-first-run-onboarding`, whose plan and setup always pass the option.
- An update could add an Incus remote that setup had skipped, only because the owner had installed `incus` in between.
- An app opened from the Finder gets a short PATH without Homebrew's folders, so the same Mac could give different answers.

**What the option leaves alone.** `start` runs no `incus`, `docker` or Homebrew command with it, and it reads and writes no configuration of theirs. An earlier Incus remote, its certificates and the default remote stay byte for byte as they were. The remote keeps working, because `start` changes neither the server's address nor its certificate.

**Docker** is skipped too. For an owner who set up Docker before an update:

- **Kept:** the recorded choice to use Docker and to forward ports, the engine with its containers, and the Docker context on the Mac. The engine starts with Incus (`boot.autostart`), so Docker normally works again without a further step.
- **Not done:** the Docker stage of an ordinary `start`. It starts an engine that did not come up, creates a missing one, brings its shared folders in line and adjusts Macus's own Docker projects when a new version needs that. If one of these is needed, Docker requests fail until it runs.
- **Repair:** `macus docker setup`, or an ordinary `macus start` from a terminal. The app runs neither. After an update it says that it left the `incus` and Docker settings as they were, and names `macus docker setup` for the case that Docker does not answer.

### 6. Updates with Sparkle 2

The Macus bundle embeds Sparkle 2 through the upstream macOS adapter, outside the headless Swift package. Update the whole product together. Disable independent desktop replacement. Configure Sparkle with an EdDSA public key in `Info.plist` and a feed at a stable HTTPS URL, `https://github.com/upmaru/macus/releases/latest/download/appcast.xml`. Each release's appcast entry is signed by the release workflow.

Downloading may happen in the background. Installing does not happen silently while the bundled runtime is registered: replacing the bundle replaces the executable and release that the jobs run. The app shows the update and, on the owner's confirmation:

1. runs the current bundled `macus services remove`, which stops the runtime gracefully (instances stop with it, which the confirmation says) and unregisters both jobs, keeping all data. This is the stop-and-unload half of the documented Homebrew upgrade sequence: `start` reuses a registered job rather than rewriting its plist, so the old registration must go first;
2. lets Sparkle replace the bundle and relaunch the app;
3. the new app finds no registration, remembers that the update interrupted a running runtime, and runs the new bundled `macus start --without-client`, as Set Up does (decision 5). This registers both jobs for the new revision. The restart needs no Incus client or Homebrew, and it leaves the owner's `incus` and Docker settings as they were, even if the PATH changed since setup;
4. if `start` reports that the state needs an appliance upgrade, the app says so and offers `macus runtime upgrade` as a separate confirmed action.

If the relaunched app cannot start the runtime, it reports the failed stage like any failed setup; the state is untouched and Set Up retries.

When the bundled runtime is not registered (the app is only a client), Sparkle's ordinary flow applies. A failed replacement leaves the previous bundle, which Sparkle guarantees; a failed start leaves the runtime stopped with its data, reported like any failed start. Downgrades are refused by the feed's version ordering.

### 7. Command line tool

"Install Command Line Tool" links `/usr/local/bin/macus` to `Contents/Helpers/macus` after a macOS administrator prompt. If the owner declines, it offers `~/.local/bin/macus` and shows how to add that directory to the PATH. It never replaces an existing file there, and it refuses, naming it, when another `macus` already resolves first on the PATH (such as Homebrew's). Running the link gives the same `macus` the jobs use, so `macus status` or `macus client setup` from a terminal works on the app's runtime.

### 8. Coexistence

The executable registered for a state decides who serves it, as `start` already enforces:

- If the default state's jobs name another executable (the Homebrew formula's, or another copy of the app), the app is a client of that runtime and offers no setup, update-restart or removal for it. It says which installation serves the state.
- If the formula's `macus start` meets the app's registration, it refuses as today ("Actual executable conflict") and names the app's path.
- Moving the runtime from one installation to the other is explicit: `macus services remove` with the old one, then `start` with the new one. Data, trust and remotes are kept.

**A moved app.** The app can run only its own bundled `macus`, and `services remove` refuses jobs that name another executable, so a stale registration needs its own checked path:

- **The registered executable no longer exists** (the owner moved or renamed the app, the common case): the app offers "Use this copy", which runs `macus services remove --stale`, then Set Up. `--stale` accepts only jobs of the selected state's own labels whose plists name a `macus` inside an `.app` bundle path where no file exists. It stops the runtime gracefully through the state's control socket first, because a daemon started before the move may still be running from the moved file. Then it unloads and deletes the plists, keeping all data. It refuses when the named executable exists.
- **The registered executable exists** (another copy of `Macus.app`, or Homebrew): it is another installation. The app names it and says to remove its services from that installation (its own app action, or its `macus services remove`). It never removes another live installation's jobs.

### 9. Removal

`macus services remove [--state-dir] [--stale]` stops the runtime gracefully, unloads both jobs and deletes their plists, but only when the registered jobs name this executable, or, with `--stale`, an application-bundle executable that no longer exists (decision 8). Otherwise it refuses and names the registered executable. It never deletes the state directory, appliance data, gateway trust or Incus remotes, and it does not remove the command line link (the app does that).

- Unloading a job can return while launchd still reports it as `SIGTERMed`, or `SIGKILLed` once its exit timeout has passed. Such a job is still registered, so the command waits for it to go before it unloads the next job or deletes a property list. `macus start` refuses a job in that state instead of reusing an endpoint that is about to close.
- The app's "Remove Macus services" runs it, then removes a command line link that points into this bundle.
- The cask's `uninstall` stanza runs the bundled `macus services remove` before the app is deleted, instead of `launchctl` by label, because the label is the same for every installation and a label-based unload would stop a Homebrew runtime.
- Dragging the app to the Trash cannot run anything. The jobs then name a missing executable and fail at the next login without touching data. The documentation gives the manual commands, and a later `macus start` from any installation reports the stale registration as it does today.

## Risks / Trade-offs

- **The application becomes part of installation.** A user of the DMG route has no headless installation. Mitigation: the runtime itself is unchanged and headless; the formula route stays fully headless; the app runs only the bundled `macus`.
- **Notarizing a BEAM release.** Many Mach-O files, a JIT, NIFs and a non-standard tree. Mitigation: task 1.3 proves signing, notarization and launch of a minimal bundle before any other work.
- **Code under `Helpers`.** The release tree may not seal there. Mitigation: the `Resources` fallback in decision 2.
- **Updates replace what launchd runs.** Mitigation: the bundle is replaced only after a confirmed graceful stop; `start` re-registers; appliance upgrades stay explicit.
- **Two installations on one Mac.** Mitigation: the registered executable decides; refusals name the other installation; removal checks the executable, not the label.
- **Dragging to the Trash leaves jobs.** Mitigation: documented removal, the app action, the cask's uninstall step, and nothing touches data.
- **Secrets.** A leaked Developer ID or Sparkle key lets someone sign updates. Mitigation: CI secrets only, a release workflow gated on owner-created tags, and documented rotation.
- **Hosted feed.** GitHub Releases availability decides update availability. Accepted for now.

## Migration

None for existing installations. A Homebrew user who later installs the app keeps their runtime; the app attaches to it as a client (decision 8).

## Open Questions

- The exact entitlements `beam.smp` needs under the hardened runtime (task 1.3).
- Whether a release tree under `Contents/Helpers` seals and notarizes (task 1.3).
- Whether the app should later offer the Docker repair after an update itself, as a separate confirmed action. Until the owner of the product decides, it only names `macus docker setup` (decision 5).
