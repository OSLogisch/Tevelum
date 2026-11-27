"""Build or inspect the arm64 iOS/iPadOS native libraries."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import platform
import shutil
import subprocess
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[2]
NATIVE = ROOT / "native"
CACHE = ROOT / "build" / "native"
OUTPUT = CACHE / "ios-arm64"
MINIMUM_OS = "13.0"
SOURCE_NAMES = {"tdlib", "libsodium", "zstd", "openssl", "sqlite"}
ABI = {
    "_td_create_client_id", "_td_send", "_td_receive", "_td_execute",
    "_sodium_init", "_sodium_version_string", "_sodium_malloc", "_sodium_free",
    "_sodium_memzero", "_randombytes_buf",
    "_crypto_generichash", "_crypto_pwhash", "_crypto_pwhash_alg_argon2id13",
    "_crypto_aead_xchacha20poly1305_ietf_encrypt",
    "_crypto_aead_xchacha20poly1305_ietf_decrypt",
    *("_crypto_secretstream_xchacha20poly1305_" + name for name in (
        "statebytes", "headerbytes", "keybytes", "abytes", "init_push",
        "init_pull", "push", "pull",
    )),
    *("_ZSTD_" + name for name in (
        "versionString", "compressBound", "compress", "decompress", "isError",
        "getFrameContentSize", "getDictID_fromFrame", "findFrameCompressedSize",
    )),
    "_sqlite3_libversion", "_sqlite3_open_v2", "_sqlite3_prepare_v3",
    "_sqlite3_exec", "_sqlite3_close_v2",
}


def run(*args, **kwargs):
    subprocess.run([str(arg) for arg in args], check=True, **kwargs)


def capture(*args):
    return subprocess.check_output([str(arg) for arg in args], text=True).strip()


def sha256(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def checked_sources():
    lock = json.loads((NATIVE / "sources.lock.json").read_text(encoding="utf-8"))
    if lock["version"] != 1 or set(lock["platforms"]["ios"]) != SOURCE_NAMES:
        raise ValueError("Unsupported iOS source lock.")
    sources = {}
    for source in lock["sources"]:
        name = source["name"]
        if name not in SOURCE_NAMES:
            continue
        path = CACHE / "archives" / source["sha256"] / source["filename"]
        if not path.is_file():
            raise ValueError("Run dart run tool/bootstrap_native.dart ios first.")
        if path.stat().st_size != source["bytes"] or sha256(path) != source["sha256"]:
            raise ValueError(f"Invalid source archive: {path.name}")
        sources[name] = (source, path)
    if sources.keys() != SOURCE_NAMES:
        raise ValueError("A required iOS source is missing.")
    return sources


def unpack(archive, destination):
    destination.mkdir()
    with tarfile.open(archive, "r:gz") as file:
        file.extractall(destination, filter="data")
    (tree,) = destination.iterdir()
    if not tree.is_dir():
        raise ValueError(f"Unexpected source archive layout: {archive.name}")
    return tree


def toolchain(args):
    if platform.system() != "Darwin":
        raise ValueError("The iOS build requires macOS with full Xcode.")
    xcode = capture("xcodebuild", "-version")
    sdk = capture("xcrun", "--sdk", "iphoneos", "--show-sdk-version")
    cmake = capture("cmake", "--version").splitlines()[0]
    gperf = capture("gperf", "--version").splitlines()[0]
    if (f"Build version {args.xcode_build}" not in xcode.splitlines()
            or sdk != args.iphoneos_sdk
            or cmake != f"cmake version {args.cmake_version}"
            or gperf != f"GNU gperf {args.gperf_version}"):
        raise ValueError("Selected Xcode, iPhoneOS SDK, CMake or gperf differs from its requested pin.")
    sdk_path = Path(capture("xcrun", "--sdk", "iphoneos", "--show-sdk-path"))
    if any(ch.isspace() for path in (ROOT, sdk_path) for ch in str(path)):
        raise ValueError("Use repository and Xcode paths without whitespace for upstream configure scripts.")
    return sdk_path, {
        "xcode": xcode,
        "iphoneos_sdk": sdk,
        "deployment_target": MINIMUM_OS,
        "cmake": cmake,
        "gperf": gperf,
        "apple_clang": capture("xcrun", "--sdk", "iphoneos", "clang", "--version"),
        "make": capture("make", "--version").splitlines()[0],
        "python": platform.python_version(),
        "macos": platform.mac_ver()[0],
        "host_arch": platform.machine(),
    }


def apple(*args):
    return ["xcrun", "--sdk", "iphoneos", *args]


def build_native(args, work, result, sources, sdk, versions):
    trees = {
        name: unpack(archive, work / name)
        for name, (_, archive) in sources.items()
    }
    device_flags = f"-arch arm64 -isysroot {sdk} -miphoneos-version-min={MINIMUM_OS}"
    env = {
        **os.environ,
        "SOURCE_DATE_EPOCH": "1",
        "ZERO_AR_DATE": "1",
        "LC_ALL": "C",
    }
    for name in (
        "CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS",
        "SDKROOT", "DEVELOPER_DIR", "MACOSX_DEPLOYMENT_TARGET",
        "IPHONEOS_DEPLOYMENT_TARGET", "CMAKE_PREFIX_PATH", "PKG_CONFIG_PATH",
    ):
        # Keep DEVELOPER_DIR if it selected the validated Xcode installation.
        if name != "DEVELOPER_DIR":
            env.pop(name, None)
    make = ["make", f"-j{args.jobs}"]

    openssl = trees["openssl"]
    install = work / "openssl-install"
    run(
        "perl", "Configure", "ios64-xcrun", "no-shared", "no-module",
        "no-dso", "no-tests", f"--prefix={install}", "--libdir=lib",
        f"-miphoneos-version-min={MINIMUM_OS}",
        cwd=openssl, env=env,
    )
    run(*make, "build_libs", cwd=openssl, env=env)
    run("make", "install_dev", cwd=openssl, env=env)

    sodium = trees["libsodium"]
    sodium_install = work / "sodium-install"
    sodium_env = {
        **env,
        "CC": "xcrun --sdk iphoneos clang",
        "AR": capture(*apple("--find", "ar")),
        "RANLIB": capture(*apple("--find", "ranlib")),
        "CFLAGS": f"-O3 {device_flags}",
        "LDFLAGS": device_flags,
    }
    build_host = capture(sodium / "build-aux" / "config.guess")
    run(
        sodium / "configure", f"--build={build_host}", "--host=aarch64-apple-darwin",
        f"--prefix={sodium_install}", "--disable-shared", "--enable-static",
        "--disable-dependency-tracking", cwd=sodium, env=sodium_env,
    )
    run(*make, "install", cwd=sodium, env=sodium_env)

    zstd = work / "zstd-build"
    run(
        "cmake", "-S", trees["zstd"] / "build/cmake", "-B", zstd,
        "-G", "Unix Makefiles", "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SYSTEM_NAME=iOS", f"-DCMAKE_OSX_SYSROOT={sdk}",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_DEPLOYMENT_TARGET={MINIMUM_OS}",
        "-DZSTD_BUILD_PROGRAMS=OFF", "-DZSTD_BUILD_TESTS=OFF",
        "-DZSTD_BUILD_STATIC=ON", "-DZSTD_BUILD_SHARED=OFF",
        "-DZSTD_MULTITHREAD_SUPPORT=OFF", env=env,
    )
    run("cmake", "--build", zstd, "--target", "libzstd_static", "--parallel", args.jobs, env=env)

    sqlite = trees["sqlite"]
    run(sqlite / "configure", "--disable-tcl", cwd=sqlite, env=env)
    run(*make, "sqlite3.c", cwd=sqlite, env=env)
    sqlite_object = work / "tevelum_sqlite3.o"
    run(
        *apple("clang"), "-arch", "arm64", "-isysroot", sdk,
        f"-miphoneos-version-min={MINIMUM_OS}", "-O2", "-DNDEBUG",
        "-DSQLITE_THREADSAFE=1", "-DSQLITE_ENABLE_FTS5",
        "-DSQLITE_OMIT_LOAD_EXTENSION", "-c", sqlite / "sqlite3.c",
        "-o", sqlite_object, env=env,
    )

    tdlib = trees["tdlib"]
    gperf_path = shutil.which("gperf")
    if gperf_path is None:
        raise ValueError("gperf was not found in PATH.")
    native_tdlib = work / "tdlib-codegen"
    run(
        "cmake", "-S", tdlib, "-B", native_tdlib, "-G", "Unix Makefiles",
        "-DCMAKE_BUILD_TYPE=Release", "-DTD_GENERATE_SOURCE_FILES=ON",
        f"-DGPERF_EXECUTABLE={gperf_path}", env=env,
    )
    run("cmake", "--build", native_tdlib, "--parallel", args.jobs, env=env)
    cross_tdlib = work / "tdlib-ios"
    crypto = install / "lib" / "libcrypto.a"
    ssl = install / "lib" / "libssl.a"
    run(
        "cmake", "-S", tdlib, "-B", cross_tdlib, "-G", "Unix Makefiles",
        f"-DCMAKE_TOOLCHAIN_FILE={tdlib / 'CMake/iOS.cmake'}",
        "-DIOS_PLATFORM=OS", "-DIOS_ARCH=arm64",
        f"-DIOS_DEPLOYMENT_TARGET={MINIMUM_OS}",
        f"-DCMAKE_IOS_DEVELOPER_ROOT={sdk.parent.parent}",
        f"-DCMAKE_IOS_SDK_ROOT={sdk}", "-DCMAKE_BUILD_TYPE=Release",
        "-DOPENSSL_FOUND=ON", f"-DOPENSSL_INCLUDE_DIR={install / 'include'}",
        f"-DOPENSSL_CRYPTO_LIBRARY={crypto}", f"-DOPENSSL_SSL_LIBRARY={ssl}",
        f"-DOPENSSL_LIBRARIES={crypto};{ssl}",
        "-DZLIB_FOUND=ON", f"-DZLIB_LIBRARIES={sdk / 'usr/lib/libz.tbd'}",
        f"-DZLIB_INCLUDE_DIR={sdk / 'usr/include'}",
        # TDLib's full target requires external dependencies enabled. OpenSSL
        # and zlib are supplied explicitly above. Keep optional host libraries
        # out of the device archive.
        "-DTDUTILS_USE_EXTERNAL_DEPENDENCIES=ON",
        "-DCMAKE_DISABLE_FIND_PACKAGE_Crc32c=ON", "-DTD_WITH_ABSEIL=OFF",
        "-DTD_INSTALL_SHARED_LIBRARIES=OFF",
        f"-DGPERF_EXECUTABLE={gperf_path}",
        f"-DTD_GIT_COMMIT_HASH={sources['tdlib'][0]['revision']}", env=env,
    )
    run(
        "cmake", "--build", cross_tdlib, "--target", "tdjson_static",
        "--parallel", args.jobs, env=env,
    )

    # The device tree contains only outputs of the tdjson_static closure.
    # Code generators were built in a separate, host-only directory.
    tdlib_archives = sorted(cross_tdlib.rglob("*.a"))
    if not any(archive.name == "libtdjson_static.a" for archive in tdlib_archives):
        raise ValueError("TDLib static target is missing.")
    result.mkdir()
    combined = result / "libtevelum_native.a"
    run(
        *apple("libtool"), "-static", "-o", combined,
        *tdlib_archives, crypto, ssl, sodium_install / "lib" / "libsodium.a",
        zstd / "lib" / "libzstd.a", sqlite_object, env=env,
    )
    check_symbols(combined)
    licenses = result / "licenses"
    shutil.copytree(NATIVE / "licenses", licenses)
    shutil.copyfile(openssl / "LICENSE.txt", licenses / "openssl.txt")
    shutil.copyfile(sqlite / "LICENSE.md", licenses / "sqlite.txt")
    (result / "toolchain.json").write_text(
        json.dumps(versions, indent=2, sort_keys=True) + "\n", encoding="utf-8",
    )
    flags = (
        'OTHER_LDFLAGS[sdk=iphoneos*] = $(inherited) -Wl,-export_dynamic '
        '-Xlinker -force_load -Xlinker '
        '"$(SRCROOT)/../build/native/ios-arm64/libtevelum_native.a" -lc++ -lz\n'
    )
    (result / "TevelumNative.xcconfig").write_text(flags, encoding="utf-8")
    artifacts = (combined, result / "TevelumNative.xcconfig", result / "toolchain.json")
    (result / "SHA256SUMS").write_text(
        "".join(f"{sha256(path)}  {path.name}\n" for path in artifacts), encoding="ascii",
    )


def check_symbols(binary):
    if capture(*apple("lipo"), "-archs", binary) != "arm64":
        raise ValueError(f"{binary.name} is not a device arm64 artifact.")
    exported = set(capture(*apple("nm"), "-gUj", binary).splitlines())
    if missing := ABI - exported:
        raise ValueError("Missing native ABI symbols: " + ", ".join(sorted(missing)))


def verify_app(bundle):
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    executable = info["CFBundleExecutable"]
    if Path(executable).name != executable:
        raise ValueError("Invalid CFBundleExecutable in app.")
    binary = bundle / executable
    check_symbols(binary)
    build = capture(*apple("vtool"), "-show-build", binary)
    if "platform IOS\n" not in build:
        raise ValueError("App is not a physical iOS device build.")
    print(f"Runner contains required arm64 native symbols: {binary}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--verify-sources", action="store_true", help="Verify the source cache on any host")
    mode.add_argument("--verify-app", type=Path, metavar="RUNNER.APP", help="Check a built device app on macOS")
    parser.add_argument("--xcode-build", help="Exact Xcode build identifier")
    parser.add_argument("--iphoneos-sdk", help="Exact iPhoneOS SDK version")
    parser.add_argument("--cmake-version", help="Exact CMake version")
    parser.add_argument("--gperf-version", help="Exact GNU gperf version")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    try:
        if args.verify_app:
            verify_app(args.verify_app)
            return
        if args.verify_sources:
            sources = checked_sources()
            print("Verified iOS archives: " + ", ".join(sorted(sources)))
            return
        if args.jobs < 1 or not all((args.xcode_build, args.iphoneos_sdk,
                                     args.cmake_version, args.gperf_version)):
            parser.error("Build requires exact Xcode build, SDK, CMake and gperf pins and positive jobs.")
        sdk, versions = toolchain(args)
        sources = checked_sources()
        if OUTPUT.exists():
            raise ValueError(f"Move the previous result before rebuilding: {OUTPUT}")
        with tempfile.TemporaryDirectory(dir=CACHE, prefix="ios-build-") as temporary:
            work = Path(temporary)
            result = work / "result"
            build_native(args, work, result, sources, sdk, versions)
            result.rename(OUTPUT)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Native iOS operation failed: {error}\n")
    print(f"Native iOS/iPadOS arm64 artifacts: {OUTPUT}")


if __name__ == "__main__":
    main()
