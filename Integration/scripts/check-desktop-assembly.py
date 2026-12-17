"""Exercise a locally built Macus development pair without registering services."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def verify(app, work):
    contents = app / "Contents"
    helper = contents / "Helpers/macus"
    server = contents / "Resources/macus-server"
    receipt = contents / "Resources/pair.json"
    pair = json.loads(receipt.read_bytes())
    pin = json.loads((ROOT / "Packaging/app/desktop.json").read_bytes())
    check(pair["desktop"] == pin, "unexpected desktop pin")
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
    capabilities = subprocess.check_output([helper, "capabilities", "--json"], env=env)
    check(b"apple-vz" in capabilities, "unexpected helper capabilities")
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
