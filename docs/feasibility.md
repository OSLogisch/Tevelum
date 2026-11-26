# Technische Machbarkeit

Stand 26. November 2026 · Phase 0a gemäß [Masterplan](../MASTERPLAN.md).

## Repository und lokale Toolchain

Die Implementierung basiert auf `origin/main` bei `a82a1fc6382ff41ea1e41582d266908faecc1a1d`. Dort lagen `MASTERPLAN.md` und `README.md`. Der lokale Branch `work` wurde auf diesen Stand vorgezogen. `git status --short` war vor den Implementierungsänderungen leer.

| Prüfung | Ergebnis der Bestandsaufnahme |
| --- | --- |
| `uname -sm` | Linux x86_64 |
| `git --version`, `java -version`, `gcc --version` | Git 2.56.1, OpenJDK 21.0.13, GCC 14.2.0 |
| `command -v` für Flutter, Dart, CMake, Clang, Ninja, adb und Xcode | Bei der Erstprüfung fehlten alle sieben Werkzeuge im PATH. `flutter doctor -v` bleibt auf den eingerichteten Zielhosts nachzuholen. |
| `ldconfig -p`, `dpkg-query -W`, `pkg-config --modversion` | Linux-Laufzeitbibliotheken für libsodium 1.0.18, Zstd 1.5.7 und SQLite 3.46.1 waren vorhanden. `pkg-config` fand nur Zstd. Die Systembibliotheken sind Kandidaten für lokale Funktionsprüfungen. |

## Zielplattformen

Flutter und TDLib dokumentieren Unterstützung für die Zielplattformen. Die endgültigen Mindestversionen hängen von der gepinnten Kombination, den nativen Bibliotheken und dem Pakettest ab. [Flutter-Plattformmatrix](https://docs.flutter.dev/reference/supported-platforms) · [TDLib](https://core.telegram.org/tdlib)

| Ziel | Build und Gerät | Nachweis der nativen Schlüsselspeicherung | Stand |
| --- | --- | --- | --- |
| Android | Android SDK und NDK, Java, Gradle, gepinnte Flutter-Revision. APK auf physischem arm64-Gerät und x86_64-Emulator prüfen. Native Bibliotheken auf 16-KiB-Seitenkompatibilität prüfen. [Flutter Android](https://docs.flutter.dev/platform-integration/android/setup) | Android Keystore, Neustart und Backup-/Transferausschluss. Optionale Entsperrung auf realem Gerät prüfen. [Android Keystore](https://developer.android.com/privacy-and-security/keystore) | Build und Geräteprüfung ausstehend |
| iPhone | macOS, Xcode und gepinnte Flutter-Revision. Unsigned Release-Build und anschließend privat signierte Installation. [Flutter iOS](https://docs.flutter.dev/platform-integration/ios/setup) | Gerätegebundene Keychain, geschütztes Sessionverzeichnis, Neustart und Verhalten bei Sperre. [Apple Keychain](https://developer.apple.com/documentation/security/keychain-services) | Build und Geräteprüfung ausstehend |
| iPad | Gleiches iOS-Target, separat auf einem iPad installieren und Split View, Hintergrundwechsel und Wiederöffnung testen. [Flutter iOS](https://docs.flutter.dev/platform-integration/ios/setup) | Gerätegebundene Keychain separat auf iPad prüfen. [Apple Keychain](https://developer.apple.com/documentation/security/keychain-services) | Build und Geräteprüfung ausstehend |
| Windows x64 | Windows mit Visual Studio C++-Desktop-Workload und Windows-SDK. Release-Ordner auf frischem x64-System unter Standardbenutzer starten. [Flutter Windows](https://docs.flutter.dev/platform-integration/windows/setup) | Benutzergebundene DPAPI und ACL für private Dateien. Wiederöffnung und Zugriff aus zweitem Konto prüfen. [Microsoft DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata) | Build und Geräteprüfung ausstehend |

## Abhängigkeiten und Lizenzen

Die Tabelle hält die vorgesehenen Upstream-Lizenzen fest. Für Phase 0b stehen exakte Revisionen, Quellhashes, Lizenzdateien der gewählten Stände, transitive native Abhängigkeiten, Sicherheitsmeldungen und gepackte Release-Smokes aus.

| Baustein | Lizenz | Herkunft und Prüfumfang |
| --- | --- | --- |
| Flutter mit Dart | BSD-3-Clause | SDK-Revision samt gebündeltem Dart protokollieren. [Flutter-Lizenz](https://github.com/flutter/flutter/blob/master/LICENSE) · [Dart-Lizenz](https://github.com/dart-lang/sdk/blob/main/LICENSE) |
| TDLib | Boost Software License 1.0 | `tdjson` und API-Schema aus identischem Commit bauen. CMake, C++-Compiler, OpenSSL und Zlib in der Buildmatrix erfassen. [TDLib-Upstream](https://github.com/tdlib/td) |
| libsodium und Dart-Binding `sodium` | ISC und BSD-3-Clause | Secretstream, Generic Hash, Argon2id, AEAD und native Speicherfunktionen im gepackten Build prüfen. [libsodium](https://github.com/jedisct1/libsodium/blob/master/LICENSE) · [sodium](https://pub.dev/packages/sodium/license) |
| libzstd | BSD-3-Clause als Lizenzoption | Native Frame-API, Fensterlimit und ABI je Ziel prüfen. [Zstd-Lizenz](https://github.com/meta/zstd/blob/dev/LICENSE) |
| SQLite und Dart-Binding `sqlite3` | Public Domain und MIT | SQLite-Version des ausgelieferten Binaries und Funktionsumfang der benutzten Erweiterungen prüfen. [SQLite](https://sqlite.org/copyright.html) · [sqlite3](https://pub.dev/packages/sqlite3/license) |
| `flutter_secure_storage` | BSD-3-Clause | Schutzklasse pro Ziel und verwendeter nativer Implementierung nachweisen. [Plugin-Lizenz](https://pub.dev/packages/flutter_secure_storage/license) |
| `file_selector` | BSD-3-Clause | Picker-Funktion und Provider-Streaming separat prüfen. [Plugin-Lizenz](https://pub.dev/packages/file_selector/license) |

Die Projektlizenz bleibt gemäß Masterplan beim Rechteinhaber.

## Telegram-Live-Gate

| Quelle | Bedeutung für Tevelum |
| --- | --- |
| [Client-API-Bedingungen](https://core.telegram.org/api/terms) §§ 1.3, 1.4 | Grundlegende Telegram-Funktionen und Interoperabilität müssen erwartungsgemäß funktionieren. Aktionen verlangen Wissen und Zustimmung der Nutzer. Für den vorgesehenen spezialisierten Datei-Client ohne Messenger-Funktionsumfang bleibt die Anwendbarkeit von § 1.3 offen. |
| [Client-API-Bedingungen](https://core.telegram.org/api/terms) §§ 2.1–2.4 und [App-Registrierung](https://core.telegram.org/api/obtaining_api_id) | Eigene App-ID, sichtbarer Hinweis auf die Telegram-API und eigenständige Marke. API-Werte bleiben gemäß Masterplan in der privaten lokalen Laufzeitkonfiguration. |
| [Allgemeine Bedingungen](https://telegram.org/tos) und [Datei-API](https://core.telegram.org/api/files) | Spam- und Missbrauchsregeln beachten. Anbietergrenzen und serverseitige Wartezeiten respektieren. |
| [Bot-Bedingungen](https://telegram.org/tos/bot-developers) § 5.2(e) | Das Cloud-Speicher-Beispiel steht in den Regeln für die Bot-Plattform. Der geplante Betrieb verwendet einen direkten TDLib-Client mit persönlichem Konto. Die Einordnung unter den Client-Bedingungen bleibt separat offen. |

**Status: offen.** Vor echten Konto- und Live-Tests dokumentiert der Projektverantwortliche die Zulässigkeitsentscheidung samt Geltungsbereich. Bei fortbestehendem Konflikt ist gemäß Masterplan eine Klärung durch Telegram oder eine qualifizierte Prüfung erforderlich. Diese Bestandsaufnahme umfasst ausschließlich öffentliche Dokumentation und lokale Toolchain-Prüfungen. Offline-Entwicklung, Fake-TDLib-Tests sowie native ABI- und Secure-Store-Prüfungen können weiterlaufen. [Masterplan, Abschnitte 10.5 und 22](../MASTERPLAN.md)
