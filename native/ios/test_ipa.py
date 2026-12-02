"""Regression tests for local IPA packaging and verification."""

from datetime import datetime, timedelta, timezone
from pathlib import Path
import os
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from build import extract_ipa_app, check_provisioning, verify_app


class UnsignedPackageTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / "Runner.app"
        self.ipa = self.root / "Tevelum.ipa"
        self.files = {
            "Info.plist": plistlib.dumps({
                "CFBundleIdentifier": "app.tevelum.tevelum",
                "CFBundleExecutable": "Runner",
                "CFBundleSupportedPlatforms": ["iPhoneOS"],
                "UIDeviceFamily": [1, 2],
                **{key: {"CFBundlePrimaryIcon": {
                    "CFBundleIconName": "AppIcon",
                    "CFBundleIconFiles": [name],
                }} for key, name in (
                    ("CFBundleIcons", "AppIcon60x60"),
                    ("CFBundleIcons~ipad", "AppIcon76x76"),
                )},
            }),
            "Runner": b"runner with native libraries linked in",
            "Assets.car": b"asset catalog",
            "AppIcon60x60@2x.png": b"iphone icon",
            "AppIcon76x76@2x~ipad.png": b"ipad icon",
            "Frameworks/App.framework/App": b"AOT code",
            "Frameworks/Flutter.framework/Flutter": b"Flutter engine",
            "Frameworks/App.framework/flutter_assets/AssetManifest.bin": b"assets",
        }
        for name, data in self.files.items():
            path = self.app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            if name.endswith(("Runner", "/App", "/Flutter")):
                path.chmod(0o755)

    def package(self, output=None):
        return subprocess.run([
            sys.executable, str(Path(__file__).with_name("build.py")),
            "--package-unsigned-ipa", str(self.app), "--ipa-output", str(output or self.ipa),
        ], capture_output=True, text=True)

    def test_packages_the_complete_app_under_payload(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.ipa) as archive:
            files = {entry.filename: archive.read(entry) for entry in archive.infolist()
                     if not entry.is_dir()}
            self.assertEqual(files, {"Payload/Runner.app/" + name: data
                                     for name, data in self.files.items()})
        bundle = extract_ipa_app(self.ipa, self.root / "unpacked")
        self.assertEqual((bundle / "Runner").stat().st_mode & 0o777, 0o755)
        self.assertEqual((bundle / "Frameworks/App.framework/App").stat().st_mode & 0o777, 0o755)

    def test_changes_in_source_timestamps_do_not_change_ipa_bytes(self):
        first = self.package()
        self.assertEqual(first.returncode, 0, first.stderr)
        for path in self.app.rglob("*"):
            os.utime(path, (1700000000, 1700000000))
        second_path = self.root / "second.ipa"
        second = self.package(second_path)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(self.ipa.read_bytes(), second_path.read_bytes())

    def test_rejects_embedded_provisioning_and_signature_resources(self):
        for name in ("embedded.mobileprovision", "Frameworks/App.framework/_CodeSignature/CodeResources"):
            with self.subTest(name=name):
                path = self.app / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"private signing resource")
                result = self.package()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("signing material", result.stderr)
                self.assertFalse(self.ipa.exists())
                path.unlink()
                if path.parent.name == "_CodeSignature":
                    path.parent.rmdir()

    def test_rejects_symlinks(self):
        (self.app / "linked").symlink_to(self.root / "outside")
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unsafe IPA entry", result.stderr)
        self.assertFalse(self.ipa.exists())

    def test_rejects_output_inside_the_app(self):
        output = self.app / "Tevelum.ipa"
        result = self.package(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside Runner.app", result.stderr)
        self.assertFalse(output.exists())

    def test_rejects_simulator_metadata(self):
        info = plistlib.loads(self.files["Info.plist"])
        info["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
        (self.app / "Info.plist").write_bytes(plistlib.dumps(info))
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("physical iPhone and iPad", result.stderr)
        self.assertFalse(self.ipa.exists())

    def test_rejects_missing_flutter_assets(self):
        (self.app / "Frameworks/App.framework/flutter_assets/AssetManifest.bin").unlink()
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing the Flutter asset manifest", result.stderr)
        self.assertFalse(self.ipa.exists())

    def test_checks_bundled_frameworks_and_their_dependencies(self):
        flutter = "@rpath/Flutter.framework/Flutter"

        def capture(*args):
            if args[-1] == "--show-sdk-path":
                return str(self.root / "sdk")
            if "-archs" in args:
                return "arm64"
            if "-show-build" in args:
                return "      platform IOS\n         minos 13.0"
            if "-L" in args:
                return f"{args[-1]}:\n\t{dependency} (compatibility version 1.0.0)"
            self.fail(f"Unexpected command: {args}")

        with patch("build.check_symbols"), patch("build.capture", side_effect=capture):
            dependency = flutter
            verify_app(self.app)
            dependency = "@rpath/Missing.framework/Missing"
            with self.assertRaisesRegex(ValueError, "unbundled dependency"):
                verify_app(self.app)
            (self.app / "AppIcon60x60@2x.png").unlink()
            with self.assertRaisesRegex(ValueError, "Missing compiled AppIcon"):
                verify_app(self.app)


class ArchiveTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.ipa = self.root / "Tevelum.ipa"
        self.output = self.root / "unpacked"

    def write_ipa(self, *entries):
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr("Payload/Runner.app/Info.plist", plistlib.dumps({
                "CFBundleIdentifier": "com.example.tevelum",
                "CFBundleExecutable": "Runner",
                "UIDeviceFamily": [1, 2],
            }))
            archive.writestr("Payload/Runner.app/Runner", b"binary")
            archive.writestr("Payload/Runner.app/embedded.mobileprovision", b"profile")
            archive.writestr("SwiftSupport/iphoneos/libswiftCore.dylib", b"support")
            for entry, content in entries:
                archive.writestr(entry, content)

    def test_extracts_only_the_app_bundle(self):
        self.write_ipa()
        bundle = extract_ipa_app(self.ipa, self.output)
        self.assertEqual((bundle / "Runner").read_bytes(), b"binary")
        self.assertFalse((self.output / "SwiftSupport").exists())

    def test_rejects_traversal_before_writing_files(self):
        self.write_ipa(("Payload/Runner.app/../../outside", b"content"))
        with self.assertRaisesRegex(ValueError, "Unsafe IPA entry"):
            extract_ipa_app(self.ipa, self.output)
        self.assertFalse(self.output.exists())

    def test_rejects_case_collisions(self):
        self.write_ipa(("Payload/Runner.app/runner", b"other"))
        with self.assertRaisesRegex(ValueError, "Conflicting IPA entries"):
            extract_ipa_app(self.ipa, self.output)

    def test_preserves_executable_permissions(self):
        runner = zipfile.ZipInfo("Payload/Runner.app/Frameworks/Example.framework/Example")
        runner.create_system = 3
        runner.external_attr = (stat.S_IFREG | 0o755) << 16
        self.write_ipa((runner, b"framework"))
        bundle = extract_ipa_app(self.ipa, self.output)
        self.assertEqual((bundle / "Frameworks/Example.framework/Example").stat().st_mode & 0o777, 0o755)

    def test_rejects_symlinks(self):
        link = zipfile.ZipInfo("Payload/Runner.app/link")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        self.write_ipa((link, b"/tmp/target"))
        with self.assertRaisesRegex(ValueError, "Unsafe IPA entry"):
            extract_ipa_app(self.ipa, self.output)

    def test_rejects_multiple_app_bundles(self):
        self.write_ipa(("Payload/Other.app/Info.plist", b"other"))
        with self.assertRaisesRegex(ValueError, "exactly one app"):
            extract_ipa_app(self.ipa, self.output)


class ProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.bundle_id = "com.example.tevelum"
        self.entitlements = {
            "application-identifier": "APPSEED.com.example.tevelum",
            "com.apple.developer.team-identifier": "EXAMPLETEAM",
        }
        self.now = datetime(2026, 11, 28, tzinfo=timezone.utc)
        self.profile = {
            "ApplicationIdentifierPrefix": ["APPSEED"],
            "DeveloperCertificates": [b"dev-certificate"],
            "Entitlements": {"application-identifier": "APPSEED.com.example.*"},
            "TeamIdentifier": ["EXAMPLETEAM"],
            "ExpirationDate": self.now.replace(tzinfo=None) + timedelta(days=1),
            "ProvisionedDevices": ["PHONE", "TABLET"],
        }

    def check(self, devices=("phone", "tablet")):
        return check_provisioning(
            self.bundle_id, self.profile, self.entitlements, b"dev-certificate",
            devices, self.now,
        )

    def test_accepts_both_devices_and_app_scope(self):
        self.check()

    def test_rejects_missing_device(self):
        self.profile["ProvisionedDevices"] = ["PHONE"]
        with self.assertRaisesRegex(ValueError, "requested devices"):
            self.check()

    def test_rejects_repeated_device(self):
        with self.assertRaisesRegex(ValueError, "distinct"):
            self.check(("phone", "PHONE"))

    def test_rejects_expired_profile(self):
        self.profile["ExpirationDate"] = self.now.replace(tzinfo=None)
        with self.assertRaisesRegex(ValueError, "expired"):
            self.check()

    def test_rejects_other_bundle_identifier(self):
        self.entitlements["application-identifier"] = "APPSEED.com.example.other"
        with self.assertRaisesRegex(ValueError, "app identifier"):
            self.check()

    def test_rejects_profile_scoped_to_another_app(self):
        self.profile["Entitlements"]["application-identifier"] = "APPSEED.com.other.*"
        with self.assertRaisesRegex(ValueError, "does not allow"):
            self.check()

    def test_rejects_wrong_team(self):
        self.entitlements["com.apple.developer.team-identifier"] = "OTHERTEAM"
        with self.assertRaisesRegex(ValueError, "team identifiers"):
            self.check()

    def test_rejects_another_signing_certificate(self):
        self.profile["DeveloperCertificates"] = [b"other-certificate"]
        with self.assertRaisesRegex(ValueError, "signing certificate"):
            self.check()

    def test_rejects_claims_encoded_as_scalars(self):
        for field, malformed, error in (
            ("DeveloperCertificates", b"prefix-dev-certificate", "signing certificate"),
            ("TeamIdentifier", "EXAMPLETEAM", "team identifiers"),
            ("ApplicationIdentifierPrefix", "APPSEED", "app identifier"),
        ):
            with self.subTest(field=field):
                original = self.profile[field]
                self.profile[field] = malformed
                with self.assertRaisesRegex(ValueError, error):
                    self.check()
                self.profile[field] = original


if __name__ == "__main__":
    unittest.main()
