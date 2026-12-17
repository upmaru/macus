# Assemble a development Macus.app

This Apple Silicon build packages the read-only GPUI client with the Swift helper and Elixir server from the same Macus checkout. The app has a development signature. It has no setup flow, service registration, updater, Developer ID signature or notarization. The headless installer and formula need no desktop downloads or Rust toolchain.

## Build from a clean checkout

Use macOS 15 or later, Xcode, Python 3, authenticated GitHub CLI and the [Macus build tools](../../docs/development.md). Select the Apple Silicon artifact from [the pinned desktop build](https://github.com/upmaru/opsmaru-desktop/actions/runs/50063775742). Keep the tar and JSON together. Leave the tar intact.

```sh
mkdir -p .integration/desktop .integration/assembly
gh run download 50063775742 --repo upmaru/opsmaru-desktop \
  --name opsmaru-desktop-aarch64-apple-darwin-8270bde2eeaf69cb04b41a2ba92c5b3934ac31d3 \
  --dir .integration/desktop
python3 Packaging/app/assemble.py --desktop .integration/desktop \
  --output "$PWD/.integration/assembly/Macus.app"
```

CI retains inputs for five days. Keep a reviewed copy of both files for rebuilds. If they expire, obtain the retained pair or review and pin a new build. Never substitute the latest download. Check the full revision, target and both file digests against the trusted build record independently of the download before updating [desktop.json](desktop.json). The accepted gateway is Macus live payload v1. The helper compatibility pin uses the Macus package version. The desktop does not invoke the helper.

The builder checks both hashes before reading the archive, checks each embedded icon and validates the platform and contract. It runs [install-local.sh](../install-local.sh) into a temporary prefix with its normal provenance and identity checks. Pass `--cassette /absolute/path/to/opsmaru_incus-0.2.11.tama-cassette` to reuse a local release cassette with its checksum and GitHub attestation. Use a trusted, writable parent and a fresh output path. A failed build never replaces a prior app.

## Check a locally built pair

```sh
app="$PWD/.integration/assembly/Macus.app"
python3 Integration/scripts/check-desktop-assembly.py "$app"
python3 Integration/scripts/release-smoke.py --release "$app/Contents/Resources/macus-server"
```

The first check compares the receipt in `Contents/Resources/pair.json` with the pinned desktop, the helper's embedded identity and the release manifest. It runs `capabilities` and an isolated Erlang evaluation, rejects a corrupt candidate and rechecks the prior seal. The smoke test copies the release into an isolated prefix and boots the gateway against a stand-in runtime. Neither registers launch agents or starts a VM.

The client lives at `Contents/MacOS/Macus`. Only `Contents/Helpers/macus` carries the virtualization entitlement. The server uses the [Resources fallback](../../openspec/changes/add-app-distribution/design.md) because signing the versioned Elixir library directories as nested code under Helpers failed. Verify the existing signatures inside the release before sealing the app so NIF digests stay intact.

For an offline window, run `"$app/Contents/MacOS/Macus" --no-menu --state-dir "$(mktemp -d)"`. Quit the window when finished. Leave installation, service activation, hardware testing and public distribution to their separate checks.
