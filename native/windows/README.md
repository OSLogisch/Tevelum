# Native Windows-x64-Bibliotheken

Das Buildrezept benötigt Windows x64, Visual Studio 2022 mit C++-Desktop-
Workload und v143, das ausgewählte Windows SDK, CMake ab 3.27, Git, Python ab
3.12 und PowerShell 7. Die Befehle laufen mit der x64-Entwicklungsumgebung von
Visual Studio im Stammordner des Tevelum-Checkouts. Kurze Checkout-Pfade
reduzieren Probleme mit der Windows-Pfadlänge.

```powershell
$flutterSdk = Join-Path $env:TEMP flutter-3.41.6
git clone --depth 1 --branch 3.41.6 https://github.com/flutter/flutter.git $flutterSdk
if ((git -C $flutterSdk rev-parse HEAD) -ne 'db50e20168db8fee486b9abf32fc912de3bc5b6a') {
    throw 'Unexpected Flutter revision'
}
$env:Path = "$(Join-Path $flutterSdk bin);$env:Path"

$vcpkg = Join-Path $env:TEMP tv
$baseline = (Get-Content native/windows/vcpkg.json -Raw | ConvertFrom-Json).'builtin-baseline'
git init $vcpkg
git -C $vcpkg fetch --depth 1 https://github.com/microsoft/vcpkg.git $baseline
git -C $vcpkg checkout --detach FETCH_HEAD
& (Join-Path $vcpkg bootstrap-vcpkg.bat) -disableMetrics

flutter pub get --enforce-lockfile
dart run tool/bootstrap_native.dart windows
python native/windows/build.py --vcpkg $vcpkg --windows-sdk 10.0.26100.0
```

Das Rezept prüft die Archivhashes vor der Extraktion und nutzt den
vcpkg-Stand aus `vcpkg.json`. Der Stand enthält OpenSSL 3.6.5#2,
Zlib 1.3.2#2 und gperf 3.3#1. Tcl erzeugt den C-Quelltext aus dem
gepinnten SQLCipher-Archiv. OpenSSL und Zlib werden
für TDLib statisch mit dynamischer MSVC-Laufzeit gebunden. Der erste
vcpkg-Lauf kann Prüfsummen-gepinnte Quellen und Buildwerkzeuge herunterladen.
`TD_GIT_COMMIT_HASH` trägt den im Lock angegebenen Commit in die TDLib-ABI ein.
[TDLib-Upstream](https://github.com/tdlib/td/tree/1b9efe84d6e9a2e2f6eadeeea32b0726d2b8c25d) · [vcpkg-Release](https://github.com/microsoft/vcpkg/releases/tag/2026.10.16)

Ein erfolgreicher Lauf legt DLLs unter `build/native/windows-x64/bin` sowie
Lizenztexte und `SHA256SUMS` im darüberliegenden Ordner ab. Für einen erneuten
Build den vorhandenen Ergebnisordner vorher verschieben. Zur Abnahme die
VS- und SDK-Versionen des erfolgreichen Builds protokollieren und den
lokalen ABI-Test ausführen.

```powershell
$nativeBin = 'build/native/windows-x64/bin'
python native/smoke_abi.py --tdlib "$nativeBin/tdjson.dll" --sodium "$nativeBin/libsodium.dll" --zstd "$nativeBin/zstd.dll" --sqlcipher "$nativeBin/sqlite3.dll"
```

Der ABI-Test verwendet bei TDLib nur synchrone lokale Optionen und öffnet
keine Session.

## Portables Windows-Paket

Nach dem ABI-Test lassen sich die Pfadtests und die beiden Offline-Integrationstests
wie im Workflow ausführen. Unter Flutter 3.41.6 benötigt jeder Integrationstest
einen eigenen Flutter-Prozess.

```powershell
$env:TEVELUM_TEST_SODIUM = (Resolve-Path build/native/windows-x64/bin/libsodium.dll).Path
flutter test --no-pub test/files/windows_local_archive_service_test.dart
flutter test --no-pub -d windows integration_test/native_codec_test.dart
flutter test --no-pub -d windows integration_test/native_storage_test.dart
./native/windows/package.ps1 -FlutterSdk $flutterSdk
```

Das Paketrezept verwendet Flutter 3.41.6 am oben geprüften Commit. Es erzwingt
zuerst `pubspec.lock`, erzeugt beim normalen Release-Build die Plugin-Registrierung
für den Release-Modus und prüft anschließend den Hash der Lockdatei. Vor dem
Packen vergleicht es die SHA-256-Werte der vier DLLs im Release-Ordner mit denen
unter `build/native/windows-x64/bin`. Es prüft Flutter-Engine, Datei-Picker,
AOT-Daten und die erforderlichen Flutter-Assets auf Vollständigkeit. EXE und
DLLs müssen x64-PE-Dateien sein. Die sechs nativen Lizenztexte kommen in den
ZIP-Ordner `licenses/native`.

Mit PowerShell 7 lässt sich die Paketprüfung auch unter Linux anhand
synthetischer Buildausgaben ausführen.

```bash
python3 -m unittest discover -s native/windows -p test_package.py -v
```

Das Ergebnis liegt unter `build/tevelum-windows-x64.zip` mit der SHA-256-Datei
`build/tevelum-windows-x64.zip.sha256`. Für die Geräteabnahme das ZIP vollständig
entpacken und `tevelum.exe` auf einem frischen x64-System unter einem
Standardbenutzerkonto starten.
