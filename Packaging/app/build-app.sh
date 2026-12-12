#!/bin/sh
# Assemble the optional Macus.app (add-native-app, task 8.1) from the App/ package's release
# build, and sign it ad hoc:
#   OUTPUT/Macus.app/Contents/MacOS/MacusApp
#   OUTPUT/Macus.app/Contents/Info.plist      (Packaging/app/Info.plist, versioned)
#   OUTPUT/Macus.app/Contents/Resources/      (SwiftPM resource bundles, if any)
# OUTPUT defaults to App/.build/app. The app needs no entitlements: it is not sandboxed (it reads
# the state directory) and never uses Virtualization.framework. An ad-hoc signature is a
# development signature, not Developer ID signing or notarization, so Gatekeeper will not open a
# copy built elsewhere without the owner's override. Building it never touches state, launchd
# jobs, gateway trust, the macus executable or the Homebrew formula.
set -eu

usage() {
  echo "usage: Packaging/app/build-app.sh [--output ABSOLUTE_DIRECTORY] [--design-review]" >&2
  exit 2
}

fail() {
  echo "$*" >&2
  exit 1
}

root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
output="$root/App/.build/app"
name=Macus
product=MacusApp
while [ "$#" -gt 0 ]; do
  case "$1" in
    --design-review)
      name="Macus Design Review"
      product=MacusDesignReview
      shift
      ;;
    --output)
      [ "$#" -ge 2 ] || usage
      output=$2
      shift 2
      ;;
    *) usage ;;
  esac
done
case "$output" in
  /*) ;;
  *) fail "--output must be an absolute path" ;;
esac

version=$(sed -n 's/^[[:space:]]*version: "\([0-9][0-9.]*\)",$/\1/p' "$root/server/mix.exs" | head -n 1)
[ -n "$version" ] || fail "could not read the version from server/mix.exs"

swift build -c release --product "$product" --package-path "$root/App" -Xswiftc -warnings-as-errors
bin=$(swift build -c release --package-path "$root/App" --show-bin-path)
[ -x "$bin/$product" ] || fail "the release build produced no $product executable"

mkdir -p "$output"
app="$output/$name.app"
stage="$output/.$name.app.$$"
trap 'rm -rf "$stage"' EXIT INT TERM
rm -rf "$stage"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
cp "$bin/$product" "$stage/Contents/MacOS/$product"
for bundle in "$bin"/*.bundle; do
  [ -e "$bundle" ] || continue
  cp -R "$bundle" "$stage/Contents/Resources/"
done
cp "$root/Packaging/app/Info.plist" "$stage/Contents/Info.plist"
if [ "$product" = MacusDesignReview ]; then
  plutil -replace CFBundleExecutable -string "$product" "$stage/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string com.upmaru.macus.design-review "$stage/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "$name" "$stage/Contents/Info.plist"
  plutil -replace CFBundleName -string "$name" "$stage/Contents/Info.plist"
fi
plutil -replace CFBundleShortVersionString -string "$version" "$stage/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$stage/Contents/Info.plist"
plutil -lint "$stage/Contents/Info.plist" >/dev/null
printf 'APPL????' >"$stage/Contents/PkgInfo"

codesign --force --sign - --timestamp=none "$stage"
codesign --verify --strict "$stage"

rm -rf "$app"
mv "$stage" "$app"
trap - EXIT INT TERM
echo "$app"
