# Native Windows-x64-Bibliotheken

Das Buildrezept benötigt Windows x64, Visual Studio 2022 mit C++-Desktop-
Workload und v143, das ausgewählte Windows SDK, CMake ab 3.27, Git, Python ab
3.12 und Dart im PATH. Die Befehle laufen in einer x64 Developer PowerShell
von Visual Studio. Kurze Checkout-Pfade reduzieren Probleme mit der
Windows-Pfadlänge.

```powershell
git clone https://github.com/microsoft/vcpkg.git C:\vcpkg
git -C C:\vcpkg checkout --detach 9eec002df1cd109f8f104cd966a763daf9751489
Push-Location C:\vcpkg
.\bootstrap-vcpkg.bat
Pop-Location

dart run tool/bootstrap_native.dart windows
python native/windows/build.py --vcpkg C:\vcpkg --windows-sdk 10.0.26100.0
```

Das Rezept prüft die Archivhashes vor der Extraktion und nutzt den
vcpkg-Stand aus `vcpkg.json`. Der Stand enthält OpenSSL 3.6.5#2,
Zlib 1.3.2#2, SQLite 3.53.4#2 und gperf 3.3#1. OpenSSL und Zlib werden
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
python native/smoke_abi.py --tdlib "$nativeBin/tdjson.dll" --sodium "$nativeBin/libsodium.dll" --zstd "$nativeBin/zstd.dll" --sqlite "$nativeBin/sqlite3.dll"
```

Der ABI-Test verwendet bei TDLib nur synchrone lokale Optionen und öffnet
keine Session. Windows-Build, App-Paketierung und Lauf auf einem frischen
Standardbenutzerkonto stehen aus.
