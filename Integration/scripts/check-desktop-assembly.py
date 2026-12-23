"""Exercise a locally built Macus development pair without registering services."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from Packaging.app import assemble


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def check_diagnostic(desktop, work, env, status, code):
    result = subprocess.run([desktop, "--check-macus-helper"], cwd=work, env=env,
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
    expected = f'{{"status":"{status}"}}\n'.encode()
    check((result.returncode, result.stdout, result.stderr) == (code, expected, b""),
          f"unexpected desktop helper result, expected {status}")


def check_helper(contents, work, env):
    helper = contents / "Helpers/macus"
    desktop = contents / "MacOS/Macus"
    capabilities = subprocess.check_output([helper, "capabilities", "--json"], cwd=work,
                                           env=env, stdin=subprocess.DEVNULL, timeout=20)
    host = json.loads(capabilities)
    check(host.get("platform") == "darwin" and host.get("architecture") == "arm64"
          and host.get("virtualization") == "apple-vz" and type(host.get("supported")) is bool,
          "unexpected helper capabilities")
    status, code = ("compatible", 0) if host["supported"] else ("unsupported_host", 1)
    check_diagnostic(desktop, work, env, status, code)

    # Keep the signed pair intact. Run its desktop in a second layout where
    # the genuine helper is on PATH but is outside the enclosing bundle.
    other = work / "Other Macus.app/Contents"
    copy = other / "MacOS/Macus"
    copy.parent.mkdir(parents=True)
    shutil.copy2(desktop, copy)
    (other / "Helpers").mkdir()
    redirected = dict(env, PATH=str(helper.parent) + os.pathsep + env["PATH"])
    check_diagnostic(copy, work, redirected, "refused", 1)
    (other / "Helpers/macus").symlink_to(helper)
    check_diagnostic(copy, work, redirected, "refused", 1)
    print("Desktop helper check", status, "with missing and redirected helpers refused")


def check_licenses(contents):
    try:
        assemble.read_licenses(contents / "Resources/licenses")
    except ValueError as error:
        raise SystemExit(f"{error} in the app") from error


def verify(app, work):
    contents = app / "Contents"
    helper = contents / "Helpers/macus"
    server = contents / "Resources/macus-server"
    receipt = contents / "Resources/pair.json"
    pair = json.loads(receipt.read_bytes())
    pin = json.loads((ROOT / "Packaging/app/desktop.json").read_bytes())
    check(pair["desktop"] == pin, "unexpected desktop pin")
    # Older desktops can ignore unknown options and open a normal window.
    # Require explicit support in the reviewed pin before launching the app.
    check(pin.get("helper_diagnostic") == "--check-macus-helper",
          "desktop pin does not declare the helper diagnostic")
    check_licenses(contents)
    release = json.loads((server / "macus-build.json").read_bytes())
    identity = work / "embedded.plist"
    subprocess.run(["segedit", helper, "-extract", "__TEXT", "__info_plist", identity], check=True)
    info = plistlib.loads(identity.read_bytes())
    check(info["MacusSourceRevision"] == release["revision"] == pair["macus"]["revision"],
          "mismatched Macus revisions")
    check(info["MacusVersion"] == release["version"] == pair["macus"]["version"] == pin["helper_version"],
          "mismatched Macus versions")
    seal = ["codesign", "--verify", "--deep", "--strict", app]
    subprocess.run(seal, check=True)
    env = {"HOME": str(work), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    check_helper(contents, work, env)
    subprocess.run([server / "bin/macus", "eval", "IO.puts(:erlang.system_info(:otp_release))"],
                   cwd=work, env=env, check=True)

    # Check the sealed resources and main executable across a rejected upgrade.
    def fingerprint():
        return [hashlib.sha256((contents / path).read_bytes()).digest()
                for path in ("_CodeSignature/CodeResources", "MacOS/Macus")]

    before = fingerprint()
    stem = f"opsmaru-desktop-{pin['version']}-{pin['target']}"
    (work / (stem + ".tar")).write_bytes(b"corrupt")
    (work / (stem + ".json")).write_bytes(b"{}")
    next_app = work / "Macus.app"
    attempt = subprocess.run([sys.executable, ROOT / "Packaging/app/assemble.py",
                              "--desktop", work, "--output", next_app], capture_output=True)
    check(attempt.returncode and b"archive digest mismatch" in attempt.stderr,
          "unexpected result for corrupted candidate")
    check(not os.path.lexists(next_app), "failed candidate left an app")
    check(before == fingerprint(), "prior pair changed")
    subprocess.run(seal, check=True)
    print("Verified desktop", pin["revision"], "with Macus", release["revision"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="trusted development bundle built locally")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temp:
        verify(args.app.resolve(), Path(temp))
