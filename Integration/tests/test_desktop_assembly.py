"""Offline checks for the optional development bundle. No downloads or signing."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from Packaging.app import assemble as app

spec = importlib.util.spec_from_file_location(
    "check_desktop_assembly", app.ROOT / "Integration/scripts/check-desktop-assembly.py")
checks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checks)


class DesktopAssembly(unittest.TestCase):
    def setUp(self):
        self.pin = json.loads(app.PIN.read_bytes())
        self.binary = bytes.fromhex("cffaedfe 0c000001 00000000 02000000") + b"<svg/>"
        self.binary += b" ".join(name.encode() for name in sorted(app.ICONS))
        self.info = {
            "schema": 1, "revision": self.pin["revision"], "version": self.pin["version"],
            "target": app.TARGET, "minimum_platform": "macOS 15.0",
            "protocols": {"macus-live": {"min": 1, "max": 1}},
            "executable_size": len(self.binary),
            "resources": {name: {"offset": 16, "size": 6, "sha256": app.digest(b"<svg/>")}
                          for name in app.ICONS},
        }
        self.release = {"version": "0.1.0", "revision": "b" * 40, "schema_version": 1,
                        "erts": {"target": app.TARGET}}

    def fixture(self, name="opsmaru-desktop"):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w") as archive:
            entry = tarfile.TarInfo(name)
            entry.mode = 0o755
            entry.size = len(self.binary)
            archive.addfile(entry, io.BytesIO(self.binary))
        package = buf.getvalue()
        self.info["sha256"] = hashlib.sha256(package).hexdigest()
        manifest = json.dumps(self.info).encode()
        pin = dict(self.pin, sha256=self.info["sha256"], manifest_sha256=app.digest(manifest))
        return package, manifest, pin

    def test_product_contracts(self):
        archive, manifest, pin = self.fixture()
        self.assertEqual(app.verify_desktop(archive, manifest, pin), self.binary)
        app.check_pair(self.release, pin, self.release["revision"])
        with self.assertRaisesRegex(ValueError, "archive digest"):
            app.verify_desktop(archive + b"!", manifest, pin)
        with self.assertRaisesRegex(ValueError, "manifest digest"):
            app.verify_desktop(archive, manifest + b"!", pin)
        for key, value in [("revision", "c" * 40), ("version", "0.2.0"), ("target", "x86_64")]:
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                app.verify_desktop(archive, manifest, {**pin, key: value})
        with self.assertRaisesRegex(ValueError, "helper"):
            app.check_pair(dict(self.release, version="0.2.0"), pin, self.release["revision"])
        with self.assertRaisesRegex(ValueError, "revision"):
            app.check_pair(self.release, pin, "a" * 40)

    def test_requires_overview_icons(self):
        for name in ("chevron-right", "refresh-cw", "square-terminal"):
            key = f"icons/{name}.svg"
            with self.subTest(icon=name):
                resource = self.info["resources"].pop(key)
                with self.assertRaisesRegex(ValueError, "assets"):
                    app.verify_desktop(*self.fixture())
                self.info["resources"][key] = resource

    @patch.object(subprocess, "run")
    def test_requires_consistent_diagnostic_and_no_extra_output(self, run):
        desktop = Path("Macus.app/Contents/MacOS/Macus")
        for status, code in [("compatible", 0), ("unsupported_host", 1), ("refused", 1)]:
            reply = json.dumps({"status": status}, separators=(",", ":")).encode() + b"\n"
            for exit_code, out, err in [(code, reply, b""), (1 - code, reply, b""),
                                        (code, reply * 2, b""), (code, reply, b"canary"),
                                        (code, b'{"status":"incompatible"}\n', b"")]:
                with self.subTest(status=status, exit_code=exit_code, stdout=out, stderr=err):
                    run.return_value = subprocess.CompletedProcess([], exit_code, out, err)
                    if (exit_code, out, err) == (code, reply, b""):
                        checks.check_diagnostic(desktop, Path("."), {}, status, code)
                    else:
                        with self.assertRaisesRegex(SystemExit, "unexpected desktop helper result"):
                            checks.check_diagnostic(desktop, Path("."), {}, status, code)
                    self.assertEqual(run.call_args.args[0], [desktop, "--check-macus-helper"])

    def test_reject_even_with_matching_digests(self):
        for key, value, reason in [
            ("minimum_platform", "macOS 16.0", "minimum OS"),
            ("protocols", {"macus-live": {"min": 2, "max": 2}}, "gateway"),
            ("resources", {}, "assets"),
        ]:
            previous = self.info[key]
            self.info[key] = value
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, reason):
                app.verify_desktop(*self.fixture())
            self.info[key] = previous
        with self.assertRaisesRegex(ValueError, "executable"):
            app.verify_desktop(*self.fixture("../other"))
        self.binary = self.binary.replace(b"<svg/>", b"broken")
        with self.assertRaisesRegex(ValueError, "asset"):
            app.verify_desktop(*self.fixture())
        self.binary = b"X" + self.binary[1:]
        with self.assertRaisesRegex(ValueError, "arm64"):
            app.verify_desktop(*self.fixture())

    @patch.object(subprocess, "run")
    def test_pin_must_explicitly_support_the_diagnostic(self, run):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            receipt = root / "Contents/Resources/pair.json"
            receipt.parent.mkdir(parents=True)
            legacy = {k: v for k, v in self.pin.items() if k != "helper_diagnostic"}
            receipt.write_text(json.dumps({"desktop": legacy}))
            pin = root / "Packaging/app/desktop.json"
            pin.parent.mkdir(parents=True)
            pin.write_text(json.dumps(legacy))
            with patch.object(checks, "ROOT", root), self.assertRaisesRegex(SystemExit, "diagnostic"):
                checks.verify(root, root)
            run.assert_not_called()

    @patch.object(app.subprocess, "run")
    def test_corruption_stops_before_build_and_keeps_installed_pair(self, run):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            old = root / "Macus.app"
            old.mkdir()
            (old / "pair").write_bytes(b"original")
            stem = f"opsmaru-desktop-{self.pin['version']}-{app.TARGET}"
            (root / (stem + ".tar")).write_bytes(b"corrupt")
            (root / (stem + ".json")).write_bytes(b"{}")
            other = root / "next/Macus.app"
            with self.assertRaisesRegex(ValueError, "archive digest"):
                app.assemble(root, other)
            with self.assertRaisesRegex(ValueError, "already exists"):
                app.assemble(root, old)
            self.assertFalse(other.exists())
            self.assertEqual((old / "pair").read_bytes(), b"original")
            run.assert_not_called()
