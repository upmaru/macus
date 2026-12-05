#!/bin/sh
set -eu
umask 077

boot=${TAMA_BOOT_ROOT:-}
expected=$boot/etc/macus-appliance-expected
record=$boot/etc/macus-appliance-image

mismatch() {
    echo 'MACUS_OBSERVATION v1 stage=failed code=image_mismatch' >&2
    printf 'TAMA_APPLIANCE_IMAGE_MISMATCH: %s\n' "$1" >&2
    exit 1
}

echo 'MACUS_OBSERVATION v1 stage=image'
format=$(sed -n '1p' "$expected" 2>/dev/null || true)
# The host renders the exact supported format from pinned metadata.
case $format in format=1 | format=2) ;; *) mismatch 'image record differs from the seed' ;; esac
cmp -s "$expected" "$record" || mismatch 'image record differs from the seed'
kernel=$(sed -n 's/^kernel_release=//p' "$expected")
[ -n "$kernel" ] && [ "$(uname -r)" = "$kernel" ] &&
    printf '%s\n' "$kernel" | cmp -s - "$boot/etc/tama-zfs-qualified-kernel" ||
    mismatch 'booted kernel or qualified-kernel record differs from the seed'

if [ "$format" = format=2 ]; then
    # exOS: every root shares ZFS host ID 0, which ZFS treats as no host ID, so a pool a root
    # left imported after a forced stop imports on another root (Alpine included) without force.
    # NixOS writes /etc/hostid at activation; accept it only as four zero bytes.
    if [ -e "$boot/etc/hostid" ] || [ -L "$boot/etc/hostid" ]; then
        [ "$(od -An -tx1 "$boot/etc/hostid" 2>/dev/null | tr -d ' \n')" = 00000000 ] ||
            mismatch 'root carries a nonzero ZFS host identity (/etc/hostid)'
    fi
    # Store paths are addressed by the hash of their inputs, so the booted system path
    # names the whole closure the record's digest covers.
    system=$(sed -n 's/^system_path=//p' "$expected")
    [ -n "$system" ] && [ "$(readlink "$boot/run/current-system" 2>/dev/null)" = "$system" ] ||
        mismatch 'booted system differs from the seed'
    echo 'MACUS_OBSERVATION v1 stage=image state=verified'
    exit 0
fi

# Every qualified root shares one ZFS host identity (none), so a pool a root left imported
# after a forced stop imports on another root without force.
[ ! -e "$boot/etc/hostid" ] && [ ! -L "$boot/etc/hostid" ] ||
    mismatch 'root carries its own ZFS host identity (/etc/hostid)'

manifest=$(mktemp "$boot/run/macus-manifest.XXXXXX") || mismatch 'cannot stage installed manifest'
trap 'rm -f "$manifest"' EXIT
apk info -v > "$manifest" && [ -s "$manifest" ] || mismatch 'cannot read installed packages'
actual=$(LC_ALL=C sort "$manifest" | sha256sum) || mismatch 'cannot hash installed manifest'
expected_digest=$(sed -n 's/^manifest_sha256=//p' "$expected")
[ "${actual%% *}" = "$expected_digest" ] || mismatch 'installed manifest digest differs from the seed'
echo 'MACUS_OBSERVATION v1 stage=image state=verified'
