"""Build the Windows x64 native DLLs from verified source archives."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile


REPO = Path(__file__).resolve().parents[2]
NATIVE = REPO / "native"
WINDOWS = NATIVE / "windows"
BUILD = REPO / "build" / "native"
HOST_TRIPLET = "x64-windows"
TARGET_TRIPLET = "x64-windows-static-md"


def run(*command, **kwargs):
    subprocess.run([str(arg) for arg in command], check=True, **kwargs)


def unpack(source, destination):
    digest = source["sha256"]
    archive = BUILD / "archives" / digest / source["filename"]
    if not archive.is_file():
        raise ValueError("Run dart run tool/bootstrap_native.dart windows first.")
    with archive.open("rb") as source_file:
        actual_digest = hashlib.file_digest(source_file, "sha256").hexdigest()
        if archive.stat().st_size != source["bytes"] or actual_digest != digest:
            raise ValueError(f"Invalid source archive: {archive.name}")
        source_file.seek(0)
        destination.mkdir()
        with tarfile.open(fileobj=source_file, mode="r:gz") as tar:
            tar.extractall(destination, filter="data")
    (tree,) = destination.iterdir()
    if not tree.is_dir():
        raise ValueError(f"Archive has an unexpected layout: {archive.name}")
    return tree


def verify_vcpkg(path):
    baseline = json.loads((WINDOWS / "vcpkg.json").read_text())["builtin-baseline"]
    revision = subprocess.check_output(
        ["git", "-C", str(path), "rev-parse", "HEAD"], text=True
    ).strip()
    if revision != baseline:
        raise ValueError(f"vcpkg must be checked out at {baseline}.")
    run("git", "-C", path, "diff", "--quiet", "HEAD")
    if not (path / "vcpkg.exe").is_file():
        raise ValueError("Run bootstrap-vcpkg.bat in the pinned checkout first.")


def configure(source, output, windows_sdk, *options):
    run(
        "cmake", "-S", source, "-B", output,
        "-G", "Visual Studio 17 2022", "-A", f"x64,version={windows_sdk}",
        "-T", "v143",
        *options,
    )


def build(args, output, work):
    manifest = json.loads((NATIVE / "sources.lock.json").read_text())
    sources = {
        source["name"]: source
        for source in manifest["sources"]
        if source["name"] in manifest["platforms"]["windows"]
    }
    tdlib = unpack(sources["tdlib"], work / "tdlib")
    sodium = unpack(sources["libsodium"], work / "sodium")
    zstd = unpack(sources["zstd"], work / "zstd")
    sqlcipher = unpack(sources["sqlcipher"], work / "sqlcipher")

    install = work / "vcpkg"
    vcpkg = args.vcpkg.resolve()
    run(
        vcpkg / "vcpkg.exe", "install", f"--x-manifest-root={WINDOWS}",
        f"--x-install-root={install}", f"--triplet={TARGET_TRIPLET}",
        f"--host-triplet={HOST_TRIPLET}", cwd=WINDOWS,
    )
    gperf = install / HOST_TRIPLET / "tools" / "gperf" / "gperf.exe"
    if not gperf.is_file():
        raise FileNotFoundError(gperf)
    tdlib_build = work / "tdlib-build"
    configure(
        tdlib, tdlib_build, args.windows_sdk,
        f"-DCMAKE_TOOLCHAIN_FILE={vcpkg / 'scripts/buildsystems/vcpkg.cmake'}",
        "-DVCPKG_MANIFEST_MODE=OFF",
        f"-DVCPKG_INSTALLED_DIR={install}",
        f"-DVCPKG_TARGET_TRIPLET={TARGET_TRIPLET}",
        f"-DVCPKG_HOST_TRIPLET={HOST_TRIPLET}",
        f"-DGPERF_EXECUTABLE={gperf}",
        "-DOPENSSL_USE_STATIC_LIBS=TRUE",
        "-DTD_INSTALL_STATIC_LIBRARIES=OFF",
        f"-DTD_GIT_COMMIT_HASH={sources['tdlib']['revision']}",
    )
    run(
        "cmake", "--build", tdlib_build, "--config", "Release",
        "--target", "tdjson", "--parallel", args.jobs,
    )

    zstd_build = work / "zstd-build"
    configure(
        zstd / "build/cmake", zstd_build, args.windows_sdk,
        "-DZSTD_BUILD_PROGRAMS=OFF", "-DZSTD_BUILD_TESTS=OFF",
        "-DZSTD_BUILD_STATIC=OFF", "-DZSTD_BUILD_SHARED=ON",
        "-DZSTD_MULTITHREAD_SUPPORT=OFF",
    )
    run(
        "cmake", "--build", zstd_build, "--config", "Release",
        "--target", "libzstd_shared", "--parallel", args.jobs,
    )

    sodium_project = sodium / "builds/msvc/vs2022/libsodium/libsodium.vcxproj"
    sodium_output = work / "sodium-bin"
    run(
        "MSBuild.exe", sodium_project, f"/m:{args.jobs}",
        "/p:Platform=x64", "/p:Configuration=ReleaseDLL",
        f"/p:WindowsTargetPlatformVersion={args.windows_sdk}",
        f"/p:OutDir={sodium_output}{os.sep}",
    )

    (tclsh,) = (install / HOST_TRIPLET / "tools/tcl/bin").glob("tclsh*.exe")
    tcl_version = "".join(char for char in tclsh.stem if char.isdigit())
    run("nmake", "-f", "Makefile.msc", "/NOLOGO", "sqlite3.c",
        f"TCLSH_CMD={tclsh}", f"TCLVERSION={tcl_version}", cwd=sqlcipher)
    openssl = install / TARGET_TRIPLET
    sqlite = work / "sqlite3.dll"
    run(
        "cl", "/nologo", "/LD", "/MD", "/O2",
        "/DSQLITE_API=__declspec(dllexport)",
        "/DSQLITE_HAS_CODEC", "/DSQLITE_TEMP_STORE=3",
        "/DSQLITE_EXTRA_INIT=sqlcipher_extra_init",
        "/DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown",
        "/DSQLITE_ENABLE_COLUMN_METADATA", "/DSQLITE_OMIT_LOAD_EXTENSION",
        f"/I{openssl / 'include'}", sqlcipher / "sqlite3.c",
        "/link", f"/OUT:{sqlite}", openssl / "lib/libcrypto.lib",
        "bcrypt.lib", "crypt32.lib", "ws2_32.lib", "advapi32.lib", "user32.lib", "gdi32.lib",
        cwd=work,
    )

    bin_dir = output / "bin"
    bin_dir.mkdir(parents=True)
    binaries = [
        tdlib_build / "Release/tdjson.dll",
        zstd_build / "lib/Release/zstd.dll",
        sodium_output / "libsodium.dll",
        sqlite,
    ]
    for binary in binaries:
        shutil.copy2(binary, bin_dir)

    licenses = output / "licenses"
    shutil.copytree(NATIVE / "licenses", licenses)
    for name in ("openssl", "zlib"):
        shutil.copy2(install / TARGET_TRIPLET / "share" / name / "copyright",
                     licenses / f"{name}.txt")
    shutil.copyfile(sqlcipher / "LICENSE.md", licenses / "sqlite3.txt")

    hashes = []
    for binary in sorted(bin_dir.iterdir()):
        with binary.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        hashes.append(f"{digest}  bin/{binary.name}\n")
    (output / "SHA256SUMS").write_text("".join(hashes), encoding="ascii", newline="\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vcpkg", type=Path, required=True)
    parser.add_argument("--windows-sdk", required=True, help="Exact Windows SDK version")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if os.name != "nt" or platform.machine().lower() not in {"amd64", "x86_64"}:
        parser.exit(1, "This recipe requires native Windows x64.\n")

    output = BUILD / "windows-x64"
    if output.exists():
        parser.exit(1, f"Move the previous result before rebuilding: {output}\n")

    try:
        verify_vcpkg(args.vcpkg.resolve())
        BUILD.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=BUILD, prefix="windows-build-") as tmp:
            work = Path(tmp)
            staged_output = work / "result"
            build(args, staged_output, work)
            staged_output.rename(output)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Native build failed: {error}\n")

    print(f"Native Windows x64 artifacts: {output}")


if __name__ == "__main__":
    main()
