"""Build, package or verify arm64 iOS/iPadOS libraries and device apps."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import platform
import shutil
import stat
import subprocess
import tarfile
import tempfile
import unicodedata
from xml.parsers.expat import ExpatError
import zipfile
import zlib


ROOT = Path(__file__).resolve().parents[2]
NATIVE = ROOT / "native"
CACHE = ROOT / "build" / "native"
OUTPUT = CACHE / "ios-arm64"
MINIMUM_OS = "13.0"
IPA_MAX_ARCHIVE_BYTES = 512 * 1024 * 1024
IPA_MAX_EXPANDED_BYTES = 1024 * 1024 * 1024
IPA_MAX_ENTRIES = 20_000
SOURCE_NAMES = {"tdlib", "libsodium", "zstd", "openssl", "sqlcipher"}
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
    "_sqlite3_exec", "_sqlite3_close_v2", "_sqlite3_key",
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

    sqlite = trees["sqlcipher"]
    run(sqlite / "configure", "--disable-tcl", cwd=sqlite, env=env)
    run(*make, "sqlite3.c", cwd=sqlite, env=env)
    sqlite_object = work / "tevelum_sqlite3.o"
    run(
        *apple("clang"), "-arch", "arm64", "-isysroot", sdk,
        f"-miphoneos-version-min={MINIMUM_OS}", "-O2", "-DNDEBUG",
        "-DSQLITE_THREADSAFE=1", "-DSQLITE_ENABLE_FTS5",
        "-DSQLITE_HAS_CODEC", "-DSQLITE_TEMP_STORE=3",
        "-DSQLITE_EXTRA_INIT=sqlcipher_extra_init",
        "-DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown",
        "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_ENABLE_COLUMN_METADATA",
        "-I", install / "include", "-c", sqlite / "sqlite3.c",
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


def app_metadata(bundle):
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    executable = info.get("CFBundleExecutable") if isinstance(info, dict) else None
    if (not isinstance(executable, str) or executable in ("", ".", "..")
            or any(char in executable for char in "/\\:\0")):
        raise ValueError("Invalid CFBundleExecutable in app.")
    return info, bundle / executable


def verify_app(bundle):
    info, binary = app_metadata(bundle)
    check_symbols(binary)
    assets = bundle / "Assets.car"
    for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
        icon = info.get(key, {}).get("CFBundlePrimaryIcon", {})
        files = icon.get("CFBundleIconFiles", [])
        if (icon.get("CFBundleIconName") != "AppIcon" or not files
                or any(not any(bundle.glob(f"{name}*.png")) for name in files)):
            raise ValueError(f"Missing compiled AppIcon resources for {key}.")
    if not assets.is_file() or not assets.stat().st_size:
        raise ValueError("Missing compiled iOS asset catalog.")
    frameworks = bundle / "Frameworks"
    modules = [framework / framework.stem for framework in sorted(frameworks.glob("*.framework"))]
    modules.extend(sorted(frameworks.glob("*.dylib")))
    sdk = Path(capture("xcrun", "--sdk", "iphoneos", "--show-sdk-path"))
    for module in (binary, *modules):
        if capture(*apple("lipo"), "-archs", module) != "arm64":
            raise ValueError(f"{module.name} is not a device arm64 binary.")
        build = capture(*apple("vtool"), "-show-build", module)
        if "platform IOS\n" not in build and "LC_VERSION_MIN_IPHONEOS" not in build:
            raise ValueError(f"{module.name} is not a physical iOS device binary.")
        for line in capture(*apple("otool"), "-L", module).splitlines()[1:]:
            dependency = line.strip().split(" (compatibility version", 1)[0]
            if dependency.startswith(("/System/Library/", "/usr/lib/")):
                continue
            for prefix, root in (("@executable_path/", bundle), ("@loader_path/", module.parent),
                                 ("@rpath/", frameworks)):
                if dependency.startswith(prefix):
                    target = (root / dependency.removeprefix(prefix)).resolve()
                    if target.is_relative_to(bundle.resolve()) and target.is_file():
                        break
                    # Swift libraries supplied by iOS may also be referenced via the Swift rpath.
                    name = dependency.removeprefix(prefix)
                    if (prefix == "@rpath/" and Path(name).name == name
                            and name.startswith("libswift") and name.endswith(".dylib")
                            and (sdk / "usr/lib/swift" / name).with_suffix(".tbd").is_file()):
                        break
            else:
                raise ValueError(f"{module.name} has an unbundled dependency: {dependency}")
    print(f"Runner contains required arm64 native symbols: {binary}")
    return info


def check_ipa_path(name, is_dir, mode, seen, paths):
    parts = tuple(name.removesuffix("/").split("/"))
    expected_type = stat.S_IFDIR if is_dir else stat.S_IFREG
    if (len(parts) > 32 or len(name) > 1024
            or any(part in ("", ".", "..") for part in parts)
            or any(char in name for char in "\\:\0")
            or stat.S_IFMT(mode) not in (0, expected_type)):
        raise ValueError(f"Unsafe IPA entry: {name!r}")
    if parts in seen:
        raise ValueError(f"Conflicting IPA entries: {name!r}")
    seen.add(parts)
    for depth in range(1, len(parts) + 1):
        path = parts[:depth]
        key = tuple(unicodedata.normalize("NFD", part).casefold() for part in path)
        directory = depth < len(parts) or is_dir
        if paths.setdefault(key, (path, directory)) != (path, directory):
            raise ValueError(f"Conflicting IPA entries: {name!r}")
    return parts


def package_unsigned_ipa(bundle, ipa):
    if bundle.name != "Runner.app" or not stat.S_ISDIR(bundle.lstat().st_mode):
        raise ValueError("Expected a real Runner.app directory from a verified device build.")
    if ipa.resolve().is_relative_to(bundle.resolve()) or ipa.suffix.lower() != ".ipa":
        raise ValueError("Choose an .ipa output outside Runner.app.")

    seen = set()
    paths = {}
    entries = []
    size = 0
    for source in sorted((bundle, *bundle.rglob("*")), key=lambda path: path.as_posix()):
        metadata = source.lstat()
        is_dir = stat.S_ISDIR(metadata.st_mode)
        name = "Payload/" + source.relative_to(bundle.parent).as_posix()
        if is_dir:
            name += "/"
        parts = check_ipa_path(name, is_dir, metadata.st_mode, seen, paths)
        folded_parts = tuple(part.casefold() for part in parts)
        if "_codesignature" in folded_parts or any(
            part.endswith((".mobileprovision", ".provisionprofile")) for part in folded_parts
        ):
            raise ValueError(f"Runner.app contains signing material: {name!r}")
        if not is_dir:
            size += metadata.st_size
        entries.append((name, source, metadata.st_mode))
    if len(entries) + 1 > IPA_MAX_ENTRIES or size > IPA_MAX_EXPANDED_BYTES:
        raise ValueError("Runner.app exceeds the IPA entry count or 1 GiB expanded size limit.")

    info, binary = app_metadata(bundle)
    if (info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]
            or info.get("UIDeviceFamily") not in ([1, 2], [2, 1])):
        raise ValueError("Runner.app must target physical iPhone and iPad devices.")
    bundle_id = info.get("CFBundleIdentifier")
    if not isinstance(bundle_id, str) or not bundle_id:
        raise ValueError("Runner.app is missing its bundle identifier.")
    for executable in (binary, bundle / "Frameworks/App.framework/App",
                       bundle / "Frameworks/Flutter.framework/Flutter"):
        metadata = executable.lstat()
        if not stat.S_ISREG(metadata.st_mode) or not metadata.st_mode & 0o111 or not metadata.st_size:
            raise ValueError(f"Expected a nonempty executable: {executable}")
    assets = bundle / "Frameworks/App.framework/flutter_assets/AssetManifest.bin"
    if not assets.is_file() or not assets.stat().st_size:
        raise ValueError("Runner.app is missing the Flutter asset manifest.")

    # Store bytes unchanged to give the same archive on hosts with different zlib versions.
    with tempfile.TemporaryDirectory(prefix=".tevelum-ipa-", dir=ipa.parent) as temporary:
        output = Path(temporary) / ipa.name
        with zipfile.ZipFile(output, "w") as archive:
            archive.mkdir("Payload/", mode=0o755)
            for name, source, mode in entries:
                entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
                entry.create_system = 3
                if stat.S_ISDIR(mode):
                    entry.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
                    archive.writestr(entry, b"")
                else:
                    permissions = 0o755 if mode & 0o111 else 0o644
                    entry.external_attr = (stat.S_IFREG | permissions) << 16
                    with source.open("rb") as data, archive.open(entry, "w") as target:
                        shutil.copyfileobj(data, target)
        if output.stat().st_size > IPA_MAX_ARCHIVE_BYTES:
            raise ValueError("IPA exceeds the 512 MiB archive size limit.")
        output.replace(ipa)
    print(f"Packaged unsigned iPhone/iPad IPA: {ipa}")


def extract_ipa_app(ipa, destination):
    if not ipa.is_file() or ipa.stat().st_size > IPA_MAX_ARCHIVE_BYTES:
        raise ValueError("Expected a regular IPA file of at most 512 MiB.")
    with zipfile.ZipFile(ipa) as archive:
        entries = archive.infolist()
        if len(entries) > IPA_MAX_ENTRIES or sum(e.file_size for e in entries) > IPA_MAX_EXPANDED_BYTES:
            raise ValueError("IPA exceeds the entry count or 1 GiB expanded size limit.")

        seen = set()
        paths = {}
        bundles = set()
        payload = []
        for entry in entries:
            name = entry.orig_filename
            mode = entry.external_attr >> 16
            if (entry.flag_bits & (1 | 32 | 64)
                    or entry.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)):
                raise ValueError(f"Unsafe IPA entry: {name!r}")
            parts = check_ipa_path(name, entry.is_dir(), mode, seen, paths)

            if len(parts) >= 2 and parts[0] == "Payload" and parts[1].endswith(".app"):
                if len(parts) == 2 and not entry.is_dir():
                    raise ValueError("Expected an app directory under Payload/ in the IPA.")
                bundles.add(parts[1])
                payload.append((entry, parts, mode))

        if len(bundles) != 1:
            raise ValueError("Expected exactly one app under Payload/ in the IPA.")
        (name,) = bundles
        bundle = destination / "Payload" / name
        bundle.mkdir(parents=True)
        for entry, parts, mode in payload:
            path = destination.joinpath(*parts)
            if entry.is_dir():
                path.mkdir(parents=True, exist_ok=True)
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as source, path.open("xb") as target:
                shutil.copyfileobj(source, target)
            if mode & 0o111:
                path.chmod(0o755)
        return bundle


def check_provisioning(bundle_id, profile, entitlements, certificate, device_udids, now):
    expiry = profile["ExpirationDate"]
    if not isinstance(expiry, datetime) or expiry.replace(tzinfo=timezone.utc) <= now:
        raise ValueError("IPA provisioning profile is expired or has an invalid expiration date.")
    devices = profile.get("ProvisionedDevices")
    if not isinstance(devices, list) or not devices or not all(isinstance(d, str) for d in devices):
        raise ValueError("IPA requires a provisioning profile for registered devices.")
    requested_devices = {d.casefold() for d in device_udids}
    if "" in requested_devices or len(requested_devices) != len(device_udids):
        raise ValueError("Requested device identifiers must be nonempty and distinct.")
    if requested_devices - {d.casefold() for d in devices}:
        raise ValueError("IPA provisioning profile does not include all requested devices.")
    certificates = profile.get("DeveloperCertificates")
    if (not isinstance(certificates, list) or not all(isinstance(c, bytes) for c in certificates)
            or certificate not in certificates):
        raise ValueError("IPA signing certificate is absent from the provisioning profile.")

    team = entitlements["com.apple.developer.team-identifier"]
    teams = profile.get("TeamIdentifier")
    if (not isinstance(teams, list) or not all(isinstance(t, str) for t in teams)
            or not isinstance(team, str) or team not in teams):
        raise ValueError("IPA signing and provisioning team identifiers differ.")
    app_id = entitlements["application-identifier"]
    prefixes = profile.get("ApplicationIdentifierPrefix")
    if (not isinstance(prefixes, list) or not all(isinstance(p, str) for p in prefixes)
            or not isinstance(app_id, str)
            or app_id not in {f"{prefix}.{bundle_id}" for prefix in prefixes}):
        raise ValueError("Signed app identifier does not match the bundle and profile prefix.")
    allowed = profile["Entitlements"]["application-identifier"]
    if not isinstance(allowed, str) or (
        allowed != app_id and not (allowed.endswith(".*") and app_id.startswith(allowed[:-1]))
    ):
        raise ValueError("Provisioning profile does not allow the signed app identifier.")


def verify_ipa(ipa, device_udids):
    if platform.system() != "Darwin":
        raise ValueError("Signed IPA verification requires macOS with Xcode.")
    with tempfile.TemporaryDirectory(prefix="tevelum-ipa-") as temporary:
        work = Path(temporary)
        bundle = extract_ipa_app(ipa, work / "unpacked")
        info = verify_app(bundle)
        if info.get("UIDeviceFamily") not in ([1, 2], [2, 1]):
            raise ValueError("IPA must target both iPhone and iPad.")
        bundle_id = info.get("CFBundleIdentifier")
        if not isinstance(bundle_id, str) or not bundle_id:
            raise ValueError("IPA is missing its bundle identifier.")

        run("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R=anchor apple generic", bundle)
        profile = plistlib.loads(subprocess.check_output([
            "/usr/bin/security", "cms", "-D", "-i", bundle / "embedded.mobileprovision",
        ]))
        entitlements = plistlib.loads(subprocess.check_output([
            "/usr/bin/codesign", "--display", "--entitlements", "-", "--xml", bundle,
        ]))
        run("/usr/bin/codesign", "--display", "--extract-certificates", bundle, cwd=work)
        check_provisioning(
            bundle_id, profile, entitlements, (work / "codesign0").read_bytes(), device_udids,
            datetime.now(timezone.utc),
        )
    print(f"Verified signed iPhone/iPad IPA and registered-device provisioning: {ipa}")


def verify_unsigned_ipa(ipa):
    if platform.system() != "Darwin":
        raise ValueError("IPA signing rehearsal requires macOS with Xcode.")
    with tempfile.TemporaryDirectory(prefix="tevelum-ipa-") as temporary:
        bundle = extract_ipa_app(ipa, Path(temporary))
        verify_app(bundle)
        frameworks = bundle / "Frameworks"
        for component in (*sorted(frameworks.glob("*.framework")),
                          *sorted(frameworks.glob("*.dylib")), bundle):
            run("/usr/bin/codesign", "--force", "--sign", "-", component)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", bundle)
    print(f"Ad hoc signing rehearsal passed on an extracted copy: {ipa}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--verify-sources", action="store_true", help="Verify the source cache on any host")
    mode.add_argument("--verify-app", type=Path, metavar="RUNNER.APP", help="Check a built device app on macOS")
    mode.add_argument("--verify-ipa", type=Path, metavar="TEVELUM.IPA", help="Check a signed device IPA on macOS")
    mode.add_argument("--verify-unsigned-ipa", type=Path, metavar="TEVELUM.IPA",
                      help="Verify an unsigned IPA and ad hoc sign an extracted copy on macOS")
    mode.add_argument("--package-unsigned-ipa", type=Path, metavar="RUNNER.APP",
                      help="Package a preverified unsigned device app for local signing")
    parser.add_argument("--ipa-output", type=Path, metavar="TEVELUM.IPA",
                        help="Write the unsigned IPA to this path")
    parser.add_argument("--device-udid", action="append", default=[], metavar="UDID",
                        help="Require this device in the IPA profile (repeat for each device)")
    parser.add_argument("--xcode-build", help="Exact Xcode build identifier")
    parser.add_argument("--iphoneos-sdk", help="Exact iPhoneOS SDK version")
    parser.add_argument("--cmake-version", help="Exact CMake version")
    parser.add_argument("--gperf-version", help="Exact GNU gperf version")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.device_udid and not args.verify_ipa:
        parser.error("--device-udid requires --verify-ipa.")
    if bool(args.package_unsigned_ipa) != bool(args.ipa_output):
        parser.error("--package-unsigned-ipa and --ipa-output must be used together.")
    try:
        if args.package_unsigned_ipa:
            package_unsigned_ipa(args.package_unsigned_ipa, args.ipa_output)
            return
        if args.verify_ipa:
            verify_ipa(args.verify_ipa, args.device_udid)
            return
        if args.verify_unsigned_ipa:
            verify_unsigned_ipa(args.verify_unsigned_ipa)
            return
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
    except (OSError, ValueError, KeyError, TypeError, ExpatError, zipfile.BadZipFile, zlib.error,
            subprocess.CalledProcessError) as error:
        parser.exit(1, f"Native iOS operation failed: {error}\n")
    print(f"Native iOS/iPadOS arm64 artifacts: {OUTPUT}")


if __name__ == "__main__":
    main()
