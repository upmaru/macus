# Assemble a development Macus.app

This Apple Silicon build packages the read-only GPUI client with the Swift helper and Elixir server from the same Macus checkout. The app has a development signature. It has no setup flow, service registration, updater, Developer ID signature or notarization. The headless installer and formula need no desktop downloads or Rust toolchain.

## Build from a clean checkout

Use macOS 26 or later, Xcode, Python 3, authenticated GitHub CLI and the [Macus build tools](../../docs/development.md). Select the Apple Silicon artifact from [the pinned desktop build](https://github.com/upmaru/opsmaru-desktop/actions/runs/50485122518). Keep the tar and JSON together. Leave the tar intact.

```sh
mkdir -p .integration/desktop .integration/assembly
gh run download 50485122518 --repo upmaru/opsmaru-desktop \
  --name opsmaru-desktop-aarch64-apple-darwin-1b9b48da368afa56cf204ef3562ecd57fa5a04a2 \
  --dir .integration/desktop
python3 Packaging/app/assemble.py --desktop .integration/desktop \
  --output "$PWD/.integration/assembly/Macus.app"
```

CI retains inputs for five days. Keep a reviewed copy of both files for rebuilds. If they expire, obtain the retained pair or review and pin a new build. Never substitute the latest download. Check the full revision, target and both file digests against the trusted build record independently of the download before updating [desktop.json](desktop.json). The accepted gateway is Macus live payload v1. The helper compatibility pin uses the Macus package version. The `helper_diagnostic` field records support for the explicit read-only check. Confirm that option in the [reviewed desktop source](https://github.com/upmaru/opsmaru-desktop/blob/1b9b48da368afa56cf204ef3562ecd57fa5a04a2/crates/desktop/src/main.rs) before accepting a new pin. Older applications can ignore it and open a window.

The assembled app requires macOS 26. The pinned desktop was built for macOS 15.0, and `assemble.py` checks for exactly that value, so change the check together with a pin that declares another minimum.

The builder checks both hashes before reading the archive, checks each embedded icon and validates the platform and contract. It runs [install-local.sh](../install-local.sh) into a temporary prefix with its normal provenance and identity checks. Pass `--cassette /absolute/path/to/opsmaru_incus-0.2.11.tama-cassette` to reuse a local release cassette with its checksum and GitHub attestation. Use a trusted, writable parent and a fresh output path. A failed build never replaces a prior app.

## Check a locally built pair

```sh
app="$PWD/.integration/assembly/Macus.app"
python3 Integration/scripts/check-desktop-assembly.py "$app"
python3 Integration/scripts/release-smoke.py --release "$app/Contents/Resources/macus-server"
```

The first check compares the receipt in `Contents/Resources/pair.json` with the pinned desktop, the helper's embedded identity and the release manifest. It compares the bundled helper’s `capabilities --json` with the desktop’s `--check-macus-helper` response and exit status. In a temporary second bundle, it checks that the same desktop refuses a missing helper and a link to the real helper, even with the real helper on PATH. It also runs an isolated Erlang evaluation, rejects a corrupt candidate and rechecks the prior seal. The smoke test copies the release into an isolated prefix and boots the gateway against a stand-in runtime. Neither registers launch agents or starts a VM.

The client lives at `Contents/MacOS/Macus`. Only `Contents/Helpers/macus` carries the virtualization entitlement. The server uses the [Resources fallback](../../openspec/changes/add-app-distribution/design.md) because signing the versioned Elixir library directories as nested code under Helpers failed. Verify the existing signatures inside the release before sealing the app so NIF digests stay intact.

For an offline window, run `"$app/Contents/MacOS/Macus" --no-menu --state-dir "$(mktemp -d)"`. Quit the window when finished. Leave installation, service activation, hardware testing and public distribution to their separate checks.

## Bundled helper qualification

Run the following checks on Apple Silicon for each new desktop pin. Use the exact [desktop revision](https://github.com/upmaru/opsmaru-desktop/tree/1b9b48da368afa56cf204ef3562ecd57fa5a04a2) in a separate checkout.

```sh
# In opsmaru-desktop
cargo test --locked -p macus-helper

# In Macus
python3 -B -m unittest Integration.tests.test_desktop_assembly
swift test --no-parallel -Xswiftc -warnings-as-errors \
  --filter 'bundledHelperError|capabilitiesUsesSuppliedOutputStream|startWithoutClient|withoutClient|startReportsBothServices|aForegroundServerIsReported|clientFailureAfterReadiness|failedStartProgress|interruptAfterTheyAreEstablished|failuresBeforeTheServices|servicesRemove|runtimeJSONExitCodesForceConflictAndTimeout|defaultTimeoutsAreAppliedWithoutWaitingForLifecycle'
```

The [adapter fixtures](https://github.com/upmaru/opsmaru-desktop/tree/1b9b48da368afa56cf204ef3562ecd57fa5a04a2/crates/macus-helper) cover the fixed commands, default state, progress, independent 1 MiB output limits, deadlines, cancellation and child reaping. A suspended launch test exchanges directories and restores the original path before the final file check. The substitute must never reach its entry point.

The Swift fixtures check both setup modes, normal and stale removal, no-op removal and the CLI error envelopes. The [desktop decoder tests](https://github.com/upmaru/opsmaru-desktop/blob/1b9b48da368afa56cf204ef3562ecd57fa5a04a2/crates/macus-helper/src/protocol/tests.rs) verify the typed result for each code. Exit 1 covers `conflict`, `invalid_configuration`, `not_found`, `unavailable`, `timeout`, `io` and `invalid_request`. Usage errors return `invalid_request` with exit 2. Interrupted setup returns `interrupted` with exit 130. The packaged desktop exposes only the capability check. Setup and removal are tested with fixtures.

### Results for the December 19 development pair

On Apple Silicon macOS 27.2.1, Macus `8def072f20f45f6faa33ebdda5dc6830180f9f3c` assembled the [pinned desktop](desktop.json) from the [merged macOS build](https://github.com/upmaru/opsmaru-desktop/actions/runs/50485122518/job/155775375829). Both verifiers accepted the independently checked archive and manifest hashes, all 11 icons, macOS 15 minimum and Macus live v1.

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
