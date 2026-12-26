"""Offline checks for the optional development bundle. No downloads or signing."""
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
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

# One of each kind the desktop embeds.
KINDS = ("icons/monitor.svg", "fonts/HostGrotesk-SemiBold.ttf", "upmaru.json", "mark.svg")
# The 11 icons listed by desktops before the Upmaru design.
OLD_INVENTORY = ["icons/" + name + ".svg" for name in (
    "check", "circle-check", "circle-x", "triangle-alert", "info", "layout-dashboard", "globe",
    "file-text", "chevron-right", "refresh-cw", "square-terminal")]


class DesktopAssembly(unittest.TestCase):
    def setUp(self):
        self.pin = json.loads(app.PIN.read_bytes())
        self.info = {
            "schema": 1, "revision": self.pin["revision"], "version": self.pin["version"],
            "target": app.TARGET, "minimum_platform": "macOS 26.0",
            "protocols": {"macus-live": {"min": 1, "max": 1}},
        }
        self.embed(app.RESOURCES)
        self.release = {"version": "0.1.0", "revision": "b" * 40, "schema_version": 1,
                        "erts": {"target": app.TARGET}}

    def embed(self, names):
        self.binary = bytes.fromhex("cffaedfe 0c000001 00000000 02000000")
        self.info["resources"] = {}
        for name in sorted(names):
            data = b"contents of " + name.encode()
            self.info["resources"][name] = {
                "offset": len(self.binary), "size": len(data), "sha256": app.digest(data)}
            self.binary += data
        self.info["executable_size"] = len(self.binary)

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

    def write_desktop(self, root):
        """Save a fixture archive, its manifest and a matching pin."""
        package, manifest, pin = self.fixture()
        stem = f"opsmaru-desktop-{pin['version']}-{app.TARGET}"
        (root / (stem + ".tar")).write_bytes(package)
        (root / (stem + ".json")).write_bytes(manifest)
        (root / "desktop.json").write_text(json.dumps(pin))
        return root / "desktop.json"

    def test_rejects_missing_damaged_or_unlisted_resources(self):
        for name in KINDS:
            with self.subTest(missing=name):
                self.embed(app.RESOURCES - {name})
                with self.assertRaisesRegex(ValueError, f"revision: missing {name}$"):
                    app.verify_desktop(*self.fixture())
            with self.subTest(damaged=name):
                self.embed(app.RESOURCES)
                offset = self.info["resources"][name]["offset"]
                self.binary = self.binary[:offset] + b"X" + self.binary[offset + 1:]
                with self.assertRaisesRegex(ValueError, f"invalid embedded resource {name}$"):
                    app.verify_desktop(*self.fixture())
            extra = name.replace(".", "-other.")
            with self.subTest(unlisted=extra):
                self.embed(app.RESOURCES | {extra})
                with self.assertRaisesRegex(ValueError, f"revision: unexpected {extra}$"):
                    app.verify_desktop(*self.fixture())

    def test_rejects_the_previous_inventory_and_names_each_difference(self):
        self.embed(OLD_INVENTORY)
        with self.assertRaises(ValueError) as refusal:
            app.verify_desktop(*self.fixture())
        self.assertEqual(
            str(refusal.exception),
            "desktop resources do not match this Macus revision: "
            "missing fonts/HostGrotesk-Medium.ttf, fonts/HostGrotesk-Regular.ttf, "
            "fonts/HostGrotesk-SemiBold.ttf, fonts/JetBrainsMono-Regular.ttf, icons/activity.svg, "
            "icons/arrow-left.svg, icons/boxes.svg, icons/circle.svg, icons/clock-alert.svg, "
            "icons/close.svg, icons/copy.svg, icons/laptop.svg, icons/loader.svg, "
            "icons/monitor.svg, icons/rotate-ccw-clock.svg, mark.svg, upmaru.json; "
            "unexpected icons/chevron-right.svg, icons/file-text.svg, icons/square-terminal.svg")

    def test_licenses_must_be_present_and_intact(self):
        self.assertEqual({path.name for path in app.LICENSE_DIR.glob("*.txt")}, set(app.LICENSES))
        with tempfile.TemporaryDirectory() as temp:
            contents = Path(temp)
            copies = contents / "Resources/licenses"
            shutil.copytree(app.LICENSE_DIR, copies)
            self.assertEqual(set(app.read_licenses(copies)), set(app.LICENSES))
            checks.check_licenses(contents)
            for name in app.LICENSES:
                original = (copies / name).read_bytes()
                for reason in ("altered", "missing"):
                    with self.subTest(name=name, reason=reason):
                        if reason == "altered":
                            (copies / name).write_bytes(original + b"\n")
                        else:
                            (copies / name).unlink()
                        with self.assertRaisesRegex(ValueError, f"{reason} license {name}"):
                            app.read_licenses(copies)
                        with self.assertRaisesRegex(SystemExit, f"{reason} license {name} in the app"):
                            checks.check_licenses(contents)
                (copies / name).write_bytes(original)

    @patch.object(app.subprocess, "run")
    def test_refused_resources_or_licenses_keep_the_previous_app(self, run):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            old = root / "previous/Macus.app"
            old.mkdir(parents=True)
            (old / "pair").write_bytes(b"original")
            other = root / "next/Macus.app"
            other.parent.mkdir()
            licenses = root / "licenses"
            shutil.copytree(app.LICENSE_DIR, licenses)

            def refused(reason):
                with patch.object(app, "PIN", self.write_desktop(root)), \
                        patch.object(app, "LICENSE_DIR", licenses), \
                        self.assertRaisesRegex(ValueError, reason):
                    app.assemble(root, other)
                self.assertEqual(list(other.parent.iterdir()), [])
                self.assertEqual((old / "pair").read_bytes(), b"original")
                run.assert_not_called()

            self.embed(OLD_INVENTORY)
            refused("missing fonts/.*unexpected icons/chevron-right.svg")
            self.embed(app.RESOURCES)
            (licenses / "HostGrotesk-OFL.txt").write_bytes(b"altered")
            refused("altered license HostGrotesk-OFL.txt")
            (licenses / "HostGrotesk-OFL.txt").unlink()
            refused("missing license HostGrotesk-OFL.txt")

    @patch.object(app.subprocess, "run")
    def test_licenses_are_in_the_bundle_before_it_is_signed(self, run):
        signed = []

        def tool(command, **_):
            """Stand in for git, the installer and codesign."""
            output = ""
            if command[:2] == ["git", "rev-parse"]:
                output = self.release["revision"] + "\n"
            elif command[0] == "sh":
                prefix = command[command.index("--prefix") + 1]
                (prefix / "bin").mkdir(parents=True)
                (prefix / "bin/macus").write_bytes(b"helper")
                (prefix / "libexec/macus").mkdir(parents=True)
                (prefix / "libexec/macus/macus-build.json").write_text(json.dumps(self.release))
            elif command[:2] == ["codesign", "--force"]:
                checks.check_licenses(command[-1] / "Contents")
                signed.append(command[-1])
            return subprocess.CompletedProcess(command, 0, output)

        run.side_effect = tool
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            built = root / "Macus.app"
            with patch.object(app, "PIN", self.write_desktop(root)):
                app.assemble(root, built)
            self.assertEqual(len(signed), 1)
            for name in app.LICENSES:
                self.assertEqual((built / "Contents/Resources/licenses" / name).read_bytes(),
                                 (app.LICENSE_DIR / name).read_bytes())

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
            ("minimum_platform", "macOS 15.0", "minimum OS"),
            ("protocols", {"macus-live": {"min": 2, "max": 2}}, "gateway"),
            ("resources", {}, "resources do not match"),
            ("resources", [], "invalid desktop resources"),
        ]:
            previous = self.info[key]
            self.info[key] = value
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, reason):
                app.verify_desktop(*self.fixture())
            self.info[key] = previous
        with self.assertRaisesRegex(ValueError, "executable"):
            app.verify_desktop(*self.fixture("../other"))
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
