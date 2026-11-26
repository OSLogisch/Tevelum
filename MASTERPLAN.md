# Tevelum – Masterplan

**Stand:** 26. November 2026
**Projekt:** Tevelum · Telegram + Velum · *Your cloud. Your keys.*
**Grundprinzip:** Private, Encrypted, Local-first
**Geltungsbereich:** Architektur, TVL-v1-Standard und Abnahme für iOS, iPadOS, Android und Windows.

## 1. Executive Summary

Tevelum ist ein unabhängiger, verschlüsselter Dateimanager. Dateien lassen sich **ab dem ersten Start vollständig offline** verschlüsseln, prüfen und wiederherstellen. Wer Telegram als Transport verwenden möchte, verbindet seinen persönlichen Account direkt über die offizielle TDLib. Tevelum benötigt keinen eigenen Server.

| Sicherheitsbereich | Wofür er zuständig ist | Was ihn entsperrt |
|---|---|---|
| Lokale App-Sperre | Zugriff auf die Oberfläche und geschützte lokale Schlüssel | Optional die vom Betriebssystem geprüfte Geräte-PIN, der Gerätecode, Face ID, Fingerabdruck oder ein nachgewiesener Windows-Hello-Pfad |
| Telegram-Session | Autorisierter MTProto-Zugriff auf das persönliche Telegram-Konto | Bei Erstanmeldung Telegram-Anmeldeverfahren, anschließend die lokal verschlüsselte TDLib-Datenbank mit eigenem Zufallsschlüssel |
| TVL-Tresor | Verschlüsselung und Wiederherstellung von Dateien, Metadaten und Ordner-Backups | TVL-Passwort mit lokalem Wrapper, Wiederherstellungsschlüssel oder ausdrücklich eingerichteter gerätegebundener Schnellzugriff |

Der TDLib-Datenbankschlüssel wird unabhängig zufällig erzeugt und im nativen Secure Storage geschützt. Ein Telegram-Login entsperrt keine TVL-Datei. Ein TVL-Wiederherstellungsschlüssel eröffnet keine Telegram-Session.

Die technische Machbarkeit der Anmeldung ist auf allen vier Zielplattformen durch TDLib und die jeweiligen Betriebssystem-APIs grundsätzlich gegeben. Die konkrete Kombination aus gepinnten Bibliotheken, OS-Version, Signierung und Geräteschutz benötigt einen praktischen Nachweis. Die Zulässigkeit des spezialisierten Speicherclients ist ein eigener Entscheidungspunkt für den Live-Betrieb. Die Entwicklung des lokalen Kerns ist davon unabhängig.

## 2. Projektvision und Repository-Stand

Der Nutzer sieht Originaldateien und seine Ordnerstruktur. Verschlüsselte Fragmente bleiben ein Implementierungsdetail. Bei Verlust seiner lokalen Datenbank kann er Dateien aus vollständigen TVL-Dokumenten und seinem Recovery-Schlüssel wiederherstellen. Das funktioniert auch von USB oder Festplatte aus. Für einen erneuten Zugriff auf die Telegram-Gruppe benötigt er zusätzlich Zugang zu seinem Telegram-Konto.

Das Repository liegt unter `/workspace/Tevelum`, Branch `work`, Ausgangscommit `b69b43c`. Vor Erstellung dieses Plans war der Arbeitsbaum sauber und enthielt nur `README.md`. Es gab keine `AGENTS.md`, Anwendung, Lizenz oder CI-Konfiguration. Die geprüfte Umgebung ist Linux x86-64. Git und Java waren verfügbar. Flutter, Dart, CMake, Clang, `adb` und Xcode waren bei der Umgebungsprüfung nicht im `PATH`. Native Builds und Gerätetests stehen aus.

## 3. Verbindliche Anforderungen

| Einstufung | Funktionsumfang |
|---|---|
| Pflicht | Offline-TVL-Verarbeitung, portables Recovery, verschlüsselte Dateiinhalte und Metadaten, streambasierte Transfers, SQLite-Katalog, virtuelle Ordner, Suche, zwei manuelle Betriebsmodi, vier Zielplattformen |
| Pflicht für Telegram | Direkter TDLib-Client, private lokale API-Konfiguration, Telefonnummer, Bestätigungscode, Telegram-2FA, verschlüsselte lokale Session, automatisches Wiederöffnen bestehender Session, Abmeldung, private Forengruppe, Themen- und Dokumentverwaltung |
| Optional nach Nachweis | QR-Login, lokales Entsperren durch OS-PIN oder Biometrie, neue private Gruppe anlegen, Share Sheet, Rasteransicht |
| Spätere Erweiterung | Öffentliches Recovery-CLI, macOS und Linux. Ein unabhängiger headless Decoder gehört bereits zur Formatabnahme |
| Außerhalb des MVP | Tevelum-Account, Authentifizierungsserver, OAuth-Backend, Bot-API, eigene Cloud, automatische Ordnersynchronisierung, permanente Hintergrundtransfers, Fotobackup, Streaming, Netzlaufwerk, öffentliche Freigaben, Kollaboration, Mehrbenutzerverwaltung, Abos, Werbung, KI, Analytics, komplexe Dateiversionierung und Deduplizierung |

Die Prioritäten lauten Datensicherheit, Zuverlässigkeit, Einfachheit, Performance, Energieeffizienz, Plattformunabhängigkeit, Wartbarkeit, Erweiterbarkeit und Ressourcenverbrauch. Der Betrieb setzt weder Premium noch kostenpflichtige APIs voraus. Telegram bietet Tevelum keine garantierte Kapazität, Verfügbarkeit, Aufbewahrung oder Wiederherstellung gelöschter Inhalte.

## 4. Architektur, Einstiegspunkte und Schnittstellen

Die Flutter-App öffnet zuerst eine lokale Oberfläche. Beim Erststart bietet sie **„Lokalen Tresor erstellen“**, **„Tresor wiederherstellen“** und **„Telegram verbinden“** an. Ein Verbindungsfehler darf den Zugriff auf lokale Funktionen nicht verdecken.

| Komponente | Vertrag |
|---|---|
| `TvlCodec` | Arbeitet mit Bytequellen, Schlüsseln und Senken. Kennt weder Flutter noch Netzwerk, TDLib, Session oder Telegram-Credentials |
| `KeyVault` | Erstellt und entsperrt TVL-Tresore, verwaltet Passwort-Wrapper und Recovery, liefert kurzlebige Schlüsselhandles |
| `DeviceSecretStore` | Erzeugt oder schützt lokale Schlüsseldatensätze unter getrennten Namensräumen und setzt die gewählte OS-Zugriffsregel durch |
| `TelegramProfileStore` | Verwaltet pro lokaler Profil-ID die API-Konfiguration, den Verweis auf den TDLib-Datenbankschlüssel und das private Sessionverzeichnis. Bietet keinen Sessionexport |
| `TelegramAuthController` | Startet und schließt TDLib, verarbeitet Autorisierungszustände und kurzlebige Benutzereingaben, öffnet bestehende Sessions und koordiniert Logout |
| `StorageTransport` | Listet Gruppen, Themen und Dokumente, liefert Updates, sendet, lädt und löscht Dokumente. Externe Änderungen werden als Ereignisse gemeldet |
| `DocumentSource` / `DocumentTarget` | Beschreibt Streaming, Wiederöffnung, Seek und Commit-Fähigkeiten des lokalen Dateiproviders |
| `CatalogRepository` | SQLite-Transaktionen für Baum, Katalog, Suche, Journal, Snapshots und Einstellungen |
| `TransferCoordinator` / `BackupService` | Führen bestätigte Transfers und manuelle Sicherungen aus. Sie wechseln erst nach erfolgreicher Prüfung in einen Erfolgszustand |

Ein lokaler Arbeitsbereich ist ohne Telegram-Profil verwendbar. Bei einem bewusst verbundenen Profil öffnet die App die vorhandene Session nach einer gegebenenfalls aktiven App-Sperre automatisch und asynchron. Eine fehlende Verbindung lässt die lokale Oberfläche sofort benutzbar. „Offline arbeiten“ überspringt die Initialisierung des Telegram-Adapters vollständig. Dieser Startpfad ist auch mit installiertem, bereits angemeldetem Profil testbar.

Krypto, Kompression und große Dateioperationen laufen außerhalb des UI-Isolates. TDLib erhält einen eigenen Update-Empfänger mit genau einem Dispatcher je Client. Antworten werden über `@extra` korreliert. Die UI erhält typisierte Zustände und Fortschritt. Konstruktorübergabe, Flutter-`Listenable` und Streams reichen aus.

## 5. Technologieentscheidungen und Abhängigkeiten

| Baustein | Entscheidung |
|---|---|
| UI und Sprache | Flutter Stable mit mitgeliefertem Dart. Eine gemeinsame Codebasis, ein iOS-Target für iPhone und iPad, eigene Layout- und Geräteabnahme für beide. Flutter verwendet BSD-3-Clause. [Plattformmatrix](https://docs.flutter.dev/reference/supported-platforms) |
| Telegram | Offizielle TDLib aus `tdlib/td`, Boost Software License 1.0. Schmaler Dart-FFI-Adapter an `tdjson`. Bibliothek und API-Schema aus demselben Commit bauen. [TDLib](https://core.telegram.org/tdlib) · [Upstream](https://github.com/tdlib/td) |
| Krypto | libsodium, ISC, über das Dart-Binding `sodium`, BSD-3-Clause. Secretstream, Generic Hash, Argon2id, AEAD und native Speicherfunktionen im ausgelieferten Build prüfen. [Binding](https://pub.dev/packages/sodium/license) · [libsodium](https://doc.libsodium.org/) |
| Kompression | Offizielles `libzstd`, BSD-Lizenzoption. Begrenzte unabhängige Frames über eine kleine FFI-Oberfläche. [Zstandard](https://github.com/meta/zstd) |
| SQLite | SQLite, Public Domain, mit Dart-Paket `sqlite3`, MIT. Sensible Tevelum-Spalten vor dem Schreiben verschlüsseln. TDLib verwaltet und verschlüsselt ihre eigene Datenbank unabhängig davon. [SQLite](https://sqlite.org/copyright.html) · [Binding](https://pub.dev/packages/sqlite3/license) |
| Secure Storage | `flutter_secure_storage`, BSD-3-Clause, soweit der gepinnte Adapter die erforderliche Schutzklasse tatsächlich durchsetzt. Fehlende Zugriffskontrollen mit kleinen nativen Brücken ergänzen. [Plugin](https://pub.dev/packages/flutter_secure_storage) |
| Dateizugriff | `file_selector`, BSD-3-Clause, für unterstützte Dialoge. Android SAF/`ContentResolver`, Apple Document Picker und koordinierte URLs sowie Windows-Zieloperationen für nachgewiesen speicherbegrenztes Streaming ergänzen. [Plugin](https://pub.dev/packages/file_selector) |
| Build | Git, GitHub Actions, fixierte Runner-Toolchains, Actions auf Commit-SHA. Produktive Telegram-Konfiguration erst zur Laufzeit auf dem Gerät eingeben. [GitHub Actions](https://docs.github.com/en/actions) |

Phase 0 erfasst je Abhängigkeit Revision, Herkunft, Hash, Lizenztext, transitive Bibliotheken, native Mindestversion, Wartungsstand und bekannte Sicherheitsmeldungen. Plattformlisten der Hersteller begründen die Auswahl. Ein gepackter Release-Smoke-Test belegt die konkrete Kompatibilität.

## 6. Vorgesehene Repository-Struktur

```text
MASTERPLAN.md
pubspec.yaml / pubspec.lock
lib/app/                         Start, lokale Sperre, Navigation, Designsystem
lib/features/{files,transfers,settings}/
lib/services/                    Transfers, Katalog, manuelle Backups
lib/adapters/telegram/           Profile, TDLib-FFI, Authzustände, Transport
lib/adapters/platform/           Secure Storage, Geräteschutz, Dateiprovider
lib/adapters/sqlite/             Schema, Migrationen, verschlüsselte Felder
packages/tvl_core/{lib,test}/    Telegram-unabhängiger Codec und Recovery
native/                          gepinnte Quellen, Hashes, ABI-Buildrezepte
android/ ios/ windows/           Plattformprojekte und minimale Brücken
test/                            Auth-, Service-, DB-, Widget- und Fehlertests
integration_test/                Geräte- und ausdrücklich private Live-Tests
test_vectors/                    öffentliche synthetische Testvektoren
tool/                            Bootstrap, Referenzdecoder, Fuzzing, Benchmarks
.github/workflows/               Analyse, Offline-Tests, Buildmatrix
docs/                            Installations-, Recovery- und Prüfprotokolle
```

Die Planung erzeugt ausschließlich `MASTERPLAN.md`. Die übrigen Pfade sind spätere Liefergegenstände. Produktive API-ID, API-Hash, Sessiondateien, private Schlüssel und Signiermaterial gehören in keinen dieser Pfade.

## 7. TVL v1 – normative Formatspezifikation

Ein Byte hat acht Bit. Binäre Ganzzahlen sind unsigned Little Endian. `||` bezeichnet Konkatenation. `H(x)` ist BLAKE2b mit 32 Byte Ausgabelänge. `KH(k,x)` ist keyed BLAKE2b mit 32 Byte Ausgabelänge. Beide verwenden libsodium `crypto_generichash`. ASCII-Literale in Formeln enthalten kein abschließendes NUL. IDs umfassen 16 kryptografisch zufällige Bytes. Ihre Textdarstellung sind 32 kleingeschriebene Hexzeichen in Bytereihenfolge.

### 7.1 Gemeinsamer öffentlicher Header

| Offset | Bytes | Wert |
|---:|---:|---|
| 0 | 4 | Magic `54 56 4c 00` |
| 4 | 1 | Version `1` |
| 5 | 1 | Typ `1` für `.tvlf`, `2` für `.tvlm`, `3` für `.tvlb` |
| 6 | 2 | Headerlänge `56` |
| 8 | 2 | Flags `0` |
| 10 | 1 | Crypto-Suite `1`, libsodium `crypto_secretstream_xchacha20poly1305` |
| 11 | 1 | Reserviert `0` |
| 12 | 16 | Objekt-ID. Manifest und Fragmente teilen die Datei-ID. Jeder Snapshot hat eine eigene ID |
| 28 | 4 | Fragmentnummer `1…999999`, für Manifest und Backup `0` |
| 32 | 24 | Frischer Secretstream-Header aus `init_push` |

Standardnamen sind `<id>_<nummer:06d>.tvlf`, `<id>.tvlm` und `<snapshot-id>.tvlb`. Dateinamen beschleunigen die Suche. Für Identität und Zugehörigkeit gelten authentifizierter Header, Manifest und Containerhash.

### 7.2 Records, Kompression und Authentifizierung

Nach dem Header folgen Records aus `LE32(ciphertext_length) || ciphertext`. Record `i` beginnt bei 0. Seine Additional Data sind `header56 || LE64(i) || LE32(ciphertext_length)`. Der Secretstream-Overhead beträgt 17 Byte je Record. Erlaubt sind `TAG_MESSAGE` und genau ein abschließendes `TAG_FINAL`, unmittelbar gefolgt von EOF.

Die entschlüsselte Recordstruktur lautet `u8 codec || LE32(original_length) || body`. Codec `0` enthält exakt `original_length` Rohbytes. Codec `1` enthält genau einen Zstd-Frame ohne Wörterbuch, mit bekanntem Inhaltsumfang gleich `original_length`, maximal 1 MiB Fenster und ohne weitere oder überspringbare Frames. Der Encoder verwendet Zstd nur bei kleinerem Body. Pro Record gelten `original_length ≤ 1.048.576` und `22 ≤ ciphertext_length ≤ 1.048.598`. Vor Dekompression Authentifizierung, Eingabelänge, Fenster und verbleibendes Ausgabebudget prüfen. Manifest und Backup benutzen ausschließlich Codec `0`.

Die leere Datei besteht aus einem Fragment mit einem leeren Raw-Record und `FINAL`. Sonst sind leere Records unzulässig. Jeder Fragmentstream ist eigenständig. Bei erneuter Verschlüsselung immer einen neuen Stream-Header erzeugen. Angefangene Streamzustände niemals aus Offset und Zähler rekonstruieren. [Secretstream](https://doc.libsodium.org/secret-key_cryptography/secretstream)

### 7.3 Grenzen und Kompatibilität

Höchstens `4.294.967.295` Byte je Fragmentcontainer und `999999` Fragmente je Datei. Manifest und Snapshot sind jeweils auf 64 MiB entschlüsselten JSON-Text begrenzt. Diese Grenzen beschränken die tatsächlich darstellbare Dateigröße. Längen und Summen mit geprüfter 64-Bit-Arithmetik verarbeiten. Vor Allokation begrenzen. Große Manifeste inkrementell lesen oder transaktional stagen.

Unbekannte Versionen, Flags, Suiten, Headerlängen, Typen, Tags und Codecs ergeben `unsupported`. Ungültige Längen, UTF-8, doppelte JSON-Schlüssel, fehlendes `FINAL`, zusätzliche Bytes und inkonsistente Felder ergeben einen kontrollierten Fehler. Weitere Kategorien sind `authenticationFailed`, `missingPart`, `conflict`, `limitExceeded` und `ioFailure`. Quelldokumente bleiben bei Lesefehlern erhalten. Optionale, gefahrlos ignorierbare Erweiterungen gehören ausschließlich in `extensions`. Geänderte Wiederherstellungssemantik verlangt eine neue Formatversion.

### 7.4 Verschlüsseltes Manifest .tvlm

Nutzlast ist UTF-8-JSON ohne BOM. Konkatenation der entschlüsselten Record-Bodys ergibt den JSON-Text. IDs und Hashes sind lowercase Hex, Hashes 64 Zeichen. Byteanzahlen und Telegram-IDs sind Dezimalstrings ohne führende Nullen außer `"0"`. Signierte Chat-IDs dürfen ein Minuszeichen tragen. Kleine Zähler sind JSON-Ganzzahlen. Zeitangaben verwenden UTC `YYYY-MM-DDTHH:mm:ss.sssZ`. Strings enthalten gültige Unicode-Skalarwerte.

| Pflichtfelder | Bedeutung |
|---|---|
| `version`, `id`, `name`, `size`, `mime` | `1`, Datei-ID gleich Header, Original-Basisname, Originalgröße, MIME-String oder `null` |
| `created`, `modified`, `uploaded` | Quelldaten dürfen `null` sein. Upload-Datum ist Pflicht. Bei lokal erzeugten Containern bezeichnet es den Zeitpunkt des Manifestabschlusses |
| `compression` | `raw`, `zstd` oder `mixed`, entsprechend den tatsächlichen Datenrecords |
| `count`, `parts` | Fragmentzahl und geordnetes Array derselben Länge |
| `parts[].n`, `plain`, `stored`, `hash` | Lückenlose Nummer ab 1, Rohgröße, komplette Containergröße, `H(alle TVLF-Bytes)` |
| `contentHash` | `H(Originalbytes)` über die gesamte Datei |

Optional pro Teil `messageId`, optional auf oberster Ebene `extensions`. Sonstige Felder sind in v1 unzulässig. Die Summe der `plain`-Werte muss `size` ergeben. Telegram-Nachrichten-IDs sind verzichtbare Hinweise. Erfolg verlangt passende IDs, Reihenfolge, Größen, Containerhashes, authentifizierte Endtags und Gesamthash. Eine zusätzliche CRC ist entbehrlich.

### 7.5 Verschlüsselter Ordner-Snapshot .tvlb

Pflichtfelder sind `version:1`, `id`, `vault`, `chat`, `device`, `created`, `generation`, `parents`, `folders`, `topics`. `id` entspricht dem Header, `device` ist eine zufällige Installations-ID. `generation` beginnt bei 1 und ist anschließend eins größer als das Maximum der berücksichtigten Eltern. `parents` enthält eindeutige Snapshot-IDs, initial ein leeres Array.

`folders` enthält `id`, `parent` (ID oder `null` für Wurzel), `name`, `order`. `topics` enthält `topic` (Telegram-Themen-ID als Dezimalstring), `parent`, `order`. Sortierwerte sind Ganzzahlen ab 0, Gleichstand wird nach ID aufgelöst. Namen umfassen 1…255 Unicode-Skalarwerte. Maximal 100.000 Einträge insgesamt, maximale Tiefe 256. Eltern müssen vorhanden, IDs eindeutig und der Baum zyklenfrei sein. Fehlende Telegram-Themen bleiben als verwaiste Referenzen erhalten. Einziges optionales Zusatzfeld ist `extensions`. Der Snapshot enthält Baumorganisation. Sessions, Schlüssel, API-Konfiguration und Dateiinhalte sind ausgeschlossen.

## 8. Threat Model

| Risiko | Schutz und verbleibende Grenze |
|---|---|
| Telegram oder Gruppenmitglieder lesen Dokumente | Originalnamen, MIME, Quelldaten und Inhalte vor Upload verschlüsseln. Telegram sieht Konto, Verbindungsdaten, Gruppe, Mitglieder, **Themennamen**, Dokumentgrößen, Sendezeiten und anhand der öffentlichen Datei-ID zusammengehörige Fragmente |
| Sessiondiebstahl | Lokale verschlüsselte TDLib-Datenbank und unabhängiger OS-geschützter Schlüssel. Sessionmaterial weder exportieren noch synchronisieren. Ein gestohlenes autorisiertes Gerät kann Telegram-Zugriff ermöglichen |
| Zugriff mit gestohlenem Recovery-Code | Der Code eröffnet den TVL-Tresor. Bereits exportierte TVLs sind damit lesbar. Die Telegram-Session bleibt unabhängig |
| Manipulation und Austausch | Authentifizierter Header, Secretstream, Manifesthashes und Abschlussprüfung. Fehlende Daten sind ohne unabhängige Kopie nicht reparierbar |
| Replay oder Löschung | Bekannte lokale Stände und konkurrierende Köpfe anzeigen. Ein neues Gerät erkennt einen vollständig zurückgerollten Remote-Bestand ohne Vergleichspunkt nicht zuverlässig |
| Kompromittiertes Endgerät | Native Schlüsselspeicherung, App-Sperre, kurze Handle-Lebensdauer, geschützte Dateien und minimierte Logs. Malware im Benutzerkontext, ein entsperrter Prozess oder Speicherabbilder begrenzen den Schutz |
| Informationsabfluss über Diagnose oder Backup | TDLib-Logging deaktivieren. Keine Rohupdates, OTPs, Passwörter, QR-Links, API-Werte, Telefonnummern, Pfade, Schlüssel oder Sessionverzeichnisse in Logs, Crash Reports, Testartefakten, App-Backups oder Git |
| Kontosperrung oder Schlüsselverlust | Offline vorhandene vollständige TVL-Sätze bleiben mit dem TVL-Schlüssel lesbar. Remote-only-Daten können unerreichbar werden. Ohne nutzbaren TVL-Wrapper, Geräteschlüsselzugriff oder Recovery-Code sind die Inhalte verloren |
| Unsichere Zieldateien | Nur sichere Basisnamen akzeptieren. Absolute Pfade, `..`, reservierte Gerätenamen, Symlinks und Reparse-Point-Ausbrüche abweisen. Überschreiben bestätigen. Dateien niemals automatisch ausführen |

## 9. Schlüsselmanagement, App-Sperre und Recovery

**TVL-Tresor.** `M` besteht aus 32 zufälligen Bytes aus libsodium. `vault` sind die ersten 16 Byte von `KH(M,"TVL1 vault")` als Hex. Der Containerschlüssel ist `KH(M,"TVL1 object" || typeByte || objectId16 || LE32(fragmentNo))`. Diese Domaintrennung bindet Datei, Fragment, Manifest und Backup.

**Lokaler Tevelum-Katalog.** Pro Installation und Arbeitsbereich zufällige 16 Byte `install`. Lokale Schlüssel `KH(M,"TVL1 local" || install || ASCII(label))` ausschließlich für `row` und `search`. Der Offline-Arbeitsbereich lässt sich vor dem Anlegen eines Telegram-Profils erstellen. Spätere Gruppenbindungen ändern den TVL-Schlüssel nicht.

**Telegram-Datenbankschlüssel.** `K_td` besteht aus **separaten 32 CSPRNG-Bytes pro lokalem Telegram-Profil**. Vor erstmaliger Erstellung der TDLib-Datenbank sicher speichern, zurücklesen und dann als `database_encryption_key` übergeben. Ein unterbrochen eingerichtetes Profil anhand des vorhandenen Datensatzes fortsetzen. Bei vorhandener Session und fehlendem Schlüssel niemals still einen neuen Schlüssel einsetzen oder das Verzeichnis überschreiben. Der Nutzer kann ein neues Telegram-Profil anlegen und sich neu autorisieren. TVL-Daten benötigen dabei keine Änderung.

**Passwort-Wrapper.** Byteformat `ASCII("TVK1") || salt16 || nonce24 || ciphertext48`. Argon2id13 über das exakt eingegebene UTF-8-Passwort ohne Normalisierung, zufälliger Salt, `opslimit=3`, `memlimit=67108864`, Ausgabe 32 Byte. `crypto_aead_xchacha20poly1305_ietf` verschlüsselt `M`, AD sind die ersten 44 Wrapperbytes. Passwortwechsel schreibt und prüft einen frischen Wrapper atomar. [Argon2id](https://doc.libsodium.org/password_hashing/default_phf)

**Recovery.** `TVR1-` plus Base64url ohne Padding über `M || first4(H("TVR1" || M))`. Präfix, Länge und Prüfsumme kontrollieren. Offline sichern und durch erneute Eingabe bestätigen. Ein neues Gerät kann damit allein TVL-Dateien entschlüsseln. Alternativ genügen exportierter Passwort-Wrapper und korrektes Passwort. Passwortwechsel widerruft kopierte Recovery-Codes nicht. Bei kompromittiertem `M` ist ein neuer Tresor mit Neuverschlüsselung erforderlich.

**Lokale Sperre.** „PIN“ bezeichnet im MVP die vom Betriebssystem geprüfte Geräte-PIN bzw. den Gerätecode. Dadurch braucht Tevelum keinen eigenen kurzen PIN-Verifier. Biometrie und Gerätecode werden über native Schutzregeln geprüft. Bei aktivierter Sperre darf eine abgebrochene Prüfung weder die Oberfläche freigeben noch geschützte Schlüssel aushändigen. TVL-Schnellentsperrung ist eine separate Opt-in-Entscheidung mit eigenem Keychain-/Keystore-Eintrag. Ein Nutzer kann die App entsperren und den TVL-Tresor weiter geschlossen halten.

Beim Sperren sensible Ansichten verdecken, Jobs an einem sicheren Punkt anhalten, native Handles freigeben und TDLib mittels `close` beenden. Eine App-Sperre widerruft die Telegram-Session nicht. Auf Geräten ohne belegten biometrischen Schlüsselpfad bleibt der TVL-Passwort-/Recovery-Pfad verfügbar. Niemals eine UI-only-Prüfung als kryptografische Schlüsselsperre ausweisen.

## 10. Serverlose Telegram-Authentifizierung und Transport

### 10.1 Lokale Einrichtung

Der Nutzer beschafft seine App-ID und seinen API-Hash für die private Installation und trägt beide in **Settings → Telegram verbinden** ein. Die App validiert die Form lokal und speichert beide Werte im nativen Secure Storage unter einer zufälligen lokalen Profil-ID. Es gibt keine Übermittlung an Tevelum. Der TDLib-Client kommuniziert für die Anmeldung direkt mit Telegram. Ein lokales Profil ist ein Gerätekontext, kein Tevelum-Account. [App-Registrierung](https://core.telegram.org/api/obtaining_api_id)

Keine produktiven Werte in Dart-Konstanten, `.env`-Dateien im Checkout, `--dart-define`, Quellcode, Buildskripten, CI-Secrets für öffentliche Builds, Screenshots oder Beispielkonfigurationen. Derselbe Build muss ohne App-ID starten und offline funktionieren. Eine Änderung der App-Identität erfolgt ausdrücklich über ein neues oder neu eingerichtetes Profil. Bestehende Sessionverzeichnisse bleiben eindeutig gebunden.

Persistente Profildaten umfassen Profil-ID, Secure-Storage-Referenzen, private DB-/Dateiverzeichnisse und die vom Nutzer gewählte Startpräferenz. Telefonnummer, Bestätigungscode, 2FA-Passwort und QR-Link werden nur für den aktuellen Eingabeschritt im Speicher verarbeitet. Die autoritative Session repräsentiert die von TDLib verwaltete verschlüsselte Datenbank. Es gibt kein zusätzliches von Tevelum kopiertes „Session-Token“.

### 10.2 Zustandsmaschine

Der Controller konsumiert `updateAuthorizationState` der gepinnten TDLib-Version. Eingabemasken folgen dem tatsächlich gemeldeten Zustand.

| TDLib-Zustand bzw. Ereignis | Verhalten |
|---|---|
| `authorizationStateWaitTdlibParameters` | Private Verzeichnisse, API-ID, API-Hash und vorhandenen nichtleeren `K_td` per `setTdlibParameters` setzen. Ausschließlich eine Instanz darf dasselbe Profil öffnen |
| `authorizationStateWaitPhoneNumber` | Internationale Telefonnummer an `setAuthenticationPhoneNumber` geben oder auf Nutzerwunsch den unterstützten QR-Pfad starten |
| `authorizationStateWaitCode` | Tatsächlich angekündigten Zustellweg anzeigen. Eingabe an `checkAuthenticationCode`. Erneutes Senden nur bei zugelassenem Zustand und nach angegebener Frist. SMS ist nicht garantiert |
| `authorizationStateWaitPassword` | Telegram-2FA-Passwort einmalig an `checkAuthenticationPassword` geben, danach Eingabe verwerfen. Das TVL-Passwort hat hier keine Funktion |
| `authorizationStateWaitOtherDeviceConfirmation` | Aktuellen TDLib-Link lokal als QR anzeigen. Der Nutzer bestätigt mit einem bereits angemeldeten Telegram-Gerät. Link bei Update ersetzen, bei Ablauf, Sperre oder Abbruch entfernen |
| Zusätzliche E-Mail-, Registrierungs-, Kauf- oder neue Zustände | Unterstützte Eingaben gemäß gepinntem Schema darstellen. Andernfalls konkreten Telegram-Status und Rückkehr zum Offline-Bereich anbieten. Keine automatische Registrierung, Zahlung oder Schleife |
| `authorizationStateReady` | Profil für Online-Funktionen freigeben, Kontoidentität prüfen und Gruppenbindungen dem richtigen Konto zuordnen. Netzwerkverbindung separat anzeigen |
| `LoggingOut`, `Closing`, `Closed` | Neue Online-Aufträge sperren, ausstehende Antworten kontrolliert beenden und Handles erst nach Abschluss freigeben |

Optionaler QR-Login verwendet `requestQrCodeAuthentication` ausschließlich in zulässigen Zuständen. Tevelum rendert den von TDLib gelieferten Link lokal. Auf dem neuen Gerät wird der Code **angezeigt**, daher ist dort für diesen Pfad keine Kameraberechtigung erforderlich. Nach QR-Bestätigung weitere von Telegram verlangte Schritte einschließlich 2FA behandeln. [TDLib-Einstieg](https://core.telegram.org/tdlib/getting-started) · [TDLib-Parameter](https://core.telegram.org/tdlib/docs/classtd_1_1td__api_1_1set_tdlib_parameters.html) · [QR-Anmeldung](https://core.telegram.org/api/qr-login)

### 10.3 Wiederverwendung, Netzverlust und Logout

Beim Kaltstart eines verbundenen Profils dieselben Verzeichnisse und denselben geschützten `K_td` öffnen. `Ready` führt direkt zur vorhandenen Verbindung. Telefonnummer oder Codes erst erfragen, wenn TDLib diese tatsächlich verlangt. Ein gespeichertes `loggedIn=true` ist keine Autorisierungsgrundlage.

Netzausfall, eine vom OS abgebrochene Entsperrung, ein ungültiger DB-Schlüssel und serverseitiger Sessionwiderruf sind unterschiedliche Fehler. Netzverlust löscht keine Session und startet keinen neuen Login. Bei serverseitigem Widerruf Online-Aufträge pausieren und Neuanmeldung anbieten. Der lokale TVL-Kern bleibt nutzbar.

**App schließen** verwendet TDLib `close` und erhält die Session. **Von Telegram abmelden** verwendet `logOut`, wartet auf den abschließenden Zustand und räumt anschließend die lokale Profilsession und ihren Schlüssel auf. Unterbrochenen Logout lokal als ausstehend markieren und beim nächsten erlaubten Online-Start abschließen. Ein ausdrücklich gewähltes **„Nur von diesem Gerät entfernen“** darf offline lokale Schlüssel und Sessionmaterial entfernen. Die UI erklärt dabei, dass der serverseitige Widerruf unbestätigt ist und unter Telegram → Geräte nachgeholt werden kann. Beide Aktionen erhalten TVL-Tresor, Wiederherstellungsschlüssel, Offline-Dateien und virtuelle Organisation. Die API-Konfiguration lässt sich separat vergessen.

### 10.4 Gruppen, Themen und Dokumente

Nur private Supergruppen mit aktivierten Forenthemen auswählen. Öffentliche Gruppen und Kanäle ausfiltern. Vor Bindung Mitglieder, Rechte und Auto-Delete anzeigen. Optional auf ausdrückliche Aktion eine private Forengruppe anlegen. Stabile `(chat_id, topic_id)` verwenden. General-Thema mit dem tatsächlich gepinnten Schema prüfen. Themen paginieren, anlegen, umbenennen, schließen und bei Berechtigung wieder öffnen. Löschen eines Themas mit Hinweis auf betroffene Inhalte bestätigen.

Dokumente ohne sensible Caption, Thumbnail oder Original-MIME senden. Temporäre Sende-ID journalisieren. Erst `updateMessageSendSucceeded` oder ein gleichwertig verifizierter endgültiger Zustand bestätigt den Upload. Wartezeiten bei `429`, `FLOOD_WAIT` und Premium-Beschränkungen persistieren und beachten. Übrige vorübergehende Netzfehler maximal fünfmal mit exponentiellem Backoff und Jitter bis 60 Sekunden wiederholen. Keine Umgehung durch mehrere Accounts, parallele Clients oder Bots. [Telegram File API](https://core.telegram.org/api/files)

### 10.5 Separates Zulässigkeitsrisiko

Die Client-API-Bedingungen verlangen unter anderem grundlegende Telegram-Funktionen, eigene App-Identität, Transparenz und Markentrennung. Für einen reinen Speicherclient ohne Messenger-Funktionen liegt keine belastbare ausdrückliche Freigabe vor. Das ausdrückliche Beispiel „cloud storage sites“ steht in den Bot-Bedingungen. Die private Nutzung und die Wahl von TDLib klären die Auslegung der Client-Bedingungen nicht.

Vor Live-Tests mit echten Konten aktuelle Bedingungen prüfen und Entscheidung mit Geltungsbereich dokumentieren. Bei fortbestehendem Konflikt Klärung durch Telegram oder qualifizierte Prüfung einholen. Währenddessen können Offline-Core, lokale Sperre, verschlüsselte Speicherung, simulierte Anmeldung, UI und ABI-Smokes fortschreiten. Intro und App-Info weisen auf die Telegram-API und die Unabhängigkeit von Tevelum hin. [Client-Bedingungen](https://core.telegram.org/api/terms) · [Allgemeine Bedingungen](https://telegram.org/tos) · [Bot-Bedingungen](https://telegram.org/tos/bot-developers)

## 11. SQLite-Katalog und Cache

TVL-Tresor und lokale Ordnerorganisation haben einen vom Telegram-Login unabhängigen lokalen Arbeitsbereich. Online-Katalogdaten werden zusätzlich nach stabiler Kontoidentität und Chat begrenzt. Ein neu authentifiziertes anderes Konto darf bestehende Gruppenreferenzen nicht übernehmen. TDLib-Datenbank und Tevelum-Katalog liegen in getrennten Verzeichnissen und haben getrennte Schlüsselverantwortung.

| Tabelle | Inhalt und relevante Schlüssel |
|---|---|
| `folders`, `topics` | Ordner-/Themen-ID, Kontext, Eltern-ID, Sortierwert, verschlüsselter Name, Zustand |
| `messages`, `parts` | Nachricht und Thema, Kandidat, Datei-ID, Fragmentnummer, Größe und Prüfstatus. Mehrere Kandidaten je Fragment zulassen |
| `files` | Datei-ID, aktives Manifest, Fingerprint, verschlüsselte Metadaten, Verfügbarkeit und bestätigter Prüfstand |
| `search_terms` | Arbeitsbereich, keyed Tokenhash und Objekt-ID, indexiert für Präfixsuche |
| `jobs`, `job_parts` | Richtung, Zustand, Quell-/Zielreferenz, bestätigte Teile, Frist und nächste Aktion. Sensible Werte verschlüsseln |
| `backups`, `settings`, `cursors` | Snapshot-Eltern, Revision, zuletzt gesicherter Stand, Modus, Backend-Thema, Scanfortschritt. Keine Auth-Secrets |

Sensible Felder als `nonce24 || AEAD(ciphertext+tag)` mit frischer Zufallsnonce und lokalem `row`-Schlüssel speichern. AD ist das UTF-8-JSON-Array `[schemaVersion,table,column,primaryKeyStrings]` ohne Leerraum, mit kanonischen IDs und festen ASCII-Bezeichnern. Suchwörter NFC-normalisieren, kleinschreiben und an Nicht-Buchstaben/-Ziffern trennen. Präfixe bis 16 Zeichen als `KH(searchKey, UTF8(prefix))` indexieren. Längere Kandidaten entschlüsselt nachprüfen. Gleichheit von Tokens und Strukturbeziehungen bleibt lokal erkennbar.

Fremdschlüssel, kurze Transaktionen, ein Writer, begrenzte WAL-Checkpoints. Migration über `PRAGMA user_version`, vorab konsistente SQLite-Sicherung. Cachedefekt und Organisationsdaten getrennt behandeln. Start aus Cache, Seiten zu 50 Nachrichten, aktive Ansichten inkrementell aktualisieren. Nach Offline-Zeit letzte Seiten überlappend lesen. Alte entfernte oder bearbeitete Nachrichten zusätzlich bei Zugriff prüfen. Manueller vollständiger, fortsetzbarer Rebuild lädt regulär nur Nachrichteninformationen und benötigte kleine Manifeste.

## 12. Virtuelle Ordner und Backups

**Local Mode** ist Standard. Virtuelle Ordner enthalten Unterordner und Verweise auf Telegram-Themen. Jedes Thema hat höchstens eine lokale Position. Unzugeordnete Themen erscheinen an der Wurzel. Verschieben im Baum erzeugt nur eine lokale Transaktion. Es entstehen keine Backend-Nachrichten. Dateioperationen auf lokalen TVL-Sätzen sind in beiden Modi möglich.

**Backup Mode** ergänzt zwei manuelle Aktionen. `_backend` beim ersten Save nach Bestätigung auswählen oder erstellen, anschließend per ID binden. Bei verlorener DB anhand gültiger `.tvlb` mit passendem Chat und Tresor erkennen. Bei Mehrdeutigkeit Auswahl verlangen. Einen gleichnamigen fremden Thread niemals automatisch übernehmen.

**Save changes:** Baum und Revision transaktional lesen, Remote-Köpfe aktualisieren und konkurrierende Änderungen anzeigen. Nutzer kann laden oder seinen Stand ausdrücklich als Nachfolger der gesehenen Köpfe sichern. Snapshot senden, endgültige Bestätigung abwarten, erneut lesen und authentifizieren. Nur die tatsächlich gesicherte Revision als sauber markieren.

**Load backup:** Nach Servernachrichtenreihenfolge jüngsten vollständig authentifizierten, schema- und kontextgültigen Stand suchen. Beschädigte übersprungene Einträge anzeigen. Bei unabhängigen Köpfen Auswahl anbieten. Vor jeder Wiederherstellung lokalen verschlüsselten Snapshot atomar schreiben und prüfen. Bei Fehlschlag abbrechen. Überschreiben ungesicherter Änderungen bestätigen. Baum in einer Transaktion ersetzen.

Historie zeigt Generation, kurze Snapshot-ID, Gerät, Zeitpunkt, letzten erfolgreichen Save und ungesicherte Änderungen. Ältere Versionen bleiben auswählbar. Im MVP alle gültigen Remote-Versionen behalten. Damit bleiben mindestens fünf verfügbar, sobald fünf existieren und extern keine entfernt wurden. Lokale Vor-Restore-Sicherungen nur nach ausdrücklicher Bereinigung entfernen. Kein automatischer Sync und kein automatischer Remote-Pruner.

## 13. Datei- und Transferpipeline

**Fragmentlimit.** Standard `1.900.000.000` Byte für den fertigen Container. Effektiver Grenzwert ist das Minimum aus Nutzerwert, v1-Limit, bestätigtem Kontolimit mit 1 MiB Abstand und Scratchbudget. Kostenlose Accounts sind der Default. Höhere Limits nur bei bekanntem Anspruch und aktueller Serverkonfiguration. Pro Raw-Record entstehen maximal 26 Byte Zusatzaufwand, pro Container 56 Byte Header. Kapazität vor dem Lesen berechnen.

**Kompression.** Off schreibt Raw. On versucht Zstd Level 1 je Block und verwendet bei Expansion Raw. Auto überspringt bekannte komprimierte Signaturen wie JPEG, HEIC, MP4, ZIP oder Gzip. Sonst bis zu 64 KiB antesten und ab 5 % Ersparnis weitere Blöcke komprimieren. Stichprobe in den Datenstrom zurückführen. Tatsächlich verwendete Codecs im Manifest zusammenfassen.

**Upload bzw. lokale TVL-Erzeugung**

1. Berechtigungen, konsistente Quelle und freien Platz prüfen. Zufällige Datei-ID erzeugen. Bei Kollision neuen Upload mit frischer ID beginnen.
2. Quelle blockweise lesen, hashen, optional komprimieren und verschlüsseln. Je Job ein verschlüsseltes Fragment im Scratchbereich. Rohabschnittshashes zur Wiederaufnahme journalisieren.
3. Lokal das fertige Fragment am gewählten Ausgabeort abschließen oder online als Dokument senden. Endgültigen Erfolg journalisieren. Scratch erst nach Commit und Freigabe durch TDLib entfernen.
4. Erst nach Bestätigung aller Teile das verschlüsselte Manifest veröffentlichen. Abgebrochene Uploads ohne Manifest sind unvollständig. Verwaiste Teile nur nach aktuellem Manifestabgleich und ausdrücklicher Bestätigung entfernen.
5. Nach Crash unklare Sendebestätigungen anhand des Remote-Bestands auflösen. Bei Resume Quelle wieder öffnen und bereits verarbeitete Abschnitte prüfen. Bei geänderter Quelle nichts mischen.

**Download bzw. lokale Wiederherstellung**

1. Manifest authentifizieren, Teile nach ID und Nummer suchen. Bei umbenannten Dokumenten Header im expliziten Tiefenscan prüfen. Zusätzliche Downloadkosten anzeigen.
2. Identische Duplikate einmal verwenden. Abweichende Kandidaten müssen den manifestgebundenen Hash erfüllen. Konfligierende gültige Manifeste separat anzeigen. Fremde Telegram-Dokumente standardmäßig ausblenden.
3. In Manifestreihenfolge je ein Fragment lesen, authentifizieren, begrenzt dekomprimieren und in das unveröffentlichte Ziel schreiben. Nach jedem geprüften Fragment Checkpoint setzen. Einen vorhandenen Zielpräfix vor Fortsetzung prüfen.
4. Erst nach vollständiger Größen- und Hashprüfung, Flush und Close final veröffentlichen. Bei Providern ohne sicheren Commit kontrolliert lokal wiederherstellen und anschließend explizit exportieren. Zusätzlichen Platzbedarf vorher anzeigen.
5. „Teile gefunden“, „unvollständig“, „verifiziert“, „Konflikt“ und „unbekanntes Format“ unterscheiden. Eine normale Dateiliste zeigt eine Zeile je logischer Datei.

Eine 100-GB-Datei benötigt im regulären Wiederherstellungspfad Platz für das Endergebnis plus ein Fragment. Ein Provider, der zwangsweise die gesamte Quelle kopiert, erfüllt den Großdateipfad nicht.

**Transferzustände:** `queued → preparing → transferring → confirming → committing → done`, zusätzlich `paused`, `waitingUntil`, `needsSource`, `failed`, `cancelled`. Nach Crash zunächst `confirming` und `committing` abgleichen. Abbruch räumt eigene temporäre Dateien auf. Datei-Löschen entfernt nach Bestätigung zuerst den aktiven Manifeststand und anschließend eindeutig zugehörige Teile. Teilfehler journalisieren. Datei-Umbenennen ersetzt bei vorhandener Berechtigung das bestätigte Manifest durch ein frisch verschlüsseltes Manifest derselben Datei. Vor und nach Änderung auf konkurrierende Stände prüfen.

## 14. UI/UX und Designsystem

**Files** zeigt lokalen Arbeitsbereich, virtuelle Ordner, Themen, Breadcrumbs, Suche, Sortierung, Mehrfachauswahl und Dateidetails. „Lokale Datei verschlüsseln“ und „TVL-Datei wiederherstellen“ sind bei Erststart und im Flugmodus erreichbar. Telegram-Aktionen zeigen bei fehlendem Profil gezielt „Telegram verbinden“. Das globale Onboarding darf keine Anmeldung erzwingen.

**Transfers** zeigt aktive und wartende Jobs, bestätigte Bytes, aktuelle Phase, Geschwindigkeit und belastbare Restzeit. Netzverlust, App-Sperre, fehlende Quelle, abgelaufene Telegram-Session und unzureichender Zielspeicher erhalten eigene Zustände mit passender Aktion.

**Settings** gliedert sich in „Lokale App-Sperre“, „TVL-Tresor und Wiederherstellung“, „Telegram-Verbindung“, „Speichergruppe und Backups“, „Übertragungen“, „Darstellung“ und „Cache“. Die Telegram-Verbindung zeigt Konto, Profilzustand, optionale QR-Anmeldung und Logout. Die Backup-Sektion enthält `Save changes`, `Load backup`, Historie und Dirty-Status. Die Recovery-Ansicht erläutert ausdrücklich, dass der TVL-Code ausschließlich Dateizugriff ermöglicht.

**Design:** Light `#F7F8FC`, `#FFFFFF`, `#172039`, `#4057AD`, `#6952A3`. Dark `#101420`, `#1A2131`, `#EEF1FA`, `#A9B8FF`, `#C5B0FF`. Die Farben stehen jeweils für Hintergrund, Oberfläche, Text, Primärfarbe und Akzent. Abstände 4/8/12/16/24/32, Radien 8/12, Inter mit System-Fallback, Schriftgrößen 14/16/24. Übergänge 120–180 ms und reduzierte Bewegung respektieren. Fokus, Auswahl, Hover, Sperre, Offline-, Leer- und Fehlerzustände über Text und Symbol kenntlich machen.

Unter 720 logischen Pixeln Bottom-Navigation, ab 720 Navigation Rail, ab 1000 Sidebar mit Baum. iPad Split View richtet sich nach verfügbarer Breite. Windows unterstützt Drag-and-Drop, Kontextmenüs, Tab, Pfeiltasten, Enter, F2, Delete mit Bestätigung und `Ctrl+F`. Mobile mit nativer Dateiauswahl, mindestens 48 logischen Pixeln Touchfläche, Screenreader-Texten, 200 % Schriftgröße und mindestens 4,5:1 Normaltextkontrast.

## 15. Performance und Energie

Standardmäßig ein aktiver Transfer. Desktop optional zwei bei ausreichendem Scratchbudget, mobil im MVP einer. Fortschritt maximal viermal pro Sekunde aktualisieren. Pro Worker begrenzte Eingabe-, Lookahead- und native Codec-Puffer. Keine periodischen Gesamtscans, verpflichtende Telemetrie oder permanenten Hintergrundprozesse. Bei thermischer Belastung Auto-Kompression reduzieren oder an Fragmentgrenzen pausieren. Ein reiner Offline-Start öffnet keinen TDLib-Client und benötigt keine Netzwerk-Wakeups.

Benchmarks mit benanntem Gerät, OS, ABI, Toolchain, freiem Platz und Fragmentlimit protokollieren. Je drei Durchläufe mit deterministischen komprimierbaren und pseudorandom 1-/10-GiB-Quellen. Separater 100-GB-Langtest mit wiederöffnbarer Quelle und Streaming-Senke, ergänzt um realen Provider-Test. Codec und Netz getrennt messen.

Ziele sind unter 16 MiB zusätzlicher RAM-Anstieg von 1 auf 10 GiB, Worker-RSS-Zuwachs unter 64 MiB außerhalb der KDF, stationärer Scratchbedarf höchstens ein Fragment plus 16 MiB einschließlich TDLib-Cache. Bei 10.000 Katalogeinträgen erste lokale Seite auf benanntem Referenzgerät unter 300 ms. p95-Framezeit beim Scrollen unter 16,7 ms auf 60-Hz-Gerät. Diese Werte sind Messziele und keine bereits nachgewiesenen Leistungen.

## 16. Plattformmachbarkeit und Builds

| Plattform | Lokale Authentifizierung und Speicherung | Verbindlicher praktischer Nachweis |
|---|---|---|
| iOS | TDLib als gepinnte native Bibliothek. `K_td` und private API-Konfiguration in gerätegebundener, nicht synchronisierender Keychain. Für optionalen Gerätecode/Face ID/Touch ID geeignete `SecAccessControl`-Regel am Schlüsseldatensatz, bei Biometrie-only Bindung an aktuellen Satz. Private TDLib-Verzeichnisse mit Data Protection und Backup-Ausschluss | Signiertes iPhone, Neustart, gesperrtes Gerät, erlaubte/abgebrochene Authentifizierung, geänderte Biometrie, Session-Reuse und Betrieb ohne Netz. [Apple Keychain](https://developer.apple.com/documentation/localauthentication/accessing-keychain-items-with-face-id-or-touch-id) |
| iPadOS | Derselbe native Authpfad wie iOS. Gerätemodell bestimmt Face ID oder Touch ID. QR-Link lokal rendern und von einem bereits autorisierten Gerät bestätigen | Eigenes iPad, Split View, Hintergrundwechsel während Code-/QR-Eingabe, Sperre und Wiederöffnung einer vorhandenen Session |
| Android | Zufälligen `K_td` mit einem nicht exportierbaren Android-Keystore-Schlüssel schützen. Nur verschlüsselten Schlüsselblob im privaten, backup-ausgeschlossenen Bereich ablegen. Für optionale App-Sperre authentifizierungsgebundene Schlüsselverwendung mit unterstützter starker Biometrie oder Geräte-PIN. OS-/API-Level-Unterschiede prüfen | Physisches arm64-Gerät, Neustart, Geräte-PIN, Fingerabdruck, Schlüsselinvalidierung, App-Backup-/Transferausschluss und Abbruch bei gesperrtem Keystore. [Android Keystore](https://developer.android.com/privacy-and-security/keystore) |
| Windows | TDLib-DLL x64. `K_td` und API-Konfiguration über benutzergebundenen nativen Secret Store bzw. DPAPI im Benutzerkontext schützen, Dateien im privaten lokalen App-Verzeichnis mit Benutzer-ACL. Kein Roaming- oder bewusst synchronisierter Speicherort. DPAPI allein verlangt nicht bei jedem Zugriff Windows Hello | Frischer Standardbenutzer, erneuter Start im selben Konto, Zugriffsversuch aus anderem Konto. Hello-PIN/Biometrie nur als geschützte Schlüsselentsperrung anbieten, wenn Bindung **und** tatsächliche Schlüsseloperation im Release verifiziert sind. Sonst optionale Hello-Funktion deaktiviert lassen. [Microsoft DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata) |

**Grenze des Schutzversprechens:** Tevelum legt seine persistente Session ausschließlich lokal und verschlüsselt ab. Für die Benutzung muss TDLib Schlüsselmaterial im Prozess verarbeiten. Telegram selbst verwaltet serverseitig die Geräteautorisierung. Tevelum kann systemweite Speicherabbilder, administrativen Zugriff oder vom Nutzer erstellte vollständige Datenträgerkopien nicht kontrollieren.

**Buildvertrag:** Flutter-Revision, Dart, JDK/Gradle/AGP/NDK, Compiler, CMake, Xcode und Windows-SDK nach erfolgreicher Matrix gemeinsam pinnen. `pubspec.lock` einchecken. `dart run tool/bootstrap_native.dart <plattform>` prüft native Quellen und Hashes. Anschließend `flutter pub get --enforce-lockfile`.

- **Windows:** Windows-Host mit Visual Studio C++ Desktop-Workload. `flutter build windows --release`. Vollständigen Release-Ordner mit EXE, DLLs und `data` als ZIP ausliefern. Auf frischem x64-System ohne Entwicklerwerkzeuge starten. [Windows-Build](https://docs.flutter.dev/deployment/windows)
- **Android:** `flutter build apk --release --split-per-abi`, lokale private Signierung außerhalb Git, Installation mit `adb install -r <apk>`. arm64-Gerät und x86_64-Emulator getrennt prüfen, einschließlich nativer 16-KiB-Seitengrößen-Kompatibilität. [Android-Build](https://docs.flutter.dev/deployment/android)
- **iOS/iPadOS:** macOS und kompatibles Xcode. `flutter build ios --release --no-codesign` für den Buildnachweis. Privat mit eindeutiger Bundle-ID und Personal Team aus `ios/Runner.xcworkspace` installieren. Mit geeigneter Signierung `flutter build ipa --release`. Free Provisioning hat kurze, typischerweise siebentägige Laufzeiten und Capability-/Gerätelimits. SideStore ist ein optionaler IPA-Installationsweg mit Refresh-Anforderungen. Signierung, Update, Keychain-Zugriff und Recovery nach Neuinstallation testen. [Apple Personal Team](https://developer.apple.com/help/account/basics/about-your-developer-account/) · [Flutter iOS](https://docs.flutter.dev/deployment/ios) · [SideStore](https://docs.sidestore.io/)

## 17. Tests und CI

| Testebene | Szenarien und erwartetes Ergebnis |
|---|---|
| Authentifizierung, automatisiert | Fake-TDLib durch Telefonnummer, Code, 2FA und `Ready` führen. Falscher/abgelaufener Code, weitere E-Mail-Zustände, unbekannter Zustand, Abbruch, Timeout, QR-Wechsel, QR-Ablauf und zusätzliche 2FA. Keine sensitiven Werte in Logs oder persistierten Eingabezuständen |
| Session-Lebenszyklus, automatisiert | Bestehende Session mit identischem Schlüssel und Verzeichnis wieder öffnen. Keine Codeabfrage bei direkt gemeldetem `Ready`. Kein doppelter Client bei konkurrierendem Start. Getrennte Fehler für Offline, Secure-Storage-Abbruch, fehlenden Schlüssel, DB-Defekt und Remote-Widerruf |
| Trennung und Offlinebetrieb | Erster Start im Flugmodus ohne Profil, API-ID oder API-Hash. Datei lokal verschlüsseln, App beenden, wieder öffnen und entschlüsseln. Zusätzlich mit instrumentiertem Adapter **null TDLib-Initialisierungen und null Netzaufrufe** beim expliziten Offline-Einstieg nachweisen |
| Gegenseitige Unabhängigkeit | TVL-Passwortwechsel, TVL-Recovery und neuer Tresor verändern `K_td` nicht. Session-Logout, Widerruf, verlorener `K_td` und Wechsel der Telegram-App-Konfiguration verändern TVL-Schlüssel und Offline-Recovery nicht. Ein TVL-Export enthält null Sessionmaterial |
| Lokaler Geräteschutz | Reale native Secret-Operation pro Plattform. Abbruch, fehlende Biometrie, Änderung der Enrollment-Daten, Sperre, Neustart und Backup-/Restoregrenze prüfen. Keine Freigabe bei fehlgeschlagener nativer Zugriffskontrolle |
| Core und Format | Leerdatei, 1 Byte, Block-/Fragmentgrenzen ±1, Mehrfragment und große Dateien, Off/Auto/On, falsches Passwort/Schlüssel, veränderte Header, Nutzdaten, falsche Zuordnung, Duplikate, fehlende Teile, Trunkierung, unbekannte Version, fehlerhafte Metadaten und Zstd-Ausgabegrenzen |
| Simulierte Transfers | Absturz vor/nach jedem externen Side Effect und Journalcommit, verlorene Sendebestätigung, Rate-Limit, App-Kill, geänderte Quelle, korrupter Zielpräfix, fehlender Platz, sichere Bereinigung, Manifest immer zuletzt |
| Baum und Backup | Anlegen, Verschachteln, Verschieben, Zyklen, verwaiste und umbenannte Themen, keine Remote-Schreibzugriffe im Local Mode, Save/Load, beschädigter neuester Snapshot, konkurrierende Geräte, Dirty-Warnung, frühere Version und gescheiterte lokale Vorsicherung |
| Private Live-Integration | Nach Zulässigkeitsentscheidung mit eigenem kontrollierten Konto anmelden, auf zweitem Gerät bestätigen, Session nach Prozessneustart nutzen, Gruppe/Themen prüfen, kleine Datei hoch-/herunterladen, Widerruf und Logout beobachten. Wartezeiten nicht absichtlich provozieren |
| Geräteabnahme | Windows x64, Android arm64, iPhone und iPad getrennt. Reale Picker, Keychain/Keystore/DPAPI, Signierung, Hintergrundwechsel, Flugmodus, Netzwechsel, Provider, Scratch und Wiederherstellung |

Ein unabhängiger kleiner Decoder gegen die nativen Referenzbibliotheken prüft synthetische Version-1-Vektoren. Gespeicherte Ciphertexte müssen auf allen Zielplattformen reproduzierbar entschlüsselbar sein. Keine deterministische Produktions-RNG. Fuzz-Corpus umfasst sowohl beschädigte äußere Records als auch korrekt authentifizierte fehlerhafte innere Nutzlasten. Erwartet sind kontrollierte Fehler ohne Hänger, unbeschränkte Allokation oder veröffentlichte Teildatei.

GitHub Actions führt Formatcheck, statische Analyse, Tests, Secret-/Dependency-Scan und plattformspezifische Paketbuilds aus. Native Bibliotheken mit Sanitizern auf geeignetem Runner prüfen. Öffentliche CI verwendet synthetische App-Werte nur im Fake-Adapter und kontaktiert Telegram nicht. Befunde je Plattform als **gebaut**, **simuliert getestet**, **auf Gerät getestet** und **live getestet** ausweisen.

## 18. Implementierungsroadmap

Aufwand relativ: S = begrenzte Änderung, M = mehrere Verträge, L = native oder zustandsbehaftete Integration, XL = mehrere Geräte oder externe Voraussetzungen. Genannte `tool/`-Befehle sind spätere zu liefernde Prüfwerkzeuge.

| Phase | Voraussetzung und Lieferumfang | Abnahme und Verifikationsbefehl | Risiko / Aufwand |
|---|---|---|---|
| 0a – Machbarkeit | Repository-Stand, Lizenz-, Geräte-, Toolchain- und Terms-Matrix in `docs/feasibility.md` | `git status --short`, auf Zielhosts `flutter doctor -v`. Offene Live-Frage getrennt vom Offline-Arbeitsstand dokumentiert | Hosts und Terms / M |
| 0b – Native Basis | 0a technisch. `native/`, Bootstrap, TDLib-ABI, Sodium-, Zstd-, SQLite- und Secret-Store-Smokes | Bootstrap und Builds aus Abschnitt 16. Zufälligen Testschlüssel nach Prozessneustart über echten OS-Store wieder öffnen. Kein Telegram-Konto erforderlich | Linker und Plattformschutz / L |
| 1 – Fundament | SDK-Stand. App-Shell, unabhängiges Core-Paket, Startpfade, Design-Tokens, Fake-Transport, CI | `dart format --output=none --set-exit-if-changed .`, `flutter analyze`, `flutter test`. Erststart ohne Credentials zeigt lokale Aktionen | Bootstrap / M |
| 2a – TVL und Recovery | 1 und Sodium. `packages/tvl_core`, Header, Records, Wrapper, Recovery, Domaintrennung | Im Paket `dart test`. Negativtests und Vektoren bestehen | Langfristige Formatbindung / L |
| 2b – Offline-Durchstich | 2a. Zstd, Fragmentierung, Manifest, sicherer lokaler Zielabschluss, unabhängiger Decoder | `dart run tool/verify_vectors.dart`, `dart run tool/local_roundtrip.dart`. Frischer Offline-Arbeitsbereich stellt vertauscht abgelegte Teile bytegleich wieder her | Provider und Scratch / L |
| 3a – Lokale Autharchitektur | 0b und 1. `TelegramProfileStore`, `DeviceSecretStore`, `TelegramAuthController`, Settings, Start/Close/Logout | `flutter test test/auth`. Fake-Anmeldung, optional QR, Session-Reuse, Widerruf, verlorener Schlüssel, Logout offline und Schlüsselunabhängigkeit bestehen. Plattform-Smokes gesondert ausweisen | Persistenz-/Lifecycle-Fehler / L |
| 3b – Telegram-Transport | 3a. Gruppen, Themen, Pagination, Updates, Dokumentoperationen | `flutter test test/telegram`. Rechte-, Fehler- und Updatefolgen gegen Fake. Live-Login nur nach separatem Gate | Schema, Rechte und Loginwege / L |
| 3c – Transfers | 2b und 3b. Journal, Bestätigung, Retry, sichere Löschung und Wiederaufnahme | `flutter test test/transfers`. Crashmatrix und verlorene Bestätigung erzeugen keine zweite sichtbare Datei | Nicht atomare Remoteoperationen / L |
| 4 – Dateimanager | 1 und Transportvertrag, integriert mit 3c. DB, Suche, Baum, Navigation und Rebuild | `flutter test test/catalog`, `flutter test test/files`. Neuaufbau ohne DB, rein lokales Verschieben | Alte Remoteänderungen / L |
| 5 – Backup Mode | 2a und 4. Snapshotgraph, Save/Load, Backend-Erkennung, Historie | `flutter test test/backups`. Gleichzeitige Saves bleiben zugänglich. Fehlgeschlagene Vorsicherung erhält den aktiven Baum | Konkurrenz und Rollback / M |
| 6 – UX und Performance | 3c–5. Files, Transfers, Settings, Barrierefreiheit, native Picker und Profiling | `flutter test test/widgets`, `dart run tool/bench.dart`. Ziele und Abweichungen nach Abschnitt 15 protokollieren | Energie und Provider / L |
| 7 – Release-Verifikation | Pflichtphasen. Private Installation, vier echte Zielplattformen, Security- und Recovery-Review | Buildbefehle aus Abschnitt 16, `flutter test integration_test -d <device-id>`, getrennte private Live-Protokolle. Artefakthashes und Lizenzliste vorhanden | Hardware, Signierung, Live-Zulässigkeit / XL |

Jeder Milestone endet mit implementiertem Umfang, bestandenem Erfolgs- und Fehlerpfad, dokumentiertem Befehl und explizitem Reststatus. Ein blockierter Gerätetest erhält den Status „ausstehend“.

## 19. Produktakzeptanz

1. Ein neuer Nutzer kann ohne Internet, Telegram-Konto, API-ID oder API-Hash eine Datei in TVL umwandeln und sie nach Neustart wiederherstellen.
2. Eine vorhandene zulässige Telegram-Session wird nach Kaltstart und gegebenenfalls lokaler Entsperrung ohne erneute Telefonnummer-/Code-Eingabe weiterverwendet.
3. Falscher Telegram-Code, falsches 2FA-Passwort, falsches TVL-Passwort und abgebrochene Geräteentsperrung führen zu unterscheidbaren, behebbaren Zuständen.
4. Ein neuer TVL-Tresor hat keinen Zugriff auf fremde Telegram-Sessions. Nach Telegram-Logout bleibt ein vollständiger lokaler TVL-Satz bytegleich wiederherstellbar.
5. Kein produktiver API-Wert, Sessionmaterial, QR-Link, Recovery-Schlüssel oder Klartext-Prüfmarker erscheint in Git, öffentlichen Artefakten oder Diagnoseausgaben.
6. Manipulierte oder unvollständige Dateien werden niemals als erfolgreich wiederhergestellt veröffentlicht. Cachefreier Wiederaufbau funktioniert aus vollständigen TVL-Dokumenten.
7. Local Mode sendet bei Baumänderungen keine Nachricht. Backup Mode schützt lokale Änderungen und erkennt konkurrierende manuelle Sicherungen.
8. Auf allen vier Zielplattformen existieren getrennte Nachweise für Build, native Schlüsselspeicherung, Gerätestart, Offline-Recovery und den tatsächlich freigegebenen Online-Funktionsumfang.

## 20. Definition of Done

Das Gesamt-MVP ist abgenommen, wenn Pflichtphasen, Akzeptanzfälle, unabhängiger Recovery-Test, native Plattformprüfungen und Live-Gate erfüllt sind. Zum Release gehören gepinnte Abhängigkeiten, Buildrezepte, Lizenzen, Testvektoren, Installations- und Recovery-Anleitung sowie konkrete Grenzen je Zielplattform.

Der lokale Kern hat eine eigene Abschlussbedingung: **Ein frisches System mit TVL-Dokumenten und Recovery-Code stellt die Originaldatei ohne Telegram, Zugangsdaten oder Netzwerk anhand der dokumentierten Spezifikation wieder her.** Diese Abnahme ist auch bei offener Telegram-Zulässigkeit möglich.

## 21. Risiken und bekannte Einschränkungen

- **Telegram-Zulässigkeit:** Technisch unterstützte Clientfunktionen belegen keine Erlaubnis für das komplette Speicherprodukt. Nur der echte Telegram-Betrieb hängt von dieser Entscheidung ab.
- **Session-Lebensdauer:** Telegram kann Sessions widerrufen und zusätzliche Schritte verlangen. Automatische Wiederverwendung gilt für vorhandene, lesbare und weiter autorisierte Sessions.
- **Native Sicherheitsunterschiede:** OS-Benutzerschutz, Gerätesperre, Biometrie und hardwaregebundene Schlüsseloperation sind unterschiedliche Eigenschaften. Windows Hello und Android-API-Level benötigen besondere Geräteprüfung.
- **Provisioning und Neuinstallation:** Geänderte Signatur, Bundle-ID, App-Datenverlust oder ungültiger Keystore können den Sessionzugriff beenden. Erneute Telegram-Anmeldung und TVL-Recovery sind eigenständige Wiederherstellungswege.
- **Speicher und Verfügbarkeit:** TDLib und Dateiprovider können zusätzliche Kopien anlegen. Großdateifähigkeit muss gemessen werden. Extern gelöschte Telegram-Daten benötigen eine unabhängige Kopie.
- **Parallele Geräte:** Telegram stellt für Manifestedits und Snapshots keine allgemeine atomare Compare-and-Swap-Operation bereit. Sichtbare Konflikte und konservative Aufbewahrung sind erforderlich.

## 22. Offene Entscheidungen und Defaults

| Entscheidung | Zuständigkeit und Zeitpunkt | Default bis zur Klärung |
|---|---|---|
| Zulässigkeit des reinen Speicherclients | Projektverantwortlicher vor echten Konto-/Live-Tests | Offline-Core, Fake-TDLib und native ABI-/Secure-Store-Tests fortführen |
| Konkrete Versionen und Mindest-OS | Implementierender Agent in Phase 0b nach gepackter Buildmatrix | Stabile Kombination wählen, prüfen und pinnen |
| Unterstützte native Schnellentsperrverfahren | Plattformverantwortlicher nach realem Schlüsselzugriff auf Gerät | Geräte-PIN bedeutet OS-geprüfte PIN. Optionale biometrische oder Hello-Funktionen nur nach Nachweis anzeigen |
| Testgeräte, macOS-/Windows-Hosts, private Signierung | Projektverantwortlicher vor Geräteabnahme | Fehlende Geräteprüfungen als ausstehend führen |
| Eigene Projektlizenz | Rechteinhaber vor öffentlicher Distribution | BSD-3-Clause empfohlen. Keine Lizenz im Namen des Rechteinhabers festlegen |

## 23. Offizielle technische Quellen

- Telegram-Client, Zustandsmaschine, Sessionparameter und QR-Autorisierung. [TDLib](https://core.telegram.org/tdlib) · [Getting started](https://core.telegram.org/tdlib/getting-started) · [setTdlibParameters](https://core.telegram.org/tdlib/docs/classtd_1_1td__api_1_1set_tdlib_parameters.html) · [QR-Login](https://core.telegram.org/api/qr-login) · [Upstream-Schema](https://github.com/tdlib/td/blob/master/td/generate/scheme/td_api.tl)
- App-ID, API-Bedingungen, Bot-Bedingungen und Uploadgrenzen. [App-Registrierung](https://core.telegram.org/api/obtaining_api_id) · [Client Terms](https://core.telegram.org/api/terms) · [Bot Terms](https://telegram.org/tos/bot-developers) · [File API](https://core.telegram.org/api/files)
- Plattformschutz und Schlüsselzugriff. [Apple Keychain](https://developer.apple.com/documentation/security/keychain-services) · [Apple User Presence](https://developer.apple.com/documentation/security/secaccesscontrolcreateflags/userpresence) · [Android Keystore](https://developer.android.com/privacy-and-security/keystore) · [Windows DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata)
- Portables Dateiformat und Bibliotheken. [libsodium Secretstream](https://doc.libsodium.org/secret-key_cryptography/secretstream) · [Generic Hash](https://doc.libsodium.org/hashing/generic_hashing) · [Argon2id](https://doc.libsodium.org/password_hashing/default_phf) · [Zstandard](https://github.com/meta/zstd) · [SQLite](https://sqlite.org/docs.html)

## 24. Übergabe und anschließender Goal Mode

Dieser Plan ist die zentrale Spezifikation für die spätere autonome Implementierung. Normative Konstanten aus Abschnitt 7 in Codec, unabhängigen Decoder und Testvektoren übernehmen. Vor dem jeweiligen Milestone Voraussetzungen, Tests und Definition of Done prüfen. Nach jedem Milestone die tatsächlich verwendeten Revisionen, Befehle und Ergebnisse dokumentieren. Bei einer blockierten Live- oder Geräteprüfung unabhängige Offline-Arbeiten fortführen und den betroffenen Nachweis offen ausweisen.

**MVP-Komplexität:** hoch. Ein unabhängiger Offline-Roundtrip mit Mehrfragmentdatei und Recovery ist ein realistisches Ziel für ein frisches Fünf-Stunden-Fenster bei verfügbarer Toolchain. Vier geprüfte native Sicherheitsadapter, vollständige Session-Lebenszyklen, Signierung, Live-Integration und Geräteabnahme erfordern weitere Arbeit.

**Empfohlener späterer Goal-Auftrag:** „Liefere den lokalen TVL-v1-Durchstich aus Phase 2b. Stelle auf einem frischen Arbeitsbereich ohne API-ID, API-Hash, TDLib-Initialisierung oder Netzwerk eine fragmentierte Datei allein aus TVL-Dokumenten und Recovery-Code wieder her. Weise die Bytegleichheit mit einem unabhängigen Decoder nach und dokumentiere den Stand der nativen Machbarkeitsprüfungen.“ Die Implementierung beginnt mit einem gesonderten Auftrag.
