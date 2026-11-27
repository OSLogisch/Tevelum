# Installation und native Builds

Das Projekt verwendet Flutter **3.41.6** am Commit
`db50e20168db8fee486b9abf32fc912de3bc5b6a` und Dart **3.11.4**.
Im Repository-Stamm zuerst `flutter pub get --enforce-lockfile` ausführen.
Die native Bibliotheksversion ist über `native/sources.lock.json` und das
jeweilige Plattformrezept vorgegeben.

## Windows x64

Die Windows-Paketierung benötigt Visual Studio 2022 mit C++-Desktop-Workload
und die vier nativen DLLs. Das [Windows-Rezept](../native/windows/README.md)
baut und prüft sie. Der Workflow **Native Windows x64 package** baut die App
nach den Archivtests und liefert den vollständigen Release-Ordner als ZIP.
Nach erfolgreichem Build das ZIP entpacken und `tevelum.exe` aus diesem Ordner
starten. Für einen ausdrücklich lokalen Start `tevelum.exe --offline`
verwenden. Die DLLs und das `data`-Verzeichnis bleiben neben der EXE.

## Android

Das [Android-Rezept](../native/android/README.md) baut arm64-v8a und x86_64
mit NDK r28c. Der Workflow **Native Android release packages** erzeugt
ABI-spezifische APKs zur Buildprüfung und kontrolliert 16-KiB-Alignment und
Bibliothekshashes. Für die private Installation das zum Gerät passende
Release-APK mit einem eigenen, außerhalb von Git aufbewahrten Schlüssel
signieren und mit `adb install -r <apk>` installieren. Derselbe Schlüssel
wird für Updates benötigt.

## iPhone und iPad

Das [iOS-Rezept](../native/ios/README.md) baut ein gemeinsames arm64-Archiv
für physische iPhones und iPads. Der Nachweis
`flutter build ios --release --no-codesign` erzeugt einen unsigned Build.
Zur Installation in Xcode `ios/Runner.xcworkspace` öffnen, das eigene Team
und eine eindeutige Bundle-ID auswählen und auf das angeschlossene Gerät
installieren. Signierung, Keychain-Wiederöffnung und Dateien müssen auf
iPhone und iPad separat geprüft werden.

## Native Nachweise am Gerät

Nach Paketierung der nativen Bibliotheken lassen sich die privaten
Speicheroperationen und ein Offline-Codec-Roundtrip getrennt von der
Telegram-Freigabe prüfen. `flutter devices` zeigt verfügbare Geräte.

```bash
flutter test integration_test/native_storage_test.dart -d <device-id>
flutter test integration_test/native_codec_test.dart -d <device-id>
```

Die Tests verwenden kurzlebige synthetische Daten. Für Neustart,
anderes Windows-Konto, gesperrte Mobilgeräte und Backup-Ausschluss gelten
die separaten Abnahmeschritte im Masterplan.

## Telegram in privaten Installationen

Der Masterplan verlangt eine dokumentierte Freigabe vor Live-Betrieb.
Standard-Builds aktivieren diesen Betrieb nicht. Bei einer freigegebenen
privaten Installation wird die eigene Telegram-API-Konfiguration erst
auf dem Gerät unter **Settings → Telegram-Verbindung** eingegeben.
API-Hash, Anmeldecodes, Passwort und Sitzungsdaten gehören weder in
Buildargumente noch in Buildartefakte. [Telegram Client API Terms](https://core.telegram.org/api/terms)
