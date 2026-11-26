# Native Quellarchive

`dart run tool/bootstrap_native.dart <android|ios|windows>` liest
`sources.lock.json` und lädt die für das Ziel gepinnten Archive per HTTPS.
Dafür muss `curl` verfügbar sein, unter Windows als `curl.exe`. Jedes Archiv
wird nach Dateigröße und SHA-256 geprüft und erst danach unter
`build/native/archives/<sha256>/` abgelegt. Bereits vorhandene Archive werden
bei jedem Lauf erneut geprüft. Nach einer gemeldeten Abweichung die betroffene
Cache-Datei entfernen und den Bootstrap neu ausführen.

| Ziel | Native Ausgabe für die spätere Paketierung |
| --- | --- |
| Android | Shared Libraries für arm64-v8a und x86_64. Die Release-Buildmatrix prüft ABI und 16-KiB-Seitenkompatibilität. |
| iOS und iPadOS | Gemeinsame iOS-Ausgabe für arm64-Geräte. Simulator-Slices erfordern einen eigenen Build. |
| Windows | x64-DLLs im Release-Verzeichnis der App. |

Der Bootstrap endet mit der Quellprüfung. Extraktion, Kompilierung, Einbindung
und Startprüfung der nativen Artefakte stehen aus. Die exakten transitiven
Buildabhängigkeiten und Compilerstände werden mit den jeweiligen Buildrezepten
erfasst. SQLite wird separat über das Dart-Binding und dessen native Bibliothek
integriert. Die Bereitstellung der Archive erfordert keinen Telegram-Login.

TDLib-Archiv und TDLib-Schema stammen aus dem im Lock angegebenen Commit.
Der TDLib-Hash basiert auf dem archivierten Commit-Abbild. Die Hashes der beiden
getaggten Release-Archive wurden mit den in den Release-Assets veröffentlichten
SHA-256-Werten abgeglichen. Die Lizenztexte basieren auf denselben Archiven und
liegen in `licenses/`. [TDLib](https://github.com/tdlib/td/tree/1b9efe84d6e9a2e2f6eadeeea32b0726d2b8c25d) · [libsodium](https://github.com/jedisct1/libsodium/releases/tag/1.0.22-RELEASE) · [Zstd](https://github.com/meta/zstd/releases/tag/v1.6.0)
