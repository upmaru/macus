#!/bin/sh
# add-native-app task 1.2: the headless macus package never depends on the optional app or on
# UI frameworks, and the app's own targets never reference Virtualization.framework. The app
# binary links Macus, and so the framework, but must never use it.
#
# Run from the repository root after `swift build` here and in App/.
set -eu

fail() {
    echo "check-app-boundary: $1" >&2
    exit 1
}

# The root package knows nothing of the app.
if grep -Eq 'MacusApp|MacusUI|SwiftTerm|SwiftUI' Package.swift; then
    fail "the root Package.swift refers to the app or a UI dependency"
fi
if grep -qi 'swiftterm' Package.resolved; then
    fail "the root Package.resolved pins SwiftTerm"
fi

# The macus executable links no UI framework and no terminal view.
macus=.build/debug/macus
[ -x "$macus" ] || fail "$macus is missing; run swift build first"
if otool -L "$macus" | grep -Eq '/(SwiftUI|AppKit|Cocoa)\.framework/'; then
    fail "macus links a UI framework"
fi
if nm "$macus" | grep -qi 'swiftterm'; then
    fail "macus contains SwiftTerm symbols"
fi

# The app targets' own sources and objects reference no Virtualization.framework symbol.
if grep -rEq '^[[:space:]]*(@[A-Za-z]+[[:space:]]+)*import[[:space:]]+Virtualization' App/Sources; then
    fail "an app target imports Virtualization"
fi
if grep -rEq '\bVZ[A-Z][A-Za-z]*' App/Sources; then
    fail "an app target names a VZ type"
fi
objects=$(find App/.build -type f -name '*.o' -path '*/Objects-normal/*' \
    \( -path '*/MacusAppCore-*.build/*' -o -path '*/MacusApp-*.build/*' -o -path '*/MacusUI-*.build/*' \))
[ -n "$objects" ] || fail "no App object files found; run swift build in App/ first"
for object in $objects; do
    if nm -u "$object" | grep -Eq 'OBJC_CLASS_\$_VZ|14Virtualization'; then
        fail "$object references Virtualization.framework"
    fi
done
echo "check-app-boundary: macus links no UI framework; app targets reference no VZ symbol ($(echo "$objects" | wc -l | tr -d ' ') objects)"
