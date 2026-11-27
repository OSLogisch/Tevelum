# Native iOS- und iPadOS-Bibliotheken

Das Rezept erstellt ein statisches arm64-Archiv für physische iPhones und iPads
aus den gepinnten Quellen für TDLib, libsodium, Zstd, OpenSSL und SQLite. Es
benötigt macOS mit Xcode, Python 3.12, CMake, GNU gperf, Perl und GNU Make.
Die Werkzeugversionen werden beim Aufruf geprüft und mit dem Ergebnis erfasst.

```bash
dart run tool/bootstrap_native.dart ios
python3 native/ios/build.py --verify-sources
python3 native/ios/build.py \
  --xcode-build "$TEVELUM_XCODE_BUILD" \
  --iphoneos-sdk "$TEVELUM_IPHONEOS_SDK" \
  --cmake-version "$TEVELUM_CMAKE_VERSION" \
  --gperf-version "$TEVELUM_GPERF_VERSION"
flutter build ios --release --no-codesign
python3 native/ios/build.py --verify-app build/ios/iphoneos/Runner.app
```

Die vier Variablen müssen die für den Build ausgewählten exakten Versionen
enthalten. Der Runner übernimmt die erzeugte Xcode-Konfiguration und der
App-Check prüft die auflösbaren nativen Symbole im Geräte-Binary. Für eine
Installation folgen separate Signierung und Tests auf iPhone und iPad.
