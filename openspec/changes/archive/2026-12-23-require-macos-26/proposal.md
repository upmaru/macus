# Proposal

## Why

Macus targets macOS 26 and later. The package, formula, application and documents still declare macOS 15, an older system than Macus intends to support or test.

## What Changes

- **BREAKING**: the minimum host is Apple Silicon with macOS 26. macOS 15 is no longer supported.
- The Swift packages build for macOS 26, the Homebrew formula refuses older systems and the assembled `Macus.app` requires macOS 26.
- Current documents and active changes state the new minimum. Dated evidence, archived changes and completed tasks keep the version they recorded.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `host-integration`: the supported macOS version.

## Impact

`Package.swift`, `App/Package.swift`, `Packaging/app`, `Packaging/homebrew` and the documents. No API, state format or appliance changes. Existing state directories are untouched.

The desktop pinned in `Packaging/app/desktop.json` was built for macOS 15.0 and says so in its manifest. That minimum allows macOS 26, so it stays pinned and `assemble.py` keeps checking for that exact value. When `upmaru/opsmaru-desktop` publishes a macOS 26 build, change the pin, the check and its fixture together under `add-app-distribution` task 1.4.

Building for macOS 26 does not show that Macus runs on macOS 26 itself. That check stays with the open Homebrew and distribution tasks.
