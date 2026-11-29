"""Exercise the Windows package preflight with synthetic build outputs."""

import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile


NATIVE_DLLS = ("tdjson.dll", "libsodium.dll", "zstd.dll", "sqlite3.dll")
RUNTIME = ("tevelum.exe", "flutter_windows.dll", "file_selector_windows_plugin.dll")
ASSETS = (
    "data/app.so",
    "data/icudtl.dat",
    "data/flutter_assets/AssetManifest.bin",
    "data/flutter_assets/NOTICES.Z",
)
LICENSES = ("tdlib", "libsodium", "zstd", "sqlite3", "openssl", "zlib")
PWSH = shutil.which("pwsh")


def pe_header(machine=0x8664):
    image = bytearray(256)
    struct.pack_into("<H", image, 0, 0x5A4D)
    struct.pack_into("<I", image, 0x3C, 64)
    struct.pack_into("<IH", image, 64, 0x4550, machine)
    struct.pack_into("<H", image, 88, 0x20B)
    return image


@unittest.skipUnless(os.name == "posix" and PWSH, "PowerShell 7 on POSIX required")
class PackageTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="tevelum-package-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.script = self.root / "native/windows/package.ps1"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).with_name("package.ps1"), self.script)
        (self.root / "pubspec.lock").write_text("fixture\n", encoding="ascii")
        self.sdk = self.root / "flutter"
        self.command(self.sdk / "bin/flutter.bat", "exit 0")
        self.command(
            self.root / "git",
            "echo db50e20168db8fee486b9abf32fc912de3bc5b6a",
        )
        self.package = self.root / "build/tevelum-windows-x64.zip"
        self.bundle = self.root / "build/windows/x64/runner/Release"
        self.native = self.root / "build/native/windows-x64"
        for name in NATIVE_DLLS:
            self.file(self.native / "bin" / name, pe_header())
        for name in (*NATIVE_DLLS, *RUNTIME):
            self.file(self.bundle / name, pe_header())
        for name in ASSETS:
            self.file(self.bundle / name, b"synthetic asset")
        for name in LICENSES:
            self.file(self.native / "licenses" / f"{name}.txt", b"fixture notice")

    @staticmethod
    def file(path, content):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    def command(self, path, command):
        self.file(path, f"#!/bin/sh\n{command}\n".encode("ascii"))
        path.chmod(0o700)

    def run_package(self):
        env = dict(
            os.environ,
            PATH=os.pathsep.join((str(self.root), os.environ["PATH"])),
            XDG_CACHE_HOME=str(self.root / "cache"),
            XDG_CONFIG_HOME=str(self.root / "config"),
            XDG_DATA_HOME=str(self.root / "data"),
        )
        return subprocess.run(
            [PWSH, "-NoProfile", "-File", str(self.script), "-FlutterSdk", str(self.sdk)],
            env=env, text=True, capture_output=True, timeout=30, check=False,
        )

    def test_complete_release_contains_runtime_and_licenses(self):
        result = self.run_package()
        self.assertEqual(result.returncode, 0, result.stderr)
        checksum = self.package.with_suffix(".zip.sha256").read_text().split()[0]
        self.assertEqual(checksum, hashlib.sha256(self.package.read_bytes()).hexdigest())
        with zipfile.ZipFile(self.package) as bundle:
            expected = {
                *NATIVE_DLLS, *RUNTIME, *ASSETS,
                *(f"licenses/native/{name}.txt" for name in LICENSES),
            }
            self.assertLessEqual(expected, set(bundle.namelist()))

    def test_incomplete_or_wrong_architecture_is_rejected_before_publication(self):
        cases = (
            (self.bundle / "flutter_windows.dll", None, "flutter_windows.dll"),
            (self.bundle / "data/app.so", b"", "data/app.so"),
            (self.bundle / "file_selector_windows_plugin.dll", pe_header(0xAA64), "x64 PE"),
            (self.native / "licenses/tdlib.txt", None, "tdlib.txt"),
        )
        for path, replacement, diagnostic in cases:
            with self.subTest(path=path.name):
                original = path.read_bytes()
                if replacement is None:
                    path.unlink()
                else:
                    path.write_bytes(replacement)
                result = self.run_package()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(diagnostic, result.stderr)
                self.assertFalse(self.package.exists())
                path.write_bytes(original)
