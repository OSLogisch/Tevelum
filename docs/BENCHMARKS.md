# TVL-Codec-Messungen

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
Datenart unter 10 MiB. Diese Werte stammen aus Stichproben im Dart-Prozess. Die Geräte-, Temp-Speicher-,
Energie- und 100-GB-Langtests stehen aus.
