# Native Android-Bibliotheken

Der native Build läuft auf Linux x64 mit Python ab 3.12, NDK r28c
(`28.2.13676358`), CMake, Ninja, einem Host-C/C++-Compiler, GNU Make, gperf,
Perl sowie Tcl. Die Ziel-ABIs sind `arm64-v8a` und `x86_64`, jeweils ab
Android API 24. Das NDK entspricht der im gepinnten Flutter-SDK eingestellten
Version. [Android NDK](https://github.com/android/ndk/wiki/Unsupported-Downloads) · [16-KiB-Seiten](https://developer.android.com/guide/practices/page-sizes)

```bash
dart run tool/bootstrap_native.dart android
python3 native/android/build.py --ndk /pfad/zum/android-sdk/ndk/28.2.13676358
flutter build apk --release --split-per-abi --target-platform android-arm64,android-x64
```

Der Bootstrap lädt die gepinnten Quellen für TDLib, libsodium, Zstd,
OpenSSL und SQLCipher. Das Buildrezept prüft ihre Größe und SHA-256-Prüfsumme
erneut vor der Extraktion. TDLib verwendet statisches OpenSSL, NDK-Zlib und
statische libc++. Die C-Schnittstelle `tdjson` meldet den Quellcommit über
`commit_hash`. SQLCipher wird aus der mit Hostwerkzeugen erzeugten Amalgamation
gebaut. Der Build verwendet keine Telegram-Credentials.

Der native Build legt pro ABI die vier Bibliotheken unter
`build/native/android/jniLibs/<abi>/` ab. Das Gradle-Projekt verwendet diesen
Ordner als JNI-Quellverzeichnis. Vor der Ablage prüft das Rezept die
ELF-Architektur und mindestens 16 KiB Alignment an jedem Lade-Segment.
`--abi arm64-v8a` beziehungsweise `--abi x86_64` baut eine einzelne ABI.
Bei geänderten Build-Eingaben den bisherigen Staging-Ordner und die Datei
`build/native/android/build-inputs.json` zur Aufbewahrung verschieben.

Die APK-Prüfung erfasst separat ZIP-Alignment und gepackte Bibliotheken. Für
beide Split-APKs mit den Android SDK Build-Tools ausführen und für die
Geräteabnahme auf dem passenden Gerät installieren.

```bash
zipalign -c -P 16 -v 4 build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
zipalign -c -P 16 -v 4 build/app/outputs/flutter-apk/app-x86_64-release.apk
unzip -l build/app/outputs/flutter-apk/app-arm64-v8a-release.apk 'lib/arm64-v8a/*.so'
unzip -l build/app/outputs/flutter-apk/app-x86_64-release.apk 'lib/x86_64/*.so'
```
