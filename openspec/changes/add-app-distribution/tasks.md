# Tasks

Check tasks only after implementation and their specified verification pass. Hardware acceptance is opt-in, uses only isolated state directories and is recorded apart from build, signing and notarization success. Nothing is published without the owner's authorization.

## 1. Rules, dependencies and a signing proof

- [ ] 1.1 Update `AGENTS.md` and `openspec/config.yaml`: Macus installs through the Homebrew formula (headless) or `Macus.app` (DMG or cask), each complete; the runtime stays headless; the application may run only its own bundled `macus`, for explicit owner actions, and its process still never uses Virtualization.framework or the private sockets. Verify strict OpenSpec validation passes.
- [ ] 1.2 Once `add-native-app` is archived, turn this change's exception to its client-only rules (`native-app`: "Optional client application", "Gateway-only connection", "Read-only boundary") into MODIFIED `native-app` requirements here, and rebase the `service-delivery` and `startup-bootstrap` deltas on whatever `add-elixir-server` and `add-runtime-upgrade` archived. `allow-app-instance-actions` and `allow-app-instance-creation` also modify "Read-only boundary": keep the confirmed start, stop and restart and the confirmed creation of one instance, with their limits, in the text written here. `allow-app-agent-requests` modifies it too: keep the answers to agents' requests and the changes to their projects. Verify strict validation.
- [ ] 1.3 After 1.4, assemble a minimal `Macus.app` with the pinned GPUI executable and resources, `Contents/Helpers/macus` and the real server release under `Contents/Helpers/macus-server`. Sign each Mach-O with Developer ID, hardened runtime and timestamp. Notarize and staple the DMG. On a clean account at the declared GUI minimum, verify Gatekeeper acceptance, desktop launch, bundled `macus capabilities` and server boot. Record the minimum entitlements for `beam.smp`, including whether it needs `com.apple.security.cs.allow-jit`. If the release cannot seal under `Helpers`, test `Contents/Resources/macus-server` per decision 2.
- [ ] 1.4 Implement the desktop pin and compatibility checks before 1.3. Test corrupted archives, wrong target, missing assets, unsupported minimum OS and incompatible gateway or helper versions. Verify refusal preserves the old pair. Test the headless formula separately on macOS 26.

[Development assembly evidence](../../../Packaging/app/README.md#assembly-evidence--2026-12-17) covers the pinned GPUI client and paired runtime with ad-hoc signing. The signing proof and macOS 26 formula check remain open.

## 2. Bundle layout in the runtime

- [x] 2.1 Teach `ServerRelease.launcher` and `ServiceExecutable.stablePath` the bundle layout (`<app>/Contents/Helpers/macus` → `<app>/Contents/Resources/macus-server/bin/macus` under the decision 2 fallback; the bundle path is its own stable path). Verify every existing layout resolves unchanged and an executable merely named `Helpers/macus` outside an `.app` is not treated as a bundle.
- [x] 2.2 Prove `BuildIdentity` reads the nested executable's own embedded identity, not the enclosing application's `Info.plist`, or change it to read the embedded section directly. Verify with a test bundle whose app `Info.plist` carries a different version.
- [x] 2.3 Verify `macus start` from a bundled executable registers both jobs naming the bundle paths and the paired revision, and that the existing executable-conflict checks treat a Homebrew executable and a bundled one as different installations in both directions.

## 3. Command line changes

- [x] 3.1 Add `macus start --without-client`. Verify it completes with no Incus client and no Homebrew, runs no Homebrew command, writes no Incus client configuration, reports how to run `macus client setup`, and that `start` without the option still fails in preflight on such a host.
- [x] 3.2 Add `macus services remove [--state-dir] [--stale]`. Verify graceful stop, unload and deletion of both jobs naming this executable; refusal, naming the registered executable, when they name another; success without change when none is registered; and that state, data, trust, credentials and Incus remotes are untouched, so a later `start` from either installation reuses the runtime. For `--stale`, verify it accepts only the state's own labels naming a `macus` inside an `.app` path where no file exists, stops a still-running daemon gracefully through the control socket before unloading, and refuses when the named executable exists, including a live Homebrew or other-bundle executable.
  - Changed on 2026-12-24: an isolated hardware check found that the command failed while the server job was stopping, because launchd's `SIGTERMed` state was refused as ambiguous. It now waits for a stopping job to go, and `macus start` refuses one with `conflict`. `ServiceRemovalTests.swift` covers a job that lingers after each unload, jobs an earlier run left stopping, a job that outlives the deadline, a property list or the other job changed while the command waits, and start with either job stopping. The fix has fixture evidence only; it has not been run against real launchd jobs.
- [x] 3.3 Add `macus server trust token issue --client-fingerprint SHA256` for the app's own enrollment (decision 4). Verify the exact control request (scope `incus`, the bound fingerprint, the published address and server fingerprint), refused fingerprints and option conflicts, a missing endpoint, a stopped server, revocation when the output file cannot be written, that no output contains the token, the JSON replies of `issue` and `revoke`, and unchanged behavior without the option. The app's side is `add-native-app` task 4.5.

## 4. Runtime actions in the app

Implement client behavior in the shared macOS adapter. Macus owns the helper and verifies each action against the exact packaged pair.

- [x] 4.1 Qualify the upstream macOS adapter against the helper contract. Allow only the enclosing app’s `Contents/Helpers/macus`, with machine-readable output, cancellation and bounded output. Verify it refuses any other executable and maps each documented error.

[Helper qualification evidence](../../../Packaging/app/README.md#bundled-helper-qualification) covers the signed development pair, the CLI fixtures and the matching adapter tests. Location and ownership checks follow separately.

- [ ] 4.2 Add the location check: actions are offered only from `/Applications` or `~/Applications`, not translocated and not on a read-only volume. Verify each refused location with its explanation.
- [ ] 4.3 Add installation detection for the default state: none, served by this bundle, served by another installation (Homebrew, another copy, a missing bundle path). Verify each, and that a state served by another installation offers no runtime action.
- [ ] 4.4 Add Set Up (always `macus start --without-client`, decision 5) with progress. Verify the confirmation, progress mapping, a failed stage, that quitting the app afterwards leaves the runtime running, that the plan and the start have the same arguments with and without an `incus` executable on the PATH, and that the app says it did not connect the `incus` command and names `macus client setup`.
- [ ] 4.5 Add Install Command Line Tool (`/usr/local/bin` with an administrator prompt, else `~/.local/bin` with PATH guidance). Verify it never replaces a file, refuses when another `macus` resolves first, and removal deletes only a link into this bundle.
- [ ] 4.6 Add Remove Macus Services (`macus services remove`, then this bundle's command line link) and Use This Copy for a moved app (`macus services remove --stale`, then Set Up). Verify both keep state, data, trust and remotes, that Use This Copy is offered only when the registered executable is missing, and that a registration naming another existing copy is named, not removed.

## 5. Updates

- [ ] 5.1 Pin Sparkle 2 in the product bundle. Test the upstream adapter against the signed feed and EdDSA key in `Info.plist`. Verify the headless package never resolves Sparkle and the client cannot self-update separately.
- [ ] 5.2 Gate installation: when the bundled runtime is registered, postpone Sparkle's install until the owner confirms; then run the current bundled `macus services remove`, let Sparkle replace and relaunch, and run the new bundled `macus start --without-client` (decision 5). Verify with fixture feeds: postponement leaves everything unchanged, a confirmed update leaves both jobs registered for the new revision with the state untouched, the restart has the same arguments with and without an `incus` executable on the PATH and succeeds on a host with neither an Incus client nor Homebrew, an `incus` that appears on the PATH between setup and the update gets no remote, an Incus or Docker client configuration from before the update is byte for byte the same afterwards, no `incus`, `docker` or Homebrew command runs, the app says that it left those settings as they were and names `macus docker setup`, a start that fails after relaunch is reported and retried by Set Up, a refused appliance boot is reported with `macus runtime upgrade` offered and not run, an unsigned or older update is refused, and a client-only app updates without touching the runtime.

## 6. Signing, DMG, feed and cask

- [ ] 6.1 Extend `Packaging/app/build-app.sh` to place the paired runtime in the bundle, sign innermost first with the entitlements task 1.3 recorded (ad-hoc without the release identity, labelled as development), and build the DMG with an Applications link.
- [ ] 6.2 Add the release workflow: on an owner-created release tag only, build, sign with the Developer ID secrets, notarize and staple the app and DMG, run `spctl --assess` and `stapler validate`, sign the appcast entry, and attach the DMG, its SHA-256, the appcast and the notary log to the GitHub Release. Verify on a test tag in a fork or with publication disabled; document key rotation.
- [ ] 6.3 Add the `macus-app` cask for `upmaru/homebrew-tap`, generated from a release's measured SHA-256, whose `uninstall` runs the bundled `macus services remove` and never unloads by label. Verify with `brew audit --cask` and a local tap; publish only on owner authorization.

## 7. Documentation

- [ ] 7.1 Document both routes in `README.md` and `docs/installation.md` (new): choosing a route, the DMG, the cask, setup from the app, the command line tool, updates, coexistence with the formula, moving the app, removal (the app action, the cask, and the manual commands after dragging the app to the Trash). Update `Packaging/homebrew/README.md` and `docs/development.md` for the cask, the bundle layout and the release secrets.

## 8. Checks

- [ ] 8.1 Run `Integration/scripts/check.sh` and `openspec validate --all --strict --no-interactive`.

## 9. Hardware acceptance (opt-in)

The application acts only on the default state, so isolation comes from the machine and account rather than `--state-dir`. Run these only on a dedicated test Mac whose Homebrew, macOS accounts and default states hold no ordinary Macus runtime or workloads, in a macOS account created for the test. Homebrew is machine-wide, so a new account alone does not isolate it. Never run them on a Mac or account with an ordinary runtime. Remove the test account's state only after the evidence is recorded.

- [ ] 9.1 On a supported Mac account that has never had Macus or Homebrew: download the published-candidate DMG, drag the app to Applications, open it, set up Macus without an Incus client, launch a container through the app's terminal, install the command line tool and run `macus status`. Record Gatekeeper's verdict, each step, and that quitting the app leaves the instance running. Preserve data on failure.
- [ ] 9.2 On the same account, install a newer candidate through the update feed with an instance running. Record the confirmation, the graceful stop, the re-registered jobs and the instance running again with its data.
- [ ] 9.3 On the dedicated test Mac, in a test account, install the Homebrew formula and run `macus start` so that its runtime serves that account's test-only default state with a test instance, then install the cask. Record that the app attaches as a client with no runtime actions, that `brew uninstall --cask macus-app` leaves the formula's runtime running, and that moving the state to the app's runtime with `macus services remove` and Set Up keeps its instances.
