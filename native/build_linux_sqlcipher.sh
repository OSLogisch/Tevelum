#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="$(realpath -m "$1")"
archive="$(python3 - <<'PY'
import hashlib
import json
from pathlib import Path

lock = json.loads(Path("native/sources.lock.json").read_text())
(source,) = (entry for entry in lock["sources"] if entry["name"] == "sqlcipher")
archive = Path("build/native/archives", source["sha256"], source["filename"])
with archive.open("rb") as stream:
    assert hashlib.file_digest(stream, "sha256").hexdigest() == source["sha256"]
print(archive.resolve())
PY
)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tar -xzf "$archive" -C "$work" --strip-components=1
cd "$work"
./configure --with-tempstore=always --disable-tcl
make -j2 sqlite3.c
mkdir -p "$(dirname "$output")"
cc -shared -fPIC -O2 -DSQLITE_HAS_CODEC -DSQLITE_TEMP_STORE=3 \
  -DSQLITE_EXTRA_INIT=sqlcipher_extra_init \
  -DSQLITE_EXTRA_SHUTDOWN=sqlcipher_extra_shutdown \
  -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_OMIT_LOAD_EXTENSION \
  sqlite3.c -lcrypto -lm -o "$output"
