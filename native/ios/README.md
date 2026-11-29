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
python3 native/ios/build.py --package-unsigned-ipa build/ios/iphoneos/Runner.app \
  --ipa-output build/Tevelum.ipa
python3 native/ios/build.py --verify-unsigned-ipa build/Tevelum.ipa
```

Die vier Variablen müssen die für den Build ausgewählten exakten Versionen
enthalten. Der Runner übernimmt die erzeugte Xcode-Konfiguration und der
App-Check prüft die auflösbaren nativen Symbole im Geräte-Binary.
`--package-unsigned-ipa` packt die zuvor geprüfte App vollständig unter
`Payload/Runner.app/`. Gleiche Dateien und Ausführungsrechte ergeben eine
bytegleiche IPA. SideStore signiert die IPA mit dem eigenen Apple-Account
bei der Installation.
Der Workflow prüft das ausgepackte Archiv auf Gerätearchitektur, native
Symbole und dynamische Abhängigkeiten. Er signiert und prüft eine temporäre
Kopie mit Apples Ad-hoc-Signierung. Die veröffentlichte IPA bleibt
unsigniert. Die Installation mit einem persönlichen Profil ist Teil der
Geräteabnahme.

Das Workflow-Artefakt `tevelum-ios-arm64-unsigned` enthält `Tevelum.ipa`,
`SHA256SUMS`, die Builddaten in `compile-provenance.txt` und `toolchain.json`,
die Prüfsummen der nativen Buildausgaben und deren Lizenztexte. Zur Prüfung
im entpackten Artefakt `shasum -a 256 -c SHA256SUMS` ausführen.

Die [Installationsanleitung](../../docs/INSTALLATION.md#iphone-und-ipad)
führt durch Signierung, Export und Abnahme auf iPhone und iPad. `--verify-ipa`
prüft eine lokal exportierte, für registrierte Geräte signierte IPA mit Xcode
auf macOS. Die Paket-, Archiv- und Profiltests laufen mit
`python3 -m unittest discover -s native/ios` auch auf Linux.
