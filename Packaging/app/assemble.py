"""Assemble an ad-hoc development Macus.app without activating any services."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PIN = Path(__file__).with_name("desktop.json")
TARGET = "aarch64-apple-darwin"
# Everything the pinned desktop manifest lists. Change this list, the pin and the licenses together.
RESOURCES = {
    *("icons/" + name + ".svg" for name in (
        "activity", "arrow-left", "boxes", "check", "circle", "circle-check", "circle-x",
        "clock-alert", "close", "copy", "globe", "info", "laptop", "layout-dashboard", "loader",
        "monitor", "refresh-cw", "rotate-ccw-clock", "triangle-alert",
    )),
    *("fonts/" + name + ".ttf" for name in (
        "HostGrotesk-Regular", "HostGrotesk-Medium", "HostGrotesk-SemiBold", "JetBrainsMono-Regular",
    )),
    "upmaru.json",
    "mark.svg",
}
# The archive carries only the executable, so Macus ships the texts its fonts, icons and
# terminal engine require.
LICENSE_DIR = Path(__file__).with_name("licenses")
LICENSES = {
    "Alacritty-LICENSE.txt": "8884289e3969c089cd556c53fa1d3f51d86b29e52a8c1d660a55ce8292986910",
    "HostGrotesk-OFL.txt": "386b93abff8765eeae26a8e4cf58421e724e15cd5317cec8101df84e4693687e",
    "JetBrainsMono-OFL.txt": "30f0c136e3c88e422d0791acd97238870f9054a9729bc34cf2ff0d4ed8cac4ad",
    "Lucide-LICENSE.txt": "b495047bd93a9b06913511076f504daba17d5bbeb3e0650f3bb53a4220329c57",
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verify_desktop(archive, manifest, pin):
    # Check both downloads against Macus-owned pins before parsing or extracting.
    require(digest(archive) == pin["sha256"], "desktop archive digest mismatch")
    require(digest(manifest) == pin["manifest_sha256"], "desktop manifest digest mismatch")
    info = json.loads(manifest)
    require(type(info["schema"]) is int and info["schema"] == 1, "unsupported desktop manifest")
    for field in ("revision", "version", "target", "sha256"):
        require(info[field] == pin[field], f"desktop {field} mismatch")
    require(re.fullmatch("[0-9a-f]{40}", info["revision"]), "invalid desktop revision")
    require(info["target"] == TARGET, "expected an Apple Silicon desktop")
    # What the pinned desktop declares, not the app minimum below. Change it with the pin.
    require(info["minimum_platform"] == "macOS 26.0", "unsupported desktop minimum OS")
    require(info["protocols"] == {"macus-live": {"min": 1, "max": 1}}
            and all(type(v) is int for v in info["protocols"]["macus-live"].values())
            and pin["protocol"] == "macus-live-v1", "incompatible gateway protocol")

    # Never extract paths from an archive. Consume only the expected regular file.
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as package:
        entries = package.getmembers()
        require(len(entries) == 1, "unexpected desktop inventory")
        entry = entries[0]
        require(entry.name == "opsmaru-desktop" and entry.type == tarfile.REGTYPE
                and entry.mode == 0o755 and entry.size == info["executable_size"],
                "invalid desktop executable")
        binary = package.extractfile(entry).read()
    require(binary[:8] == bytes.fromhex("cffaedfe 0c000001")
            and binary[12:16] == bytes.fromhex("02000000"), "not an arm64 Mach-O executable")
    resources = info["resources"]
    require(isinstance(resources, dict), "invalid desktop resources")
    differences = [label + " " + ", ".join(sorted(names)) for label, names in (
        ("missing", RESOURCES - set(resources)), ("unexpected", set(resources) - RESOURCES)) if names]
    require(not differences, "desktop resources do not match this Macus revision: " + "; ".join(differences))
    for name, resource in resources.items():
        start, size = resource["offset"], resource["size"]
        require(type(start) is int and type(size) is int
                and 0 <= start < start + size <= len(binary) and name.encode() in binary
                and digest(binary[start:start + size]) == resource["sha256"],
                f"invalid embedded resource {name}")
    return binary


def read_licenses(directory):
    texts = {}
    for name, expected in LICENSES.items():
        path = directory / name
        require(path.is_file(), f"missing license {name}")
        texts[name] = path.read_bytes()
        require(digest(texts[name]) == expected, f"altered license {name}")
    return texts


def check_pair(release, pin, revision):
    require(release["version"] == pin["helper_version"], "incompatible helper version")
    require(release["revision"] == revision, "runtime revision mismatch")
    require(release["schema_version"] == 1 and release["erts"]["target"] == TARGET,
            "incompatible server release")


def verify_signatures(server):
    # Preserve the release's signed bytes, including NIFs with recorded checksums.
    for path in server.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"unexpected server symlink: {path.name}")
        if path.is_file():
            with path.open("rb") as stream:
                magic = stream.read(4)
            if magic in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
                subprocess.run(["codesign", "--verify", "--strict", path], check=True)


def assemble(desktop, destination, cassette=None):
    require(destination.is_absolute() and destination.name == "Macus.app",
            "choose an absolute path ending in Macus.app")
    require(not os.path.lexists(destination), "destination already exists, choose a new directory")
    pin = json.loads(PIN.read_bytes())
    stem = f"opsmaru-desktop-{pin['version']}-{TARGET}"
    binary = verify_desktop((desktop / (stem + ".tar")).read_bytes(),
                            (desktop / (stem + ".json")).read_bytes(), pin)
    licenses = read_licenses(LICENSE_DIR)
    # install-local.sh takes the helper and server version from this same field.
    version = re.search(r'^ *version: "([^"]+)",$', (ROOT / "server/mix.exs").read_text(), re.M)
    require(version and version[1] == pin["helper_version"], "incompatible helper version")
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    require(not subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT),
            "assemble from a clean Macus checkout")
    with tempfile.TemporaryDirectory(dir=destination.parent) as work:
        stage = Path(work)
        prefix = stage / "prefix"
        command = ["sh", "Packaging/install-local.sh", "--prefix", prefix]
        if cassette:
            command.extend(["--cassette", cassette.absolute()])
        # The existing installer validates cassette provenance, helper entitlement,
        # embedded identity, ERTS and release pins in this private prefix.
        subprocess.run(command, cwd=ROOT, check=True)
        server = prefix / "libexec/macus"
        release = json.loads((server / "macus-build.json").read_bytes())
        check_pair(release, pin, revision)
        verify_signatures(server)

        bundle = stage / "Macus.app"
        contents = bundle / "Contents"
        for name in ("MacOS", "Helpers", "Resources"):
            (contents / name).mkdir(parents=True)
        executable = contents / "MacOS/Macus"
        executable.write_bytes(binary)
        executable.chmod(0o755)
        (prefix / "bin/macus").rename(contents / "Helpers/macus")
        # A release with versioned library directories cannot seal under Helpers.
        server.rename(contents / "Resources/macus-server")
        (contents / "Resources/licenses").mkdir()
        for name, text in licenses.items():
            (contents / "Resources/licenses" / name).write_bytes(text)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.upmaru.macus.app", "CFBundleName": "Macus",
            "CFBundleExecutable": "Macus", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": release["version"], "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "26.0", "NSHighResolutionCapable": True,
        }))
        receipt = {"desktop": pin, "macus": {"version": release["version"], "revision": revision}}
        (contents / "Resources/pair.json").write_text(json.dumps(receipt, indent=2) + "\n")
        subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
        require(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip() == revision
                and not subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=no"], cwd=ROOT),
                "Macus checkout changed during assembly")
        require(not os.path.lexists(destination), "destination appeared during assembly")
        bundle.rename(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--desktop", type=Path, required=True, help="directory with the pinned tar and JSON")
    parser.add_argument("--output", type=Path, required=True, help="new absolute .../Macus.app path")
    parser.add_argument("--cassette", type=Path, help="local attested installer cassette")
    args = parser.parse_args()
    try:
        assemble(args.desktop, args.output, args.cassette)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError, tarfile.TarError) as error:
        parser.error(str(error))
    print(f"Development bundle verified at {args.output}")
