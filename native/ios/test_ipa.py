"""Regression tests for the local IPA verifier."""

from datetime import datetime, timedelta, timezone
from pathlib import Path
import plistlib
import stat
import tempfile
import unittest
import zipfile

from build import extract_ipa_app, check_provisioning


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
