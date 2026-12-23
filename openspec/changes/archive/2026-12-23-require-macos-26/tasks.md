# Tasks

## 1. Minimum version

- [x] 1.1 Raise the platform in both Swift packages and the application's reported minimum; verify debug and release builds with warnings as errors, the tests, and the minimum recorded in the built executable.
- [x] 1.2 Raise the formula requirement, the candidate's recorded deployment target and the assembled application's `LSMinimumSystemVersion`; verify formula style and audit and the packaging tests.
- [x] 1.3 Keep the pinned desktop and the check of its declared minimum; verify the pinned archive passes that check.
- [x] 1.4 State macOS 26 in current documents and active changes; verify by search that macOS 15 remains only in dated evidence, archived changes, completed tasks and the desktop pin.

## 2. Verification

- [x] 2.1 Run `Integration/scripts/check.sh` and `mise exec -- openspec validate --all --strict --no-interactive`.
