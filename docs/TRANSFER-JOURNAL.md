# Telegram-Transferjournal

Neue Uploads, nachträgliche Verschlüsselungen und Archivtransfers verwenden ein verschlüsseltes, versioniertes Journal im Hauptthema des gebundenen Forums. Die Nachrichten verwenden den vorhandenen TVL-Container für `.tvlo`-Dokumente. Einträge enthalten die Transfer-ID, das Ziel, nach Möglichkeit die Telegram-Quelle und pro Fragment die bestätigte Nachricht samt Prüfsumme. Lokale Pfade, native temporäre Nachrichten-IDs, Schlüssel und Dateiinhalt werden nicht synchronisiert. Die Datei- und Ordnersicherung verwendet ihr bisheriges Format.

Bei konkurrierenden Fortsetzungen entscheidet die Reihenfolge bestätigter Telegram-Nachrichten über den Sendeversuch pro Fragment. Ein bestätigter Sendeversuch wird anhand der gespeicherten Nachricht übernommen. Nach verlorener Bestätigung ist eine Fortsetzung möglich, sobald das Fragment eindeutig über seine Prüfsumme in Telegram wiedergefunden wird. Wenn Telegram das Ergebnis nicht belegen kann, bleibt der Versuch offen. Ein zweiter Versand oder eine automatische Löschung findet dann nicht statt. Ein eindeutig abgewiesener Versuch kann nach der Wartezeit erneut beansprucht werden.

Unter **Gespeicherte Uploads** lassen sich offene Jobs finden und nach Auswahl derselben unveränderten Quelle fortsetzen. Eine bestätigte Bereinigung prüft jede zu löschende Nachricht anhand des Journals und lässt das Original unberührt. Bereits vor der Umstellung begonnene Uploads behalten ihren lokalen Wiederaufnahmeweg. Das Journal setzt ein beschreibbares Hauptthema ohne automatische Löschung voraus. Bei unvollständiger Historie, entfernten Journaleinträgen oder fehlender Quelle kann die Wiederaufnahme eine erneute Prüfung erfordern.

## Geräteabnahme

Die automatisierten Tests verwenden simulierte Telegram-Transporte und prüfen unter anderem zwei unabhängige lokale Tresorinstallationen, konkurrierende Fortsetzung, verlorene Bestätigung, fehlende Quelle, geänderte Container, Fremdschlüssel und den regulären Abschluss. Eine Live-Abnahme auf physischen iPhones und iPads, einschließlich SideStore-Signierung, geschützter Telegram-Inhalte und Cachebereinigung nach einem abrupten App-Abbruch, erfordert entsprechend eingerichtete Testgeräte und Telegram-Konten. Sie wurde in der Cloud-Umgebung nicht ausgeführt.

## Direktdateien und ältere Uploads

Der verschlüsselte Offline-Katalog speichert Metadaten und den zuletzt erkannten Dateistatus. Die Galerie lädt Bilder und Videos erst beim Öffnen. Das Kopieren verwendet Telegrams serverseitige Medienkopie. Beim Verschieben in ein anderes Thema wird die ursprüngliche Nachricht erst nach verifizierter Kopie und bestätigter Ordnerzuordnung entfernt. Der Papierkorb bindet jede Löschfreigabe an die ausgewählte Medienrevision. Ordnerzuordnungen und Papierkorbstatus verwenden die bestehenden verschlüsselten Ordnerdatensätze. Der Offline-Katalog für Direktdateien wird aus Telegram wieder aufgebaut.

Ältere lokale Uploads erscheinen unter „Gespeicherte Uploads“. Beim Fortsetzen auf dem Ursprungsgerät werden bereits akzeptierte Fragmente anhand ihrer Telegram-Nachrichten und Container-Hashes geprüft und in das verschlüsselte Transferjournal übernommen. Andere Geräte können erst nach Abschluss dieser Übernahme weitersenden. Fehlt der Nachweis für einen älteren Sendeversuch oder eine Medienkopie, bleibt der Vorgang stehen. Die App sendet ihn nicht erneut und erhält die Quelle.

Native Vorschauen für unterstützte Videoformate nutzen AVKit auf iOS und den Systemdecoder auf Android. Die App gibt temporäre Vorschauen beim Schließen frei. Tests mit Live-Telegram sowie auf physischen iPhones, iPads und Android-Geräten sind in der Linux-Entwicklungsumgebung nicht durchführbar.
