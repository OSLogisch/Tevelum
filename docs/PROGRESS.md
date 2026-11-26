# Tevelum Implementierungsstand

Stand 26. November 2026. [MASTERPLAN.md](../MASTERPLAN.md) legt den MVP-Umfang fest.

| Phase | Status |
|---|---|
| 0a Machbarkeit | Linux-Toolchain, Geräteanforderungen, Lizenzquellen und Telegram-Bedingungen erfasst. Die Phase ist in [feasibility.md](feasibility.md) dokumentiert. |
| 0b Native Basis | Flutter-Runner für Android, iOS/iPadOS und Windows erzeugt. Archiv-Pins, Lizenztexte und SHA-256-Prüfung für TDLib, libsodium und Zstd verfügbar. Gepackte Bibliotheken, native Secret Stores und Neustart-Smokes stehen aus. |
| 1 Fundament | Flutter-Shell mit lokalen Einstiegsaktionen, heller und dunkler Darstellung, Navigation nach Fensterbreite und Linux-CI vorbereitet. Die Aktionen zur Tresorerstellung und Recovery brauchen noch die Verdrahtung. |
| 2a TVL und Recovery | Header, Recordgrenzen, Domaintrennung, Passwort-Wrapper, TVR1 und Manifestvalidierung implementiert. |
| 2b Offline-Durchstich | Dart schreibt Mehrfragmentarchive mit Raw und Zstd. Dart und der unabhängige Python-Decoder stellen die Testdatei bytegleich wieder her. Die App braucht noch die nativen Dateiprovider mit sicherer Zielveröffentlichung. |
| 3a Telegram-Auth | Lazy TDLib-FFI, Profil- und Authlogik mit Tests gegen simulierte Schnittstellen. Ein synthetischer C-Shim prüft die FFI-Aufrufe. Die native Speicherung, App-Anbindung und echte Session-Wiederöffnung bleiben offen. |
| 3b–7 | Telegram-Dokumenttransport, Transferjournal, Katalog, Baum und Backups, Geräte- und Release-Abnahme stehen aus. |

## Toolchain und Prüfung

Flutter 3.41.6 (`db50e20168db8fee486b9abf32fc912de3bc5b6a`) mit Dart 3.11.4 ist der vorläufige SDK-Pin. Der Linux-Executor verwendet eine anhand des Registry-Digests geprüfte Flutter-SDK-Kopie aus dem Image `instrumentisto/flutter:3.41.6`, da die direkten Flutter-Download-Endpunkte im Executor nicht erreichbar waren. Die Dart-Core-Prüfung begann separat mit Dart 3.10.8 aus dem offiziellen `dart:3.10.8-sdk`-Image. Die CI lädt die gepinnte Flutter-Revision direkt aus dem offiziellen Repository.

- `cd packages/tvl_core && dart pub get --enforce-lockfile && dart analyze && dart test` prüft Format und Recovery einschließlich realer libsodium-Aufrufe unter Linux.
- `python3 -m unittest discover -s test_vectors -v` prüft den unabhängigen Decoder unter Linux. Alle 13 Tests bestanden, einschließlich bytegleicher Wiederherstellung, falschem Recovery-Code und beschädigten Fragmenten.
- `dart run tool/local_roundtrip.dart` erzeugte unter Linux ein synthetisches Dart-Archiv mit mehreren Fragmenten und gemischter Kompression. Dart und der Python-Decoder stellten die 3 MiB unabhängig bytegleich wieder her.
- `flutter pub get --enforce-lockfile && flutter analyze && flutter test` prüft das Flutter-Projekt, einschließlich der simulierten Telegram-Lebenszyklen. Einzelne Auth- und Profiltests wurden bereits auf Flutter 3.41.6 ausgeführt.

## Abnahme und externe Voraussetzungen

Für Android, iPhone, iPad und Windows fehlen noch Plattform-Builds, native Schutz-Smokes und Gerätetests. Das Telegram-Live-Gate ist offen. Der Masterplan verlangt eine dokumentierte Zulässigkeitsentscheidung vor Tests mit einem echten Konto. Bis dahin werden FFI, Auth und Transport ohne Telegram-Konto und Netzwerkzugriff auf Telegram geprüft.

Als Nächstes wird der verifizierte TVL-Kern mit den nativen Dateiprovidern und der Flutter-Oberfläche verbunden. Native Bibliotheken und Secret Stores müssen in den Zielplattformpaketen überprüft werden.
