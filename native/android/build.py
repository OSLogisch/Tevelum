"""Build and stage Tevelum Android native shared libraries using NDK r28c."""

import argparse
import fcntl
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
LOCK = REPO / "native" / "sources.lock.json"
BUILD = REPO / "build" / "native"
NDK_VERSION = "28.2.13676358"
MIN_API = 24
ABIS = {
    "arm64-v8a": ("aarch64-linux-android", "android-arm64", "AArch64"),
    "x86_64": ("x86_64-linux-android", "android-x86_64", "Advanced Micro Devices X86-64"),
}
LIBRARIES = ("libtdjson.so", "libsodium.so", "libzstd.so", "libsqlite3.so")


def run(*command, **kwargs):
    subprocess.run([str(arg) for arg in command], check=True, **kwargs)


def archive_digest(file):
    return hashlib.file_digest(file, "sha256").hexdigest()


def unpack(source, destination):
    archive = BUILD / "archives" / source["sha256"] / source["filename"]
    with archive.open("rb") as file:
        if archive.stat().st_size != source["bytes"] or archive_digest(file) != source["sha256"]:
            raise ValueError(f"Invalid source archive: {archive.name}")
        if destination.is_dir():
            (tree,) = destination.iterdir()
            return tree

        file.seek(0)
        with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
            staged = Path(temporary) / "source"
            staged.mkdir()
            with tarfile.open(fileobj=file, mode="r:gz") as source_tar:
                source_tar.extractall(staged, filter="data")
            (tree,) = staged.iterdir()
            if not tree.is_dir():
                raise ValueError(f"Unexpected source archive layout: {archive.name}")
            name = tree.name
            staged.rename(destination)
    return destination / name


def prepare_tdlib(source, work, jobs):
    host_build = work / "tdlib-gen"
    run(
        "cmake", "-G", "Ninja", "-S", source, "-B", host_build,
        "-DCMAKE_BUILD_TYPE=Release", "-DTD_GENERATE_SOURCE_FILES=ON",
    )
    run(
        "cmake", "--build", host_build, "--target", "prepare_cross_compiling",
        "--parallel", jobs,
    )


def prepare_sqlite(source, work, jobs):
    host_build = work / "sqlite-gen"
    host_build.mkdir(exist_ok=True)
    run(source / "configure", "--disable-shared", cwd=host_build)
    run("make", f"-j{jobs}", "sqlite3.c", cwd=host_build)
    return host_build / "sqlite3.c"


def cmake_android(source, build_dir, ndk, abi, *options):
    run(
        "cmake", "-G", "Ninja", "-S", source, "-B", build_dir,
        f"-DCMAKE_TOOLCHAIN_FILE={ndk / 'build/cmake/android.toolchain.cmake'}",
        f"-DANDROID_ABI={abi}", f"-DANDROID_PLATFORM=android-{MIN_API}",
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384",
        *options,
    )


def build_openssl(source, work, ndk, toolchain, abi, jobs):
    _, openssl_target, _ = ABIS[abi]
    build_dir = work / "openssl"
    build_dir.mkdir(exist_ok=True)
    prefix = work / "openssl-install"
    env = {
        **os.environ,
        "ANDROID_NDK_ROOT": str(ndk),
        "PATH": f"{toolchain}{os.pathsep}{os.environ['PATH']}",
    }
    run(
        source / "Configure", openssl_target, f"-D__ANDROID_API__={MIN_API}",
        "no-shared", "no-tests", "no-apps", "--libdir=lib", f"--prefix={prefix}",
        cwd=build_dir, env=env,
    )
    run("make", f"-j{jobs}", "build_libs", cwd=build_dir, env=env)
    run("make", "install_dev", cwd=build_dir, env=env)
    return prefix


def build_tdlib(source, revision, openssl, work, ndk, abi, jobs):
    build_dir = work / "tdlib"
    cmake_android(
        source, build_dir, ndk, abi,
        "-DOPENSSL_FOUND=ON",
        f"-DOPENSSL_INCLUDE_DIR={openssl / 'include'}",
        f"-DOPENSSL_CRYPTO_LIBRARY={openssl / 'lib/libcrypto.a'}",
        f"-DOPENSSL_SSL_LIBRARY={openssl / 'lib/libssl.a'}",
        f"-DOPENSSL_LIBRARIES={openssl / 'lib/libssl.a'};{openssl / 'lib/libcrypto.a'}",
        "-DANDROID_STL=c++_static", "-DTD_INSTALL_STATIC_LIBRARIES=OFF",
        f"-DTD_GIT_COMMIT_HASH={revision}",
    )
    run("cmake", "--build", build_dir, "--target", "tdjson", "--parallel", jobs)
    return build_dir / "libtdjson.so"


def build_sodium(source, work, toolchain, abi, jobs):
    target, _, _ = ABIS[abi]
    build_dir = work / "sodium"
    build_dir.mkdir(exist_ok=True)
    env = {
        **os.environ,
        "CC": str(toolchain / f"{target}{MIN_API}-clang"),
        "AR": str(toolchain / "llvm-ar"),
        "RANLIB": str(toolchain / "llvm-ranlib"),
        "CFLAGS": "-O2",
        "LDFLAGS": "-Wl,-z,max-page-size=16384",
    }
    run(
        source / "configure", f"--host={target}", "--enable-shared", "--disable-static",
        "--disable-soname-versions", "--disable-pie", cwd=build_dir, env=env,
    )
    run("make", f"-j{jobs}", "-C", "src/libsodium", cwd=build_dir)
    return build_dir / "src/libsodium/.libs/libsodium.so"


def build_zstd(source, work, ndk, abi, jobs):
    build_dir = work / "zstd"
    cmake_android(
        source / "build/cmake", build_dir, ndk, abi,
        "-DZSTD_BUILD_STATIC=OFF", "-DZSTD_BUILD_SHARED=ON",
        "-DZSTD_BUILD_PROGRAMS=OFF", "-DZSTD_BUILD_TESTS=OFF",
        "-DZSTD_MULTITHREAD_SUPPORT=OFF",
    )
    run(
        "cmake", "--build", build_dir, "--target", "libzstd_shared",
        "--parallel", jobs,
    )
    return build_dir / "lib/libzstd.so"


def build_sqlite(amalgamation, openssl, work, toolchain, abi):
    target, _, _ = ABIS[abi]
    output = work / "libsqlite3.so"
    run(
        toolchain / f"{target}{MIN_API}-clang", "-shared", "-fPIC", "-O2",
        "-DSQLITE_HAS_CODEC", "-DSQLITE_TEMP_STORE=3",
        "-DSQLITE_EXTRA_INIT=sqlcipher_extra_init",
        "-DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown",
        "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_ENABLE_COLUMN_METADATA",
        "-I", openssl / "include",
        "-Wl,-z,max-page-size=16384", "-Wl,-soname,libsqlite3.so",
        "-o", output, amalgamation, openssl / "lib/libcrypto.a", "-ldl", "-lm",
    )
    return output


def verify_elf(path, toolchain, abi):
    readelf = str(toolchain / "llvm-readelf")
    headers = subprocess.check_output([readelf, "-hW", str(path)], text=True)
    machine = next(
        line.split(":", 1)[1].strip()
        for line in headers.splitlines()
        if line.strip().startswith("Machine:")
    )
    if machine != ABIS[abi][2]:
        raise ValueError(f"{path.name} has unexpected ELF machine: {machine}")
    segments = subprocess.check_output([readelf, "-lW", str(path)], text=True)
    loads = [
        int(line.split()[-1], 0)
        for line in segments.splitlines()
        if line.strip().startswith("LOAD ")
    ]
    if not loads or any(alignment < 16384 for alignment in loads):
        raise ValueError(f"{path.name} has an ELF load segment below 16 KiB alignment")
    if path.name == "libsqlite3.so":
        symbols = subprocess.check_output(
            [readelf, "--dyn-syms", "--wide", str(path)], text=True,
        )
        if not any(line.split()[-1:] == ["sqlite3_key"] for line in symbols.splitlines()):
            raise ValueError("SQLite Android library does not export sqlite3_key")
    dynamic = subprocess.check_output([readelf, "-dW", str(path)], text=True)
    for dependency in ("libcrypto.so", "libssl.so", "libc++_shared.so"):
        if dependency in dynamic:
            raise ValueError(f"{path.name} unexpectedly requires {dependency}")


def stage(artifacts, destination, toolchain, abi):
    with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
        pending = Path(temporary) / abi
        pending.mkdir()
        for name, artifact in zip(LIBRARIES, artifacts, strict=True):
            staged = pending / name
            run(toolchain / "llvm-strip", "--strip-unneeded", "-o", staged, artifact)
            verify_elf(staged, toolchain, abi)
        pending.rename(destination)


def verify_staged(destination, toolchain, abi):
    for name in LIBRARIES:
        verify_elf(destination / name, toolchain, abi)


def build(args):
    ndk = args.ndk.resolve()
    properties = (ndk / "source.properties").read_text().splitlines()
    if f"Pkg.Revision = {NDK_VERSION}" not in properties:
        raise ValueError(f"NDK revision must be {NDK_VERSION}")
    toolchain = ndk / "toolchains/llvm/prebuilt/linux-x86_64/bin"
    if not (toolchain / "llvm-readelf").is_file():
        raise FileNotFoundError("Linux x64 NDK toolchain was not found")

    manifest = json.loads(LOCK.read_text())
    sources = {
        source["name"]: source
        for source in manifest["sources"]
        if source["name"] in manifest["platforms"]["android"]
    }
    inputs = {name: source["sha256"] for name, source in sources.items()}
    build_key = {
        "archives": inputs,
        "ndk": NDK_VERSION,
        "api": MIN_API,
        "recipe": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    }
    metadata = json.dumps(build_key, sort_keys=True).encode()
    work = BUILD / "android" / "work" / hashlib.sha256(metadata).hexdigest()[:16]
    jni = BUILD / "android" / "jniLibs"
    jni.mkdir(parents=True, exist_ok=True)
    provenance = jni.parent / "build-inputs.json"
    if not provenance.exists() and any(jni.iterdir()):
        raise ValueError("Move the previous jniLibs directory before running this recipe")
    if provenance.exists() and provenance.read_bytes() != metadata:
        raise ValueError("Build inputs changed. Move the previous Android staging directory first.")
    provenance.write_bytes(metadata)
    work.mkdir(parents=True, exist_ok=True)

    source_trees = {
        name: unpack(source, work / name)
        for name, source in sources.items()
    }
    abis = args.abi or ABIS
    if any(not (jni / abi).exists() for abi in abis):
        prepare_tdlib(source_trees["tdlib"], work, args.jobs)
        sqlite = prepare_sqlite(source_trees["sqlcipher"], work, args.jobs)
        for abi in abis:
            if (jni / abi).exists():
                continue
            target_work = work / abi
            target_work.mkdir(exist_ok=True)
            # Build the smaller libraries first so diagnostics arrive before TDLib.
            sodium = build_sodium(source_trees["libsodium"], target_work, toolchain, abi, args.jobs)
            zstd = build_zstd(source_trees["zstd"], target_work, ndk, abi, args.jobs)
            openssl = build_openssl(source_trees["openssl"], target_work, ndk, toolchain, abi, args.jobs)
            sqlite_so = build_sqlite(sqlite, openssl, target_work, toolchain, abi)
            tdlib = build_tdlib(
                source_trees["tdlib"], sources["tdlib"]["revision"], openssl,
                target_work, ndk, abi, args.jobs,
            )
            stage((tdlib, sodium, zstd, sqlite_so), jni / abi, toolchain, abi)

    for abi in abis:
        verify_staged(jni / abi, toolchain, abi)
        print(f"{abi}: ELF load alignment verified for all four libraries")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ndk", type=Path, required=True)
    parser.add_argument("--abi", choices=ABIS, action="append", help="Build a selected ABI")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        parser.exit(1, "This recipe requires Linux x64.\n")

    output = BUILD / "android"
    try:
        output.mkdir(parents=True, exist_ok=True)
        with (output / ".build.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            build(args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Android native build failed: {error}\n")


if __name__ == "__main__":
    main()
