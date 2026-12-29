import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("check_catalog", ROOT / "Integration/scripts/check-catalog.py")
CATALOG = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CATALOG)
LTS = ROOT / "Integration/catalog/exos-26.05-lts-2.json"


class CatalogTests(unittest.TestCase):
    def test_shipped_lts_matches_swift(self):
        entry = CATALOG.load_catalog([LTS])
        self.assertEqual(entry["channel"], "lts")
        self.assertEqual(entry["image_format"], 2)
        self.assertEqual(CATALOG.SWIFT.read_text().split(CATALOG.MARKER)[1], CATALOG.render(entry))

    def test_invalid_release_pins_are_rejected(self):
        entry = CATALOG.load_catalog([LTS])
        url = entry["archive_url"]
        invalid = [
            ("archive_url", url.replace("upmaru/", "another-owner/")),
            ("archive_url", url.replace(f'/{entry["id"]}/', "/wrong-tag/")),
            ("image_format", 1),
            ("image_format", True),
            ("raw_sha256", "0" * 64),
        ]
        for field, value in invalid:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                CATALOG.validate(dict(entry, **{field: value}))

    def test_invalid_exos_release_pins_are_rejected(self):
        entry = CATALOG.load_catalog([LTS])
        invalid = [
            ("nixos_release", "26.11"),
            ("channel", "stable"),
            ("system_path", "/nix/store/invalid/tama"),
            ("alpine_branch", "v3.24"),
            ("archive_sha256", "0" * 64),
            ("closure_sha256", "0" * 64),
            ("flake_lock_sha256", "0" * 64),
            ("inputs", dict(entry["inputs"], exos=dict(entry["inputs"]["exos"], owner="other"))),
            ("qualified_packages", dict(entry["qualified_packages"], incus="7.0.2-unstable-2026-02-30")),
            ("qualified_packages", dict(entry["qualified_packages"], zfs="2.4")),
        ]
        for field, value in invalid:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                CATALOG.validate(dict(entry, **{field: value}))

    def test_state_versions_reach_swift_and_are_optional(self):
        entry = CATALOG.load_catalog([LTS])
        self.assertNotIn("exos_state_versions", entry)
        self.assertNotIn("exosStateVersions", CATALOG.render(entry))
        entry["exos_state_versions"] = {"keys": 1, "exos-incus": 1_000, "exos": 2}
        CATALOG.validate(entry)
        self.assertTrue(CATALOG.render(entry).endswith(
            f'''      kernelRelease: "{entry["kernel_release"]}"),
    exosStateVersions: [
      "exos": 2,
      "exos-incus": 1_000,
      "keys": 1,
    ])
}}
'''))

    def test_malformed_state_versions_are_rejected(self):
        entry = CATALOG.load_catalog([LTS])
        good = {"exos": 1, "keys": 1}
        for versions in [
            None, {}, [], "exos=1", {"exos": 1}, {"keys": 1},
            *(dict(good, exos=version) for version in (0, -1, True, "1", 1.0, 10**9)),
            *(dict(good, **{name: 1}) for name in
              ("incus", "exos-seed", "exos-", "exos-Incus", "exos_incus", "exos-a\n", "exos-" + "a" * 27)),
        ]:
            with self.subTest(versions=versions), self.assertRaises(ValueError):
                CATALOG.validate(dict(entry, exos_state_versions=versions))

    def test_duplicate_channel_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "Duplicate catalog channel"):
            CATALOG.load_catalog([LTS, LTS])
