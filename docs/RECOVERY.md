# TVL-Dateien wiederherstellen

Für die Wiederherstellung brauchst du das TVL-Manifest (`.tvlm`), alle
zugehörigen Fragmente (`.tvlf`) und den Wiederherstellungscode des Tresors.
Mit einem lokal eingerichteten Tresor kannst du das zugehörige Passwort
verwenden. Telegram-Zugangsdaten helfen für den Zugriff auf eine private
Gruppe, wenn die TVL-Dokumente nur dort gespeichert sind.

## Cloud-Tresor und Migration

1. In **Einstellungen** dasselbe Telegram-Konto verbinden, das auf das private
   Speicherforum zugreifen kann.
2. In **Dateien** auf **Tresor hinzufügen** und **Cloud-Tresor wiederherstellen**
   tippen, das Forum auswählen und den Wiederherstellungscode eingeben.
3. Ein neues Passwort für dieses Gerät festlegen. Beim Entsperren stellt Tevelum
   Ordner, Dateieinträge, Tresorgestaltung und Galerien aus dem verschlüsselten
   Verlauf des Themas **Tevelum Vault Index** wieder her. Face ID kann auf dem
   neuen Gerät eingerichtet werden.

Für die Migration eines bisherigen Tresors **Bisherigen Tresorschlüssel
übernehmen** auswählen und das bisherige Speicherforum angeben. Tevelum kopiert
die Ordnerstruktur und übernimmt die überprüfbaren TVL-Manifeste aus dem Forum.
Ein erneuter Lauf kann unter demselben Menüpunkt fehlende Einträge ergänzen.
Die ursprünglichen TVL-Dokumente und Backups bleiben erhalten. Ausschließlich
lokal exportierte Dateien müssen aus ihrer ursprünglichen Ablage hochgeladen
werden. Das Löschen eines Cloud-Eintrags entfernt diesen aus der synchronisierten
Ordnerstruktur. Die verschlüsselten Dokumente bleiben für weitere Verweise im
Telegram-Forum erhalten.

## In Tevelum

1. Auf einem frischen Gerät **Tresor wiederherstellen** öffnen, den
   Wiederherstellungscode eingeben und ein neues lokales Tresorpasswort setzen.
2. **TVL-Datei wiederherstellen** auswählen. Ein Manifest und seine Fragmente
   gemeinsam auswählen. Die Reihenfolge der Fragmente spielt keine Rolle.
3. Das Tresorpasswort eingeben. Bei mobilen Dateianbietern prüft die App das
   Ergebnis im privaten Cache und bietet anschließend den Export an.
4. Den Zielordner auswählen. Bei fehlenden oder beschädigten Fragmenten bleiben
   die TVL-Originale erhalten.

## Unabhängiger Offline-Decoder

Unter Linux benötigt der Referenzdecoder Python 3, libsodium und libzstd.
Einen vorhandenen Zielordner und die TVL-Dateien angeben. Der Decoder fragt
den Recovery-Code interaktiv verdeckt ab.

```bash
python3 tool/verify_tvl.py \
  --manifest /pfad/zur/datei.tvlm \
  --destination /pfad/zum/zielordner \
  /pfad/zum/fragment_000001.tvlf /pfad/zum/fragment_000002.tvlf
```

Der Decoder prüft Secretstream-Endtags, IDs, Größen und Hashes. Erst nach
erfolgreicher Prüfung veröffentlicht er die Datei unter ihrem authentifizierten
Namen. Eine vorhandene Zieldatei bleibt erhalten. Der Referenzpfad ist für die
Dateiwiederherstellung per TVR1-Code vorgesehen.

## Aufbewahrung

Sichere vollständige TVL-Sätze und den Recovery-Code an getrennten Orten.
Ein neuer lokaler TVL-Passwort-Wrapper ändert den Recovery-Code nicht.
Wenn der Recovery-Code kompromittiert wurde, schützt erst ein neuer Tresor
mit Neuverschlüsselung die neu erzeugten Dokumente gegenüber dem alten Code.
