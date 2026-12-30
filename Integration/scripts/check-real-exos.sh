#!/bin/sh
# The activity topic of Macus against a real exOS core, after exOS removed
# journal entries that Macus had not read. Opt-in: check.sh does not run it.
#
#   sh Integration/scripts/check-real-exos.sh EXOS_CHECKOUT [MIX_TEST_ARGUMENT...]
#
# EXOS_CHECKOUT is a source checkout of upmaru/exos whose dependencies are
# already fetched, for core and for providers/exos-incus. Both are compiled
# there with MIX_ENV=test, into their ignored _build directories. Nothing is
# downloaded, no image or VM is used, and no real Incus: exOS's own scripted one
# answers. All state and sockets are in temporary directories. One case waits
# more than five minutes, so a run takes about seven.
set -eu

usage="usage: check-real-exos.sh EXOS_CHECKOUT [MIX_TEST_ARGUMENT...]"
exos="$(cd "${1:?$usage}" && pwd)"
shift
cd "$(dirname "$0")/../.."
root="$PWD"

for file in config/runtime.exs providers/exos-incus/mix.exs providers/exos-incus/test/support; do
    if [ ! -e "$exos/$file" ]; then
        echo "check-real-exos: $file is missing, so this is no checkout of upmaru/exos: $exos" >&2
        exit 1
    fi
done

# The BEAMs of exOS run on the Elixir and OTP of this repository.
pins() { grep -E '^(elixir|erlang) = ' "$1/mise.toml" | sort; }
if [ "$(pins "$root")" != "$(pins "$exos")" ]; then
    echo "check-real-exos: Macus and exOS pin different versions of Elixir or OTP" >&2
    exit 1
fi

# Mix must not fetch anything that is missing.
export HEX_OFFLINE=1 MIX_ENV=test
echo "check-real-exos: Macus $(git rev-parse HEAD), exOS $(git -C "$exos" rev-parse HEAD)"
for changed in "$root" "$exos"; do
    if [ -n "$(git -C "$changed" status --porcelain)" ]; then
        echo "check-real-exos: uncommitted changes in $changed"
    fi
done

for project in "$exos" "$exos/providers/exos-incus" "$root/server"; do
    (cd "$root" && mise exec -- sh -c 'cd "$1" && mix compile --warnings-as-errors' sh "$project")
done

cd server
EXOS_SOURCE="$exos" mise exec -- mix test --only real_exos \
    test/macus_web/activity_real_exos_test.exs "$@"
