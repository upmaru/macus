# Assemble a development Macus.app

This Apple Silicon build packages the GPUI client with the Swift helper and Elixir server from the same Macus checkout. The app has a development signature. Its first run can set up Macus and connect an agent, but nobody has done either with an assembled app yet. It has no updater, Developer ID signature or notarization. The headless installer and formula need no desktop downloads or Rust toolchain.

## Build from a clean checkout

Use macOS 26 or later, Xcode, Python 3, authenticated GitHub CLI and the [Macus build tools](../../docs/development.md). Select the Apple Silicon artifact from [the pinned desktop build](https://github.com/upmaru/opsmaru-desktop/actions/runs/51915137908). Keep the tar and JSON together. Leave the tar intact.

```sh
mkdir -p .integration/desktop .integration/assembly
gh run download 51915137908 --repo upmaru/opsmaru-desktop \
  --name opsmaru-desktop-aarch64-apple-darwin-604b5f532ab7fbd690fa8102a371e2cace8480c0 \
  --dir .integration/desktop
python3 Packaging/app/assemble.py --desktop .integration/desktop \
  --output "$PWD/.integration/assembly/Macus.app"
```

CI retains inputs for five days. Keep a reviewed copy of both files for rebuilds. If they expire, obtain the retained pair or review and pin a new build. Never substitute the latest download. Check the full revision, target and both file digests against the trusted build record independently of the download before updating [desktop.json](desktop.json). The accepted gateway is Macus live payload v1. The helper compatibility pin uses the Macus package version. The `helper_diagnostic` field records support for the explicit read-only check. Confirm that option in the [reviewed desktop source](https://github.com/upmaru/opsmaru-desktop/blob/604b5f532ab7fbd690fa8102a371e2cace8480c0/crates/desktop/src/main.rs) before accepting a new pin. Older applications can ignore it and open a window.

The assembled app and the pinned desktop both require macOS 26. `assemble.py` accepts only the minimum that the pinned manifest declares, `macOS 26.0`.

The builder checks both hashes before reading the archive, then validates the platform and contract. The manifest must list exactly the icons, fonts, theme and mark named in [assemble.py](assemble.py), and the bytes of each must match inside the executable. A refusal names every missing or unexpected resource. It runs [install-local.sh](../install-local.sh) into a temporary prefix with its normal provenance and identity checks. Pass `--cassette /absolute/path/to/opsmaru_incus-0.2.11.tama-cassette` to reuse a local release cassette with its checksum and GitHub attestation. Use a trusted, writable parent and a fresh output path. A failed build never replaces a prior app.

The archive holds only the executable. Macus therefore keeps exact copies of the license texts for the embedded fonts, the Lucide icons and the Alacritty terminal engine in [licenses](licenses). The builder checks them against the SHA-256 values in `assemble.py` and copies them to `Contents/Resources/licenses` before it signs the app.

## Check a locally built pair

```sh
app="$PWD/.integration/assembly/Macus.app"
python3 Integration/scripts/check-desktop-assembly.py "$app"
python3 Integration/scripts/release-smoke.py --release "$app/Contents/Resources/macus-server"
```

The first check compares the receipt in `Contents/Resources/pair.json` with the pinned desktop, the helper's embedded identity and the release manifest. It checks that the license texts in the app are present and unaltered. It compares the bundled helper’s `capabilities --json` with the desktop’s `--check-macus-helper` response and exit status. In a temporary second bundle, it checks that the same desktop refuses a missing helper and a link to the real helper, even with the real helper on PATH. It also runs an isolated Erlang evaluation, rejects a corrupt candidate and rechecks the prior seal. The smoke test copies the release into an isolated prefix and boots the gateway against a stand-in runtime. Neither registers launch agents or starts a VM.

The client lives at `Contents/MacOS/Macus`. Only `Contents/Helpers/macus` carries the virtualization entitlement. The server uses the [Resources fallback](../../openspec/changes/add-app-distribution/design.md) because signing the versioned Elixir library directories as nested code under Helpers failed. Verify the existing signatures inside the release before sealing the app so NIF digests stay intact.

For an offline window, run `"$app/Contents/MacOS/Macus" --no-menu --state-dir "$(mktemp -d)"`. Quit the window when finished. Leave installation, service activation, hardware testing and public distribution to their separate checks.

## Change the desktop

Each Macus revision accepts one resource list and one desktop pin. Change everything that differs in a single commit, so that one revert restores the previous desktop.

1. Take the archive and manifest from a trusted build of the merged desktop revision and check them as described [above](#build-from-a-clean-checkout). Keep the reviewed pair for the previous pin as well. Going back needs it.
2. Update `desktop.json`. Update the build number, artifact name and revision links in this file, except in the dated results.
3. Compare the `resources` in the reviewed manifest with the desktop's [candidate guide](https://github.com/upmaru/opsmaru-desktop/blob/develop/docs/candidates.md). If the list changed, update `RESOURCES` in `assemble.py`.
4. If `minimum_platform` in the reviewed manifest changed, update the value that `verify_desktop` requires in `assemble.py`, and the fixture in `Integration/tests/test_desktop_assembly.py`. Check that `LSMinimumSystemVersion` is not lower.
5. Compare `licenses` with the texts that the candidate guide says a product must ship. If a font, the icon set or the terminal engine changed, copy its license text from the same desktop revision without editing it. Update `LICENSES` in `assemble.py`. Take the hash from the desktop's `fonts.json` or `icons.json`, or from the published `alacritty_terminal` package, not from the copy.
6. Commit, then assemble into a new output path and run every check in [Check a locally built pair](#check-a-locally-built-pair) and [Bundled helper qualification](#bundled-helper-qualification). Record the results in a later commit, because they name the revision that was built.

Assembly refuses a new archive with the old list and an old archive with the new list. It never replaces an app that exists.

### Return to the previous desktop

Revert the commit that changed the desktop. This restores the previous pin, list, minimum platform and licenses together. If the change arrived as a merge, revert the merge with `git revert -m 1`. Then assemble the retained previous pair into another new path and check it.

```sh
git revert "$desktop_commit"
app="$PWD/.integration/rollback/Macus.app"
mkdir -p "$(dirname "$app")"
python3 Packaging/app/assemble.py --desktop "$previous_desktop" --output "$app"
python3 Integration/scripts/check-desktop-assembly.py "$app"
```

Set `previous_desktop` to the directory with the retained tar and JSON. Run the bundle check from the checkout that built the app, because it compares the app with that checkout's pin.

## Bundled helper qualification

Run the following checks on Apple Silicon for each new desktop pin. Use the exact [desktop revision](https://github.com/upmaru/opsmaru-desktop/tree/604b5f532ab7fbd690fa8102a371e2cace8480c0) in a separate checkout.

```sh
# In opsmaru-desktop
cargo test --locked -p macus-helper

# In Macus
python3 -B -m unittest Integration.tests.test_desktop_assembly
swift test --no-parallel -Xswiftc -warnings-as-errors \
  --filter 'bundledHelperError|capabilitiesUsesSuppliedOutputStream|startWithoutClient|withoutClient|startReportsBothServices|aForegroundServerIsReported|clientFailureAfterReadiness|failedStartProgress|interruptAfterTheyAreEstablished|failuresBeforeTheServices|servicesRemove|runtimeJSONExitCodesForceConflictAndTimeout|defaultTimeoutsAreAppliedWithoutWaitingForLifecycle|clientFingerprint|aBoundTokenWithoutItsOutputFile|servicesInspect|SetupProgressTests|MCPClientTests'
```

`SetupProgressTests` and `MCPClientTests` are source files. The filter also matches the file of a test, so each name selects every test in that file, 37 in all.

The [adapter fixtures](https://github.com/upmaru/opsmaru-desktop/tree/604b5f532ab7fbd690fa8102a371e2cace8480c0/crates/macus-helper) cover the fixed commands, default state, the setup plan, the detached setup and its progress file, the access of agents, independent 1 MiB output limits, deadlines, cancellation and child reaping. A suspended launch test exchanges directories and restores the original path before the final file check. The substitute must never reach its entry point.

The Swift fixtures check both setup modes, the setup plan and progress file, installation inspection, normal and stale removal, no-op removal, the enrollment token requests, the agent clients and the CLI error envelopes. The desktop's copies of the plan and progress examples must be the same files as `Integration/fixtures/setup`. The [desktop decoder tests](https://github.com/upmaru/opsmaru-desktop/blob/604b5f532ab7fbd690fa8102a371e2cace8480c0/crates/macus-helper/src/protocol/tests.rs) verify the typed result for each code. Exit 1 covers `conflict`, `invalid_configuration`, `not_found`, `unavailable`, `timeout`, `io` and `invalid_request`. Usage errors return `invalid_request` with exit 2. Interrupted setup returns `interrupted` with exit 130. On its command line, the packaged desktop exposes only the capability check. In its window, **Get Started** inspects the installation and reads the setup plan, **Set Up** starts the helper detached, **Connect to workloads** asks for an enrollment token or revokes one, and the agent page adds, lists and removes agent clients. **Copy Diagnostics** reads the runtime status. Setup and removal are tested with fixtures.

### Results for the December 26 development pair

On Apple Silicon macOS 27.2.1, Macus `1a3c65c761af3f6cb747627e3c6d570ecbe60027` assembled the [pinned desktop](desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/51915137908/job/160509157143). The archive and manifest hashes matched the ones in that build's log, and the desktop's own verifier accepted the pair with this pin. This desktop adds the first run, access for agents, a terminal in an instance, its processes and coding agents, and start, stop and restart. Its manifest lists 25 resources: the 21 of the December 24 pair, unchanged, and the `activity`, `arrow-left`, `circle` and `copy` icons. The app has one more license text, for the terminal engine. The macOS 26.0 minimum is the same.

- The bundle check passed: the receipt, helper identity and server manifest agreed on Macus 0.1.0 and the same source revision, and the four license texts were present and unaltered. The desktop returned `compatible` for the real pair and `refused` for a missing or redirected helper. A corrupt replacement left the app unchanged.
- Deep strict signature checks passed before and after a ZIP round trip, and the extracted app was identical.
- The isolated release smoke passed with one listener and a clean server-only shutdown.
- A one-off program sent this desktop's own arguments to the app's helper and read the replies with this desktop's decoders. It used a copy of the app's server, a stand-in runtime socket and temporary state. The capability check, the setup plan of an empty state, the enrollment token, and adding, changing, listing and removing each kind of agent matched. So did the errors for an unknown agent, an invalid fingerprint and a stopped server. No reply to an added agent held the secret of its token. The runtime status was only tried without a runtime.
- All 85 adapter tests at the desktop revision passed. Three more are ignored: two are helpers that other tests start, and the opt-in disk image test did not run. The 72 selected Swift tests and 10 desktop assembly tests passed. The desktop's plan and progress examples are the same files as the ones here.
- With a temporary home, an empty state directory and `--no-menu`, the app created its window. Eight seconds later it had no helper running and no network connection open. It wrote nothing to either directory and created no identity.
- For rollback, reverting `725934d` in a separate checkout gave the same files as its parent. It assembled the retained pair for desktop `298f0f6`, and that app passed the bundle check.
- Each revision refused the other's desktop with a digest mismatch and created no app.

The first run did not show in this check, because the app offers it only for the default state directory. Nobody looked at the window's content. No setup was started, no installation was inspected, and neither Claude Code nor Codex was connected. The app was not installed, no launch agent or VM was used, and nothing was run on macOS 26 itself. The bundled startup fixture was not repeated. Setup, enrollment, agents, instance actions and the terminal against a running Macus, VoiceOver, hardware and distribution remain separate.

### Results for the December 24 development pair

On Apple Silicon macOS 27.2.1, Macus `69d7c3d2ec4cced59002c89ea60fac470a91f036` assembled the [then pinned desktop](https://github.com/upmaru/macus/blob/69d7c3d2ec4cced59002c89ea60fac470a91f036/Packaging/app/desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/51520726402/job/159223660811). The archive and manifest hashes matched the ones in that build's log, and the desktop's own verifier accepted the pair with this pin. This desktop adds the Instances page and **Connect to workloads**. Its manifest lists 21 resources: the 20 of the December 23 pair, unchanged, and the `boxes` icon. The license texts and the macOS 26.0 minimum are the same.

- The bundle check passed: the receipt, helper identity and server manifest agreed on Macus 0.1.0 and the same source revision. The desktop returned `compatible` for the real pair and `refused` for a missing or redirected helper. A corrupt replacement left the app unchanged.
- Deep strict signature checks passed before and after a ZIP round trip, and the extracted app was identical.
- The isolated release smoke passed with one listener and a clean server-only shutdown.
- The app's helper issued and revoked an enrollment token with the exact arguments of this desktop, against a copy of the app's server with temporary state. The replies had every field that the desktop's decoder requires. The token was only in its private file and named that server. An invalid fingerprint and a stopped server were refused and left no file. A one-off script sent the requests, not the desktop, and no token was redeemed.
- All 30 adapter tests at the desktop revision, 27 selected Swift tests and 10 desktop assembly tests passed. The opt-in disk image test did not run.
- With a temporary home, an empty state directory and `--no-menu`, the app opened its window. Six seconds later it had no helper running and no network connection open. It wrote nothing to either directory and created no identity.
- For rollback, reverting `69d7c3d` in a separate checkout gave the same files as its parent. It assembled the retained pair for desktop `72df25a`, and that app passed the bundle check.
- Each revision refused the other's desktop with a digest mismatch and created no app.

Nobody looked at the window's content, and **Connect to workloads** was not used. The app was not installed, no launch agent or VM was used, and nothing was run on macOS 26 itself. The bundled startup fixture was not repeated. Enrollment and the instance list against a running Macus, hardware and distribution remain separate.

### Results for the December 23 development pair

On Apple Silicon macOS 27.2.1, Macus `b3987d8fec0750a198ac392a94610c20d14649c3` assembled the [then pinned desktop](https://github.com/upmaru/macus/blob/b3987d8fec0750a198ac392a94610c20d14649c3/Packaging/app/desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/51320986274/job/158543870019). The archive and manifest hashes matched the ones in that build's log, and the desktop's own verifier accepted the pair with this pin. The 20 resources and three license texts are the same as in the December 22 pair. The desktop, the helper and the app all declare macOS 26.0 as their minimum.

- The bundle check passed: the receipt, helper identity and server manifest agreed on Macus 0.1.0 and the same source revision. The desktop returned `compatible` for the real pair and `refused` for a missing or redirected helper. A corrupt replacement left the app unchanged.
- Deep strict signature checks passed before and after a ZIP round trip, and the extracted app was identical.
- The isolated release smoke passed with one listener and a clean server-only shutdown.
- All 25 adapter tests at the desktop revision, 23 selected Swift tests and 10 desktop assembly tests passed. The opt-in disk image test did not run.
- For rollback, reverting `b3987d8` in a separate checkout gave the same files as its parent. It assembled the retained pair for desktop `cc7d07f`, and that app passed the bundle check.
- Each revision refused the other's desktop with a digest mismatch and created no app.

The app was not opened in a window or installed, and no launch agent or VM was used. This desktop was built with the macOS 26.5 SDK, so the look of its window and system controls still needs a check. Nothing was run on macOS 26 itself. The bundled startup fixture was not repeated. Hardware and distribution remain separate.

### Results for the December 22 development pair

On Apple Silicon macOS 27.2.1, Macus `60bfe0bf047467ef2ab595e2189291856559dba8` assembled the [then pinned desktop](https://github.com/upmaru/macus/blob/60bfe0bf047467ef2ab595e2189291856559dba8/Packaging/app/desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/51057103908/job/157643652845). The archive and manifest hashes matched the ones in that build's log. This desktop has the Upmaru design, with 20 listed resources in place of 11 icons.

- The bundle check passed: the receipt, helper identity and server manifest agreed on Macus 0.1.0 and the same source revision, and the three license texts were present and unaltered. The desktop returned `compatible` for the real pair and `refused` for a missing or redirected helper. A corrupt replacement left the app unchanged.
- Deep strict signature checks passed before and after a ZIP round trip, and the extracted app was identical.
- The isolated release smoke passed with one listener and a clean server-only shutdown.
- All 25 adapter tests at the desktop revision, 23 selected Swift tests and 10 desktop assembly tests passed. The opt-in disk image test did not run.
- For rollback, reverting `60bfe0b` in a separate checkout gave the same files as `f717d0d`. It assembled the retained pair for desktop `1b9b48d`, and that app passed the bundle check.
- Each revision refused the other's desktop with a digest mismatch and created no app.

The app was not opened in a window or installed, and no launch agent or VM was used. The bundled startup fixture was not repeated. Hardware and distribution remain separate.

### Results for the December 19 development pair

On Apple Silicon macOS 27.2.1, Macus `8def072f20f45f6faa33ebdda5dc6830180f9f3c` assembled the [then pinned desktop](https://github.com/upmaru/macus/blob/8def072f20f45f6faa33ebdda5dc6830180f9f3c/Packaging/app/desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/50485122518/job/155775375829). Both verifiers accepted the independently checked archive and manifest hashes, all 11 icons, macOS 15 minimum and Macus live v1.

- The receipt, helper identity and server manifest agreed on Macus 0.1.0 and the same source revision. Deep strict signature checks passed before and after ZIP extraction. A corrupt replacement left the prior executable and seal intact.
- The desktop returned `compatible` with exit 0 for the real pair. Missing and redirected helpers returned `refused` with exit 1 in the second layout. The unpacked app ran with the menu disabled and left the temporary state directory empty.
- All 10 adapter tests, 23 selected Swift tests and six desktop assembly tests passed. The isolated release smoke verified one listener and clean shutdown. The bundled startup fixture used simulated launchd and Incus, recovered after interruption and preserved both fixture disks. No VM or installed services were used.
- The current skipped-client decoder accepts ordinary paths and shell quoting for spaces and apostrophes. A home path containing a control or bidirectional formatting character can produce escaped guidance the decoder rejects. The app does not execute guidance or retry setup.

These checks cover the development pair. Location eligibility, installation detection, owner actions, hardware and distribution remain separate.

## Service inspection evidence

The read-only [inspection command](../../docs/cli.md#service-pair) supplies registration evidence for [installation detection](../../openspec/changes/add-app-distribution/tasks.md#4-runtime-actions-in-the-app). Run the following from the checkout used to build the development app.

```sh
swift test --no-parallel -Xswiftc -warnings-as-errors --filter 'servicesInspect|servicesRemove'
python3 -B Integration/scripts/cross-component-fixture.py \
  --app "$PWD/.integration/assembly/Macus.app" --incus "$(command -v incus)"
```

On Apple Silicon, Macus `14aeabbf7d5cc5010b54bf90b495e85c76ae6e2a` with desktop `1b9b48da368afa56cf204ef3562ecd57fa5a04a2` passed all 13 focused Swift tests and the isolated bundled startup fixture. The packaged helper reported `current` for its own jobs and issued only two launchd reads during inspection. With synthetic saved registrations and a launchd stand-in, it also distinguished no registration, Homebrew, another app and a missing app. A conflicting program produced no success result. No installed service or VM was used.

The packaged desktop still needs to present the location and registration results and demonstrate that a foreign registration disables runtime actions. Neither distribution task is complete on helper evidence alone.

## Assembly evidence · 2026-12-17

On Apple Silicon macOS 27.2.1 (26B131), Macus `01546f1bc239f6afe0ddba0bacc033ecbfed67f8` assembled helper and server 0.1.0 with Opsmaru Desktop `8270bde2eeaf69cb04b41a2ba92c5b3934ac31d3` from the [merged native build](https://github.com/upmaru/opsmaru-desktop/actions/runs/50063775742). The archive and external manifest matched the [then-current hashes](https://github.com/upmaru/macus/blob/80dc95b2113f00b78c3b89a0683bfb7da6469335/Packaging/app/desktop.json). This covers the Apple Silicon portion of [desktop candidate assembly](https://github.com/upmaru/opsmaru-desktop/blob/8270bde2eeaf69cb04b41a2ba92c5b3934ac31d3/openspec/changes/add-shared-desktop/tasks.md#L29).

- The Helpers layout failed ad-hoc signing at a versioned Elixir library directory. With the Resources fallback, all 24 server Mach-O signatures verified. Deep strict verification passed before and after a ZIP round trip.
- The nested helper reported host capabilities and its embedded identity matched the release and receipt. The bundled launcher evaluated OTP 27. The isolated release smoke passed with one listener and a clean server-only shutdown.
- A corrupt archive failed before staging. The original executable and resource seal hashes were unchanged and the bundle still verified.
- The unpacked GPUI application opened a window with an empty temporary state directory and menu disabled. No VM, launch agent or installed runtime was needed.

The headless formula on macOS 15, installed service lifecycle, VoiceOver, Developer ID signing and notarization remain separate checks.

## Bundled startup fixture

With a trusted local development bundle, the server's test dependencies and the standard Incus CLI, run the following from the checkout.

```sh
python3 Integration/scripts/cross-component-fixture.py --app "$app" --incus "$(command -v incus)"
```

The fixture copies the app, changes the outer version and source revision to incompatible values and signs the copy ad hoc. It runs the nested `macus start` with temporary state, a launchctl stand-in and a simulated guest. A successful start must pass the helper's pairing check. The fixture inspects both registered jobs and checks the server's `MACUS_EXPECTED_REVISION` against the release and bundle receipt. No jobs are installed in the user's launchd domain.

On 2026-12-18, Macus `e7891b909b4688971ad9874951459cca413c4f59` with Opsmaru Desktop `8270bde2eeaf69cb04b41a2ba92c5b3934ac31d3` passed on Apple Silicon macOS 27.2.1 with Incus CLI 7.5.1. The helper paired as 0.1.0 despite the outer 99.0.0. The two jobs named `Contents/Helpers/macus` and `Contents/Resources/macus-server/bin/macus`. The server recovered during startup and the simulated disks stayed unchanged.

[Swift tests](../../Tests/MacusTests/ServiceIdentityTests.swift) exercise both installation directions with the same state and build. They present the other installation's runtime and server jobs separately and verify that each conflict prevents activation.
