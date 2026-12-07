# Lokaler Linux-ABI-Test

Der Test prüft die native JSON-Schnittstelle unabhängig von Flutter. Er
verwendet nur `td_execute` mit lokalen Log- und Versionsoptionen und liest die
Symbole für die übrigen Clientfunktionen. Der Test erzeugt keinen Client.

Auf Linux x86_64 mit C++-Compiler, CMake, Ninja, gperf, OpenSSL- und
Zlib-Entwicklungspaketen, GNU Make, Tcl und Python ab 3.12 aus dem Repository ausführen.
Für die lokale Prüfung wurden GCC 14.2.0, CMake 3.31.6, Ninja 1.13.2,
gperf 3.1, OpenSSL 3.5.7 und Zlib 1.3.1 verwendet.

```bash
dart run tool/bootstrap_native.dart windows
work=$(mktemp -d)
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys
import tarfile

lock = json.loads(Path("native/sources.lock.json").read_text())
for source in lock["sources"]:
    if source["name"] not in lock["platforms"]["windows"]:
        continue
    archive = Path("build/native/archives") / source["sha256"] / source["filename"]
    with tarfile.open(archive, "r:gz") as tar:
        tar.extractall(sys.argv[1], filter="data")
PY

td_commit=1b9efe84d6e9a2e2f6eadeeea32b0726d2b8c25d
cmake -G Ninja -S "$work/td-$td_commit" -B "$work/td-build" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_FLAGS_RELEASE='-O1 -DNDEBUG' \
  -DCMAKE_CXX_FLAGS_RELEASE='-O1 -DNDEBUG' \
  -DTD_INSTALL_STATIC_LIBRARIES=OFF -DTD_GIT_COMMIT_HASH="$td_commit"
cmake --build "$work/td-build" --target tdjson --parallel 2

mkdir "$work/sodium-build"
(
  cd "$work/sodium-build"
  ../libsodium-1.0.22/configure --enable-shared --disable-static
  make -j2
)

cmake -G Ninja -S "$work/zstd-1.6.0/build/cmake" -B "$work/zstd-build" \
  -DCMAKE_BUILD_TYPE=Release -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF \
  -DZSTD_BUILD_STATIC=OFF -DZSTD_MULTITHREAD_SUPPORT=OFF
cmake --build "$work/zstd-build" --parallel 2

bash native/build_linux_sqlcipher.sh "$work/libsqlcipher.so"

strace -f -e trace=network -o "$work/network.log" python3 native/smoke_abi.py \
  --tdlib "$work/td-build/libtdjson.so" \
  --sodium "$work/sodium-build/src/libsodium/.libs/libsodium.so" \
  --zstd "$work/zstd-build/lib/libzstd.so" \
  --sqlcipher "$work/libsqlcipher.so"
```

Der Bootstrap-Aufruf verwendet die gemeinsame Quellarchivgruppe der
Windows-Konfiguration. Für Flutter-Tests unter Linux verweist
`TEVELUM_SQLCIPHER_LIBRARY` auf den absoluten Pfad der gebauten Bibliothek.
Die Release- und Gerätematrix prüft die jeweiligen ausgelieferten Binärdateien.
