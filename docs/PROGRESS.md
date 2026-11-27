# Tevelum Implementierungsstand

Stand 27. November 2026. [MASTERPLAN.md](../MASTERPLAN.md) legt den MVP-Umfang fest.

| Phase | Status |
|---|---|
| 0a Machbarkeit | Linux-Toolchain, Geräteanforderungen, Lizenzquellen und Telegram-Bedingungen erfasst. Die Phase ist in [feasibility.md](feasibility.md) dokumentiert. |
| 0b Native Basis | Flutter-Runner für Android, iOS/iPadOS und Windows erzeugt. Gepinnte native Buildrezepte für Android, iOS und Windows. TDLib, libsodium und Zstd aus den gepinnten Quellen gebaut und ihre lokalen ABIs auf Linux geprüft. Vollständige native Zielpakete und Neustartprüfungen stehen aus. |
| 1 Fundament | Flutter-Shell mit Navigation nach Fensterbreite und einem Dialog für die Tresorerstellung und Wiederherstellung. Die Plattform-Buildjobs prüfen Android Debug, iOS ohne Signatur und Windows Release. Bash und Linux prüfen den Core. |
| 2a TVL und Recovery | Header, Recordgrenzen, Domaintrennung, Passwort-Wrapper, TVR1 und Manifestvalidierung implementiert. |
| 2b Offline-Durchstich | Dart schreibt Mehrfragmentarchive mit Raw und Zstd. Dart und der unabhängige Python-Decoder stellen die Testdatei bytegleich wieder her. Der Linux-Dateidienst veröffentlicht geprüfte Ausgaben ohne Überschreiben. Windows-Dateiadapter und native Streaming-Quellen für Android SAF sowie iOS/iPadOS vorhanden. Mobile Provider können verifizierte Ausgaben im privaten Cache vorbereiten. Der mobile Pfad prüft den freien Cache und exportiert geprüfte Ergebnisse erst auf ausdrückliche Aktion. Windows-Laufzeittests und mobile Geräteprüfungen stehen aus. |
| 3a Telegram-Auth | Lazy TDLib-FFI, Profil- und Authlogik mit Tests gegen simulierte Schnittstellen. Ein synthetischer C-Shim prüft die FFI-Aufrufe. Die App verdrahtet Einrichtung, Kaltstart, Login und Logout. Die nativen Adapter für Keychain, Keystore und DPAPI benötigen Geräte- und Neustart-Nachweise. Live-Telegram bleibt standardmäßig deaktiviert. |
| 3b–3c | TDLib-Transport für private Foren, Themen und TVL-Dokumente, verschlüsseltes Uploadjournal und Wiederaufnahme mit Hashprüfung implementiert. Ein Upload-Worker verbindet Journal, Kryptografie und TDLib-Transport über Isolates. Bestätigt abgewiesene Uploads erhalten eine dauerhafte Wartefrist. Ein unklarer Sendestatus wird ausschließlich abgeglichen. Windows kann Uploads im gewählten Thema starten und gespeicherte Jobs nach Neustart fortsetzen. Der Downloadworker prüft Telegram-Manifest und Fragmente vor dem expliziten mobilen oder Windows-Export. Mobile Uploads lesen ohne vollständige Quellkopie und verlangen nach einem Neustart eine neue, per Hash geprüfte Dateiauswahl. Reale Kontotests stehen aus. |
| 4 | Verschlüsselter SQLite-Katalog für lokale Ordner, Datei-Metadaten und Unicode-Präfixsuche. Lokale Ordner und Suche sind in der App angebunden. Die bestätigte Telegram-Gruppe wird kontogebunden gespeichert. Themen können im Einstellungsdialog verwaltet werden. Lokale Ordner können angelegt, umbenannt, verschoben und gelöscht werden. Der Online-Dialog authentifiziert Manifestnamen seitenweise und zeigt konkurrierende Versionen. Ein persistenter Remote-Katalog und vollständige Dateiverwaltung stehen aus. |
| 5 | Snapshot-Validierung, Konflikterkennung und Save/Load-Dienst mit SQLite-Revisionsabgleich implementiert. Ein themengebundener Telegram-Backupadapter ist vorhanden. Eine private verschlüsselte Vorsicherung und eine Worker-Anbindung an Katalog und Telegram sind vorbereitet. Im bestätigten _backend-Thema bietet die App Verlauf, Save und Load mit Konflikt- und Dirty-Bestätigung. Automatische Backend-Erkennung bleibt offen. |
| 6–7 | Mobile Dateipfade, Leistungsnachweise, Geräteprüfungen und Release-Abnahme stehen aus. |

## Toolchain und Prüfung

Flutter 3.41.6 (`db50e20168db8fee486b9abf32fc912de3bc5b6a`) mit Dart 3.11.4 ist der vorläufige SDK-Pin. Der Linux-Executor verwendet eine anhand des Registry-Digests geprüfte Flutter-SDK-Kopie aus dem Image `instrumentisto/flutter:3.41.6`, da die direkten Flutter-Download-Endpunkte im Executor nicht erreichbar waren. Die Dart-Core-Prüfung begann separat mit Dart 3.10.8 aus dem offiziellen `dart:3.10.8-sdk`-Image. Die CI lädt die gepinnte Flutter-Revision direkt aus dem offiziellen Repository.

- `cd packages/tvl_core && dart pub get --enforce-lockfile && dart analyze && dart test` prüft Format und Recovery einschließlich realer libsodium-Aufrufe unter Linux.
- `python3 -m unittest discover -s test_vectors -v` prüft den unabhängigen Decoder unter Linux. Alle 13 Tests bestanden, einschließlich bytegleicher Wiederherstellung, falschem Recovery-Code und beschädigten Fragmenten.
- `dart run tool/local_roundtrip.dart` erzeugte unter Linux ein synthetisches Dart-Archiv mit mehreren Fragmenten und gemischter Kompression. Dart und der Python-Decoder stellten die 3 MiB unabhängig bytegleich wieder her.
- `flutter test test/files test/catalog` prüft den Linux-Dateidienst und SQLite-Katalog, darunter sichere Veröffentlichung bei konkurrierenden Zieloperationen und Schreibschutz bei einem falschen Tresorschlüssel.
- `native/smoke_abi.py` prüfte TDLib 1.8.71 am gepinnten Commit, libsodium 1.0.22, Zstd 1.6.0 und System-SQLite 3.46.1 auf Linux. `strace -f -e trace=network` erfasste keine Netzwerk-Systemaufrufe.
- `dart run tool/bench.dart 1024 3` führte drei reproduzierbare 1-GiB-Verschlüsselungen je Datenart aus. Die Messung verwendet einen verwerfenden Sink und erfasst damit den Codec ohne Dateisystem- oder Netzlaufzeit. [Zwischenergebnisse](BENCHMARKS.md)
- `flutter pub get --enforce-lockfile && flutter analyze && flutter test` prüft das Flutter-Projekt, einschließlich der simulierten Telegram-Lebenszyklen. Einzelne Auth- und Profiltests wurden bereits auf Flutter 3.41.6 ausgeführt.

## Abnahme und externe Voraussetzungen

PR #3 bis #8 bestanden die Flutter-Buildjobs für Android Debug, iOS unsigned und Windows x64 Release. Die Jobs bauen die Runner ohne die vollständigen Projektversionen der nativen Bibliotheken. Vollständige Zielpakete und Geräteprotokolle für Android, iPhone, iPad und Windows fehlen. Der Windows-Speicheradapter wurde unter Linux für x64 querkompiliert. DPAPI, Android Keystore und iOS Keychain müssen auf den Zielplattformen nach einem Prozessneustart geprüft werden. Das Telegram-Live-Gate ist offen. Der Masterplan verlangt eine dokumentierte Zulässigkeitsentscheidung vor Tests mit einem echten Konto. Bis dahin werden FFI, Auth und Transport ohne Telegram-Konto und Netzwerkzugriff auf Telegram geprüft. Ein produktiver Build darf die Buildoption `TEVELUM_TELEGRAM_LIVE_APPROVED` erst entsprechend der dokumentierten Freigabe aktivieren.

Die nächsten unabhängigen Schritte sind die Prüfung der nativen Zielpakete, die dauerhafte Remote-Katalogisierung und die Geräteabnahme der eingebundenen Datei- und Backuppfade.
