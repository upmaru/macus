#!/bin/sh
# Lists of agent projects that Macus signed, against exOS's own check of them.
# Opt-in: check.sh does not run it.
#
#   sh Integration/scripts/check-exos-access-list.sh EXOS_CHECKOUT
#
# EXOS_CHECKOUT is a source checkout of upmaru/exos in which the dependencies of
# providers/exos-incus-access are already fetched. That project is compiled there
# with MIX_ENV=test, into its ignored _build directory. Nothing is downloaded, no
# image, VM or Incus is used, and the keys are made for the test.
set -eu

exos="$(cd "${1:?usage: check-exos-access-list.sh EXOS_CHECKOUT}" && pwd)"
cd "$(dirname "$0")/../.."
root="$PWD"
program="$exos/providers/exos-incus-access"

if [ ! -e "$program/lib/exos/incus_access/access_list.ex" ]; then
    echo "check-exos-access-list: no checkout of upmaru/exos with this program: $exos" >&2
    exit 1
fi

# The BEAMs of exOS run on the Elixir and OTP of this repository.
pins() { grep -E '^(elixir|erlang) = ' "$1/mise.toml" | sort; }
if [ "$(pins "$root")" != "$(pins "$exos")" ]; then
    echo "check-exos-access-list: Macus and exOS pin different versions of Elixir or OTP" >&2
    exit 1
fi

# Mix must not fetch anything that is missing.
export HEX_OFFLINE=1 MIX_ENV=test
echo "check-exos-access-list: Macus $(git rev-parse HEAD), exOS $(git -C "$exos" rev-parse HEAD)"
for changed in "$root" "$exos"; do
    if [ -n "$(git -C "$changed" status --porcelain)" ]; then
        echo "check-exos-access-list: uncommitted changes in $changed"
    fi
done

mise exec -- sh -c 'cd "$1" && mix compile --warnings-as-errors' sh "$program"
cd server
EXOS_ACCESS_SOURCE="$exos" mise exec -- mix test test/macus/incus/access/list_real_exos_test.exs
