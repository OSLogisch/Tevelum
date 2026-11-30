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

### Abnahme auf Windows x64

Paket-Hash, Git-Commit, Windows-Version und App-Buildnummer dokumentieren.
Auf einem x64-System ohne Flutter oder Visual Studio mit einem frischen
Standardbenutzer testen:

- ZIP-Prüfsumme mit der mitgelieferten SHA-256-Datei vergleichen. Das Paket
  entpacken und die App aus dem entpackten Ordner mit `--offline` starten.
- Einen synthetischen Tresor und eine TVL-Datei anlegen. Die App nach einem
  Neustart erneut öffnen, die TVL-Datei wiederherstellen und ihre SHA-256-Summe
  mit der Eingabedatei vergleichen.
- In **Files** eine lokale Datei aus dem Explorer in das Fenster ziehen.
  Der Bestätigungsdialog zeigt nur ihren Namen. Nach **Abbrechen** bleibt
  sie am ursprünglichen Ort. Den Vorgang wiederholen und die verschlüsselte
  Ausgabe anschließend über ein abgelegtes Manifest mit seinen Fragmenten
  wiederherstellen. Die Prüfsummen von Eingabe und Wiederherstellung vergleichen.
- Mit **Tab** einen lokalen Ordner fokussieren. **Enter** öffnet ihn und
  **F2** öffnet den Dialog zum Umbenennen. **Entf** verlangt eine Bestätigung.
  Der Rechtsklick bietet Umbenennen, Verschieben und Löschen für den
  angeklickten Ordner an.
- Den Speichertest unten im selben Windows-Konto ausführen. Mit einem zweiten
  Standardbenutzer prüfen, dass das private Speicherverzeichnis des ersten
  Benutzers für diesen Benutzer unzugänglich ist.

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
für physische iPhones und iPads. Der native macOS-Workflow baut daraus die
Release-App und verpackt sie als unsignierte `Tevelum.ipa`.

### Mit SideStore installieren

1. Im erfolgreichen GitHub-Lauf das Artefakt `tevelum-ios-arm64-unsigned`
   herunterladen und entpacken. Den SHA-256-Wert von `Tevelum.ipa` mit
   ihrem Eintrag in `SHA256SUMS` vergleichen. Unter macOS im entpackten
   Verzeichnis `shasum -a 256 -c SHA256SUMS` ausführen.
2. SideStore nach der offiziellen Anleitung auf dem iPhone oder iPad
   einrichten. Ein persönlicher Apple Account genügt. [SideStore-Einrichtung](https://docs.sidestore.io/docs/installation/prerequisites.html)
3. WLAN und LocalDevVPN verbinden. Die IPA in **Dateien** ablegen. In
   SideStore unter **My Apps** auf **+**
   tippen, `Tevelum.ipa` wählen und die Signierung und Installation
   abwarten. Die App in SideStore vor Ablauf ihrer Signatur aktualisieren.
4. Tevelum vom Home-Bildschirm öffnen. Der Standard-Build bietet lokale
   Funktionen wie Tresor, Dateiimport und Offline-Wiederherstellung.

### Privat mit Xcode installieren

1. `open ios/Runner.xcworkspace` ausführen. In **Xcode → Settings → Apple
   Accounts** den eigenen Apple Account hinzufügen. Für Tests auf eigenen
   Geräten genügt ein kostenloses **Personal Team**. Dessen Profile laufen
   nach sieben Tagen ab. [Apple Developer Account](https://developer.apple.com/help/account/basics/about-your-developer-account)
2. Unter **Runner → Targets → Runner → Signing & Capabilities** für die
   verwendeten Konfigurationen **Automatically manage signing** aktivieren,
   das eigene Team und eine eindeutige Bundle-ID wählen. Dieselbe Bundle-ID
   und dasselbe Team bei Wiederholungsinstallationen verwenden, damit die
   bestehende App samt ihren lokalen Daten überprüft werden kann.
3. iPhone und iPad mit dem Mac verbinden, entsperren und die Kopplung
   bestätigen. Auf jedem Gerät **Einstellungen → Datenschutz & Sicherheit →
   Entwicklermodus** einschalten und nach dem Neustart bestätigen. Falls der
   Menüpunkt fehlt, das Gerät zuerst mit Xcode koppeln. [Apple Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
4. Im Schema **Runner** unter **Product → Scheme → Edit Scheme → Run** die
   **Build Configuration** auf **Release** stellen. Jedes Gerät einzeln als
   Ziel auswählen, bei Bedarf **Register Device** anklicken und mit
   **Product → Run** installieren. Für die Abnahme den Debugger beenden und
   die App vom Home-Bildschirm öffnen. [Auf Geräten ausführen](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)

### IPA für registrierte Geräte exportieren

Mit einem Apple-Developer-Program-Team beide Geräte wie oben registrieren.
Im Schema **Runner** ein physisches oder generisches iOS-Geräteziel wählen,
**Archive** auf **Release** setzen und **Product → Archive** ausführen.
Im **Organizer → Archives** das Archiv wählen und unter **Distribute App →
Debugging** den lokalen Export abschließen. Wenn Xcode eine Geräteauswahl
für App Thinning anbietet, die universelle Variante exportieren. [Apple-Anleitung für registrierte Geräte](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)

Die UDIDs aus Xcode oder Finder lokal in `TEVELUM_IPHONE_UDID` und
`TEVELUM_IPAD_UDID` setzen. Die tatsächlich exportierte IPA prüfen und ihren
SHA-256-Hash für die Abnahme festhalten.

```bash
python3 native/ios/build.py --verify-ipa /pfad/zu/Tevelum.ipa \
  --device-udid "$TEVELUM_IPHONE_UDID" --device-udid "$TEVELUM_IPAD_UDID"
shasum -a 256 /pfad/zu/Tevelum.ipa
```

Der Prüfer kontrolliert Geräte-arm64, native Symbole, die Unterstützung für
beide Gerätefamilien, die Apple-Codesignatur und das eingebettete Profil mit
Signaturzertifikat, Ablaufdatum, Bundle-ID und beiden Geräten. Dieselbe IPA
auf beiden Geräten über Xcodes Geräteverwaltung oder Apple Configurator
installieren. Signierte IPA-Dateien, Profile, Zertifikate, Schlüssel, UDIDs
und lokale Signing-Änderungen außerhalb von Git halten. [Installation auf registrierten Geräten](https://developer.apple.com/documentation/xcode/managing-apps-on-devices#Install-apps-on-devices)

### Abnahme auf beiden Geräten

Für iPhone und iPad separat Modell, Betriebssystemversion, Git-Commit,
App-Buildnummer und gegebenenfalls IPA-Hash dokumentieren. Pro Gerät prüfen:

- Release-App installieren und vom Home-Bildschirm aus im Offline-Modus öffnen.
- Einen synthetischen Tresor anlegen, die App vollständig beenden und nach
  einem Geräteneustart mit dem Tresorpasswort erneut öffnen.
- Mit großer Systemschrift und VoiceOver die Tresorfelder beim Erstellen,
  Entsperren, Wiederherstellen und Ändern des Passworts prüfen. Die
  Feldbezeichnungen sollen vollständig erscheinen und beim Fokus als
  Bezeichnungen geschützter Eingabefelder angesagt werden.
- Eine synthetische Datei über **Dateien** importieren, offline archivieren,
  wiederherstellen und exportieren. Eingabe und exportierte Datei byteweise
  oder anhand ihres SHA-256-Hashes vergleichen.
- Den nativen Speichertest unten auf beiden Geräten ausführen. Für den
  separaten Keychain-Neustartnachweis muss ein synthetischer Eintrag über
  einen signierten Test-Build geschrieben, nach dem Neustart und Entsperren
  aus derselben App-Installation gelesen, verglichen und gelöscht werden.
  Der vorhandene Integrationstest deckt den Keychain-Roundtrip innerhalb
  eines Laufs ab. Für diese Prüfungen den Offline-Modus beibehalten.
- Auf dem iPad den Wechsel zwischen Vordergrund und Hintergrund prüfen.
  Bei einer Größenänderung in Split View zwischen schmaler und breiter
  Ansicht wechseln. Der bereits entsperrte Katalog und der eingetippte
  Suchbegriff sollen erhalten bleiben.
- Nach Freigabe des Telegram-Live-Betriebs einen Mehrfragment-Download
  nach einem bestätigten Fragment unterbrechen. Dieselbe Datei nach dem
  Entsperren erneut öffnen, aus dem privaten Speicher über **Dateien**
  exportieren und die SHA-256-Summe mit der Eingabedatei vergleichen.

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

### Geschützte Speicherung nach einem Prozessneustart

Für Windows, iPhone und iPad einen neuen, rein synthetischen Prüfbezeichner
mit `f347` und 28 weiteren zufälligen Hex-Zeichen wählen. Auf demselben
Gerät und mit derselben Paketidentität zwei getrennte Flutter-Befehle
mit dem gleichen Bezeichner ausführen.

```bash
flutter test integration_test/native_storage_restart_test.dart -d <device-id> --dart-define=TEVELUM_NATIVE_RESTART_PHASE=seed --dart-define=TEVELUM_NATIVE_RESTART_PROBE=<pruef-id>
flutter test integration_test/native_storage_restart_test.dart -d <device-id> --dart-define=TEVELUM_NATIVE_RESTART_PHASE=verify --dart-define=TEVELUM_NATIVE_RESTART_PROBE=<pruef-id>
```

Vor der zweiten Ausführung muss der erste Testprozess beendet sein. Die
Prüfung liest und löscht ausschließlich den passenden synthetischen
Datensatz. Für den separaten Neustart des Geräts denselben Ablauf mit
einem neuen Prüfbezeichner durchführen und zwischen `seed` und `verify`
neu starten. Telegram bleibt für beide Prüfungen deaktiviert.

### iOS-Keychain mit Gerätecode oder Biometrie

Die Tresor-Schnellentsperrung bleibt in der App ausgeblendet, bis der native
Schlüsselzugriff abgenommen ist. Auf einem signierten iPhone und iPad kann
ein synthetischer Datensatz separat geprüft werden.

```bash
flutter test integration_test/ios_keychain_presence_test.dart -d <device-id> --dart-define=TEVELUM_IOS_PRESENCE_PROBE=read-then-cancel
```

Beim ersten Lesezugriff die iOS-Prüfung bestätigen und beim zweiten abbrechen.
Die Wiederholung muss erneut eine Freigabe verlangen. In einem weiteren
Lauf den Gerätecode als alternative Freigabe verwenden. Der Modus `replace`
prüft die Aktualisierung desselben Datensatzes. In diesem Modus alle
angezeigten Freigaben bestätigen. `no-passcode` prüft auf einem bereits
ohne Code eingerichteten Testgerät, dass kein Schlüssel geschrieben wird.
Face ID, Touch ID und Code gemäß Ausstattung prüfen und das Ergebnis je
Gerät festhalten. Die Regel erlaubt den Gerätecode. Eine Änderung der
Biometrie allein bedeutet bei dieser Regel keinen Widerruf.

## Telegram in privaten Installationen

Die öffentlichen SideStore-Builds deaktivieren den Telegram-Livezugriff
solange der Client den Grundumfang aus Abschnitt 1.3 noch nicht abdeckt.
Die veröffentlichten Bedingungen sehen keine pauschale schriftliche
Vorabfreigabe vor. Für einen zulässigen privaten Gerätetest die eigene
App-API-ID und den API-Hash erst auf dem Gerät unter
**Einstellungen → Telegram-Verbindung** eingeben. Zugangsdaten und
Sitzungsdateien gehören weder in Buildargumente noch in Artefakte.
[Telegram-Client-Bedingungen](https://core.telegram.org/api/terms)

Für die private Installation mit einem regulären Telegram-Konto den
Release-Build mit Produktionsservern und aktivierter Anmeldung erstellen.
Anschließend mit dem eigenen Team signieren und installieren.

```sh
flutter build ios --release --no-codesign --dart-define=TEVELUM_TELEGRAM_LIVE_APPROVED=true
```

Für denselben Modus im nativen iOS-Workflow bei einem manuellen Lauf
`include_telegram_live` auswählen. Das Artefakt
`tevelum-ios-telegram-live` enthält die unsignierte
`Tevelum-Telegram-Live.ipa`.

Den Livepfad auf dem iPhone mit einem kontrollierten Konto prüfen

1. Anmelden, App vollständig beenden, neu öffnen und die bestehende
   Sitzung ohne erneute Codeeingabe bestätigen.
2. Die eigene private Testgruppe auswählen und zwei Themen in **Dateien**
   öffnen. Eine Testdatei in Thema A importieren und den bestätigten Upload
   in **Transfers** prüfen. In Thema B darf die Datei nicht erscheinen.
3. In Thema A die Datei herunterladen und nach **Dateien** exportieren.
   Größe und SHA-256 mit dem Original vergleichen. Anschließend abmelden
   und prüfen, dass keine kontogebundenen Telegram-Ansichten vorausgefüllt
   bleiben.


### Autorisierung mit offiziellen Test-DCs prüfen

Der getrennte iOS-Testmodus nutzt die Telegram-Testserver. Er verwendet
eigene lokale Telegram-Einstellungen und einen getrennten Tresor.
Mit der nativen iOS-Toolchain aus diesem Dokument den Gerätebuild erstellen

```sh
flutter build ios --release --no-codesign --dart-define=TEVELUM_TELEGRAM_TEST_DC=true
```

Den Gerätebuild privat signieren und installieren. Die eigene App-API-ID
und den API-Hash auf dem Gerät eingeben. Telegram veröffentlicht reservierte
Testnummern und die dazugehörigen Codes für die Testserver. Nur synthetische
Dateien verwenden. Die öffentlichen SideStore-Artefakte werden ohne diese
Buildoption erstellt.
[Telegram-Testautorisierung](https://core.telegram.org/api/auth#test-accounts)
