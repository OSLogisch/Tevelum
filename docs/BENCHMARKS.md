# Benchmarks

## TVL-Codec

Die Linux-x64-Messungen liefen im Codex-Executor mit drei virtuellen CPUs
auf AMD EPYC 9V74, Linux 6.18.57, Dart 3.11.4, libsodium 1.0.22 und Zstd
1.6.0. Der Codec verschlüsselt deterministische 1-MiB-Blöcke mit dem
Standard-Fragmentlimit von 1.900.000.000 Byte. Der Sink verwirft die
Ciphertextblöcke nach dem Zählen. Die gemessene Zeit enthält Kodierung und
Hashing. Datei-I/O, Netzwerk, KDF und Geräteenergie werden separat geprüft.

```bash
dart run tool/bench.dart 1024 3
dart run tool/bench.dart 10240 3
```

| Encoder | Eingabe | Datenart | Median aus drei Läufen | Höchster beobachteter RSS-Anstieg |
| --- | ---: | --- | ---: | ---: |
| Vor Pufferwiederverwendung | 1 GiB | Komprimierbar | 4,88 s | 18,4 MiB |
| Vor Pufferwiederverwendung | 1 GiB | Pseudozufällig | 7,35 s | 8,1 MiB |
| Vor Pufferwiederverwendung | 10 GiB | Komprimierbar | 51,66 s | 32,4 MiB |
| Vor Pufferwiederverwendung | 10 GiB | Pseudozufällig | 74,25 s | 106,2 MiB |
| Mit Pufferwiederverwendung | 1 GiB | Komprimierbar | 3,65 s | 14,0 MiB |
| Mit Pufferwiederverwendung | 1 GiB | Pseudozufällig | 5,65 s | 8,0 MiB |
| Mit Pufferwiederverwendung | 10 GiB | Komprimierbar | 40,52 s | 16,4 MiB |
| Mit Pufferwiederverwendung | 10 GiB | Pseudozufällig | 57,58 s | 17,1 MiB |

Die erste 10-GiB-Serie überschritt bei pseudozufälligen Quellen das
64-MiB-Ziel. Mit wiederverwendeten Puffern lag der größte gemessene Anstieg
bei 17,1 MiB. Der Unterschied zwischen den Maxima bei 1 und 10 GiB lag pro
Datenart unter 10 MiB. Diese Werte stammen aus Stichproben im Dart-Prozess. Ein zusätzlicher Lauf mit komprimierbaren Blöcken verarbeitete
100.000.595.968 Bytes. Er dauerte 605,16 Sekunden und zeigte einen maximal
beobachteten RSS-Anstieg von 23,8 MiB. Die ausgegebenen TVL-Container
umfassten zusammen 7.353.431 Bytes. Geräte-, Temp-Speicher- und Energie-
Messungen sowie ein Langtest mit realem Dateianbieter stehen aus.

### Wiederherstellung aus einem großen Dateistream

```bash
dart run tool/bench_file_roundtrip.dart 1048577
dart run tool/bench_file_roundtrip.dart
```

Der zweite Befehl legt unter Linux im temporären Verzeichnis eine dünn
belegte Datei mit genau 100.000.000.000 logischen Bytes an und öffnet sie
nach dem Schreiben erneut zum Lesen. Er speichert die verschlüsselten TVL-
Dokumente, liest das Manifest zurück und stellt die Daten in eine Streaming-
Senke wieder her. Die Senke zählt die Bytes und prüft Marker unter anderem
beiderseits der 4-GiB- und Fragmentgrenzen. Der Codec prüft zusätzlich den
authentifizierten Hash des vollständigen Inhalts. Die Wiederherstellung
schreibt keine Klartextkopie. Die temporären TVL-Dokumente sind auf insgesamt
128 MiB begrenzt. Mit `TEVELUM_TEST_SODIUM` und `TEVELUM_TEST_ZSTD` lassen
sich die verwendeten Versionen der nativen Bibliotheken festlegen.

Der Linux-x64-Lauf mit Dart 3.11.4, libsodium 1.0.22 und Zstd 1.6.0
verwendete denselben EPYC-Executor mit zwei CPU-Kernen Zeitbudget bei drei
sichtbaren vCPUs. Vor dem Lauf waren etwa 12,4 GB auf dem temporären
Dateisystem frei. Die Quelldatei belegte davon physisch 20 KiB. Der Lauf
erzeugte 53 Fragmente und ein Manifest mit insgesamt 7.353.401 Byte.

| Phase | Zeit | Höchster beobachteter RSS-Anstieg gegenüber dem Phasenstart |
| --- | ---: | ---: |
| Verschlüsselung | 545,92 s | 33,6 MiB |
| Verifizierte Wiederherstellung | 255,05 s | 22,5 MiB |

Die Wiederherstellung lieferte exakt 100.000.000.000 Bytes. Alle Marker
und der authentifizierte Inhalts-Hash stimmten überein. Das temporäre
Verzeichnis wurde nach dem Lauf entfernt. Die Zeiten enthalten I/O über
das lokale Dateisystem einschließlich seines Caches. Der Lauf liefert
einen Codec-Nachweis. Geräteenergie, ein realer Dateianbieter und der
Scratchbedarf des Telegram-Transports bleiben getrennte Messungen.

## Erste Seite des lokalen Katalogs

Der Benchmark läuft unter Linux mit `libsqlite3.so.0` und `libsodium.so.23`.

```bash
flutter pub get
flutter test tool/bench_catalog_test.dart --reporter expanded
```

Der Benchmark legt über den produktiven Katalog-Worker 10.000 synthetische
Einträge im Wurzelordner an (10 Ordner und 9.990 Dateien). Er verwendet
einen temporären Tresor mit verschlüsselten SQLite-Metadaten und prüft die
Eintragszahlen nach der Messung. Für die erste Seite führt er dieselben
zwei Abfragen wie die Dateiansicht aus und prüft die entschlüsselten
Ergebnisse (10 Ordner und 50 Dateien).

Jeder der drei Durchläufe startet einen neuen Worker mit eigener
SQLite-Verbindung. Er misst die Tresorentsperrung einschließlich KDF
separat, dann die erste Seitenabfrage und zehn Wiederholungen mit
derselben Verbindung. Die Seitenzeit umfasst die Abfragen, die
Entschlüsselung und den Isolate-Nachrichtenaustausch. Aufbau der
Testdaten, Flutter-Rendering und Scrollen liegen außerhalb der
Zeitmessung. Der Dateisystemcache des Betriebssystems bleibt zwischen
den Durchläufen bestehen.

Gemessen im Codex-Executor mit drei vCPUs auf AMD EPYC 9V74, Debian
GNU/Linux 13.7, Linux 6.18.57, ABI linux_x64, Flutter 3.41.6 im Testmodus,
Dart 3.11.4, SQLite 3.46.1 und libsodium 1.0.18. Auf dem temporären
Dateisystem waren etwa 28 GiB frei. Für die leeren synthetischen Dateien
galt beim Aufbau das Standard-Fragmentlimit von 1.900.000.000 Byte,
während der Katalogmessung wurden keine TVL-Fragmente gelesen.

| Durchlauf | Tresorentsperrung | Erste Seite | Wiederholte Seite, Median aus 10 Messungen |
| ---: | ---: | ---: | ---: |
| 1 | 79,54 ms | 5,94 ms | 3,51 ms |
| 2 | 78,85 ms | 7,92 ms | 4,16 ms |
| 3 | 83,18 ms | 3,68 ms | 4,41 ms |

Mit den erweiterten verschlüsselten Dateimetadaten belegte die SQLite-Datei 39.526.400 Byte. Über alle 30 Wiederholungen
lag der Median bei 3,90 ms, bei einer Spanne von 3,17 bis 14,38 ms.
Die erste Abfrage lag in allen drei Linux-Durchläufen unter 300 ms. Die
Messung auf einem Zielgerät einschließlich Darstellung und Scrollen
steht noch aus.

## Katalogsuche und große Offline-Dateien

Die Katalogsuche holt Kandidaten und verschlüsselte Nutzdaten gemeinsam aus
SQLite. Ein Mikrobenchmark mit dem Katalogschema, zwei Suchbegriffen und
50 Ergebnissen verglich das bisherige Lesen der einzelnen Zeilen mit dem
neuen Join. Beide Abfragen lieferten dieselben Zeilen und dieselbe Reihenfolge.
Die Angaben sind Mediane aus 101 Aufrufen je Variante in Python mit SQLite
im Arbeitsspeicher. Sie umfassen weder Entschlüsselung noch Flutter-Rendering.

| Synthetische Dateien | Erste Seite vorher → nachher | Seite am Katalogende vorher → nachher |
| ---: | ---: | ---: |
| 1.000 | 124,1 → 65,1 µs | 129,7 → 73,3 µs |
| 10.000 | 131,9 → 72,6 µs | 138,5 → 78,9 µs |
| 100.000 | 139,9 → 79,3 µs | 145,1 → 85,2 µs |

Der Flutter-Katalogbenchmark akzeptiert die Größe über einen Dart-Define.
Der separate Offline-Test schreibt und authentifiziert 4 GiB plus 17 Byte
mit Markern an Fragmentgrenzen. Er benötigt etwa 5 GiB freien Speicher.

```bash
for entries in 1000 10000 100000; do
  flutter test --dart-define=TEVELUM_BENCH_ENTRIES="$entries" \
    tool/bench_catalog_test.dart --reporter expanded
done
flutter test tool/bench_offline_payload_test.dart --reporter expanded
```

Der Linux-Test für die Offline-Ablage verarbeitete 4.294.967.313 Byte.
Die Ablage dauerte 41,71 s, das authentifizierte Streaming-Lesen 37,16 s.
Der Spitzen-RSS des gesamten Flutter-Testprozesses betrug 219,8 MiB.
Alle Grenzmarker stimmten. Der Leser wies eine Datei mit angehängtem Byte ab.
Mit der vorherigen Implementierung wurde diese Eingabe vor der Ablage
wegen des Größenlimits abgelehnt.
