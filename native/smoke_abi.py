"""Check native ABIs without opening a Telegram client or a network session."""

import argparse
import ctypes as c
import json
import os
import tempfile
from pathlib import Path


LOCK = Path(__file__).resolve().parent / "sources.lock.json"


def bind(library, name, result, *args):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = args
    return function


def require(condition, message):
    if not condition:
        raise ValueError(message)


def smoke_tdlib(library):
    for symbol in ("td_create_client_id", "td_send", "td_receive"):
        getattr(library, symbol)

    execute = bind(library, "td_execute", c.c_char_p, c.c_char_p)

    def local_request(request):
        response = execute(json.dumps(request).encode())
        require(response is not None, "td_execute returned null")
        return json.loads(response)

    for option in (
        {"@type": "setLogStream", "log_stream": {"@type": "logStreamEmpty"}},
        {"@type": "setLogVerbosityLevel", "new_verbosity_level": 0},
    ):
        require(local_request(option).get("@type") == "ok", "TDLib log setup failed")

    expected = next(
        source["revision"]
        for source in json.loads(LOCK.read_text())["sources"]
        if source["name"] == "tdlib"
    )
    version = local_request({"@type": "getOption", "name": "version"})
    commit = local_request({"@type": "getOption", "name": "commit_hash"})
    require(version.get("@type") == "optionValueString", "TDLib version unavailable")
    require(commit.get("@type") == "optionValueString" and
            commit.get("value") == expected, "TDLib revision mismatch")
    return f"{version['value']} ({expected})"


def smoke_sodium(library):
    initialize = bind(library, "sodium_init", c.c_int)
    version = bind(library, "sodium_version_string", c.c_char_p)
    require(initialize() >= 0, "libsodium initialization failed")
    prefix = "crypto_secretstream_xchacha20poly1305_"
    for suffix, expected in (("abytes", 17), ("headerbytes", 24), ("keybytes", 32)):
        actual = bind(library, prefix + suffix, c.c_size_t)()
        require(actual == expected, f"Unexpected secretstream {suffix}: {actual}")
    for symbol in (
        prefix + "init_push", prefix + "init_pull", prefix + "push", prefix + "pull",
        "crypto_generichash", "crypto_pwhash", "crypto_pwhash_alg_argon2id13",
        "crypto_aead_xchacha20poly1305_ietf_encrypt",
        "crypto_aead_xchacha20poly1305_ietf_decrypt",
        "sodium_memzero", "sodium_malloc", "sodium_free",
    ):
        getattr(library, symbol)
    return version().decode()


def smoke_zstd(library):
    size = c.c_size_t
    pointer = c.c_void_p
    version = bind(library, "ZSTD_versionString", c.c_char_p)
    bound = bind(library, "ZSTD_compressBound", size, size)
    compress = bind(library, "ZSTD_compress", size, pointer, size, pointer, size, c.c_int)
    decompress = bind(library, "ZSTD_decompress", size, pointer, size, pointer, size)
    error = bind(library, "ZSTD_isError", c.c_uint, size)
    for symbol in ("ZSTD_getFrameContentSize", "ZSTD_getDictID_fromFrame",
                   "ZSTD_findFrameCompressedSize"):
        getattr(library, symbol)

    plain = b"TVL ABI smoke\n" * 32
    encoded = c.create_string_buffer(bound(len(plain)))
    length = compress(encoded, len(encoded), plain, len(plain), 3)
    require(not error(length), "Zstd compression failed")
    decoded = c.create_string_buffer(len(plain))
    length = decompress(decoded, len(decoded), encoded, length)
    require(not error(length) and length == len(plain) and decoded.raw == plain,
            "Zstd round trip failed")
    return version().decode()


def smoke_sqlite(library):
    version = bind(library, "sqlite3_libversion", c.c_char_p)
    open_db = bind(library, "sqlite3_open", c.c_int, c.c_char_p, c.POINTER(c.c_void_p))
    execute = bind(library, "sqlite3_exec", c.c_int, c.c_void_p, c.c_char_p,
                   c.c_void_p, c.c_void_p, c.c_void_p)
    close = bind(library, "sqlite3_close", c.c_int, c.c_void_p)
    database = c.c_void_p()
    try:
        require(open_db(b":memory:", c.byref(database)) == 0, "SQLite open failed")
        require(execute(database, b"CREATE TABLE smoke (value INTEGER)",
                        None, None, None) == 0, "SQLite statement failed")
    finally:
        if database:
            close(database)
    return version().decode()


def smoke_sqlcipher(library):
    version = smoke_sqlite(library)
    open_db = bind(library, "sqlite3_open", c.c_int, c.c_char_p, c.POINTER(c.c_void_p))
    set_key = bind(library, "sqlite3_key", c.c_int, c.c_void_p, c.c_char_p, c.c_int)
    execute = bind(library, "sqlite3_exec", c.c_int, c.c_void_p, c.c_char_p,
                   c.c_void_p, c.c_void_p, c.c_void_p)
    close = bind(library, "sqlite3_close", c.c_int, c.c_void_p)
    key = b"x'" + (b"1a" * 32) + b"'"
    with tempfile.TemporaryDirectory(prefix="tevelum-cipher-") as root:
        path = Path(root) / "smoke.sqlite3"
        database = c.c_void_p()
        try:
            require(open_db(os.fsencode(path), c.byref(database)) == 0, "SQLCipher open failed")
            require(set_key(database, key, len(key)) == 0, "SQLCipher key failed")
            require(execute(database, b"CREATE TABLE smoke (value INTEGER)",
                            None, None, None) == 0, "SQLCipher create failed")
        finally:
            if database:
                close(database)
        with path.open("rb") as file:
            require(file.read(16) != b"SQLite format 3\x00", "SQLCipher stored a clear header")
        database = c.c_void_p()
        try:
            require(open_db(os.fsencode(path), c.byref(database)) == 0, "SQLCipher reopen failed")
            require(execute(database, b"SELECT name FROM sqlite_schema",
                            None, None, None) == 26, "Database opened without key")
        finally:
            if database:
                close(database)
        database = c.c_void_p()
        try:
            require(open_db(os.fsencode(path), c.byref(database)) == 0, "SQLCipher reopen failed")
            require(set_key(database, key, len(key)) == 0, "SQLCipher key failed")
            require(execute(database, b"SELECT value FROM smoke",
                            None, None, None) == 0, "Key did not open encrypted pages")
        finally:
            if database:
                close(database)
    return version


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    checks = {
        "tdlib": smoke_tdlib,
        "sodium": smoke_sodium,
        "zstd": smoke_zstd,
        "sqlite": smoke_sqlite,
        "sqlcipher": smoke_sqlcipher,
    }
    for name in checks:
        parser.add_argument(f"--{name}", type=Path)
    args = parser.parse_args()
    if not any(vars(args).values()):
        parser.error("Specify at least one library path")

    for name, check in checks.items():
        path = getattr(args, name)
        if path is None:
            continue
        try:
            resolved = path.resolve(strict=True)
            if os.name == "nt":
                with os.add_dll_directory(str(resolved.parent)):
                    result = check(c.CDLL(str(resolved)))
            else:
                result = check(c.CDLL(str(resolved)))
        except (AttributeError, OSError, ValueError) as error:
            parser.exit(1, f"{name} ABI smoke failed: {error}\n")
        print(f"{name} ABI verified locally: {result}")


if __name__ == "__main__":
    main()
