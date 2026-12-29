# Kindle ↔ CWA: Löschabgleich

Lokale Erweiterung des bereits installierten Shelf Sync. Der Kindle bleibt auf dem CWA-Regal „sync to kindle“ und synchronisiert weiterhin automatisch. Ohne Opt-in (`mirror_removed`) verhält sich Shelf Sync wie bisher. Der Schalter ist auch im Shelf-Sync-Menü verfügbar.

- Nur in `/mnt/us/Books` (auch `/mnt/base-us/Books`) und nur bei einem vollständigen erfolgreichen Abruf des Regals. Eine Abfrage der Bibliotheksstatistik und ein bekannter UUID-Treffer prüfen, ob der CWA-Endpunkt funktioniert. Erst wenn CWA die konkrete UUID als nicht vorhanden meldet, kann eine verfolgte Datei verschoben werden. Nur vom Regal entfernte, aber noch in der Bibliothek vorhandene Bücher bleiben auf dem Kindle.
- EPUBs müssen die zugehörige UUID in ihren Metadaten tragen. Für neu heruntergeladene andere Formate merkt sich das Plugin eine Dateisignatur. Mehrdeutige Dateinamen, unbekannte Dateien und das derzeit offene Buch werden nicht verschoben. Lesestand und Notizen bleiben unangetastet.
- Formatpräferenzen gelten für neue Downloads. Vorhandene Bücher werden nur im gleichen Format aktualisiert. Gleichnamige Downloads bekommen eindeutige Dateinamen; bestehende Dateien werden nur bei nachgewiesener EPUB-Identität übernommen.
- Wiederherstellung: Die Dateien liegen im versteckten Kindle-Ordner `.shelfsync-trash/<UUID>/`. Die Buchdatei zurück nach `Books/` kopieren oder das Buch in Calibre wiederherstellen und erneut aufs Regal setzen. Keine dauerhafte Löschung durch das Plugin.
- Einmaliger Nachlauf für alte Downloads: `python3 archive_existing.py --mount /media/Kindle --host calibre-server.local --library /path/to/calibre-library` zeigt die per UUID oder Dateihash im Calibre-Papierkorb nachgewiesenen Treffer. `--apply ANZAHL` verschiebt nur genau so viele verifizierte Treffer und protokolliert ihre ursprünglichen Pfade.

Die Änderungen liegen im Branch `kindle-cwa-mirror`, auf Basis von Upstream-Commit `c445bfb`. `git fetch upstream` lädt Aktualisierungen, ohne den lokalen Patch oder die Kindle-Installation zu ändern. Ein direktes Plugin-Update auf dem Kindle kann die Erweiterung überschreiben. Die ursprünglichen Plugin-Dateien sind über `upstream/main` bzw. in `stock/` verfügbar; Zugangsdaten und Geräteeinstellungen werden nicht versioniert.

Für ein Update auf dem Kindle den kompletten Ordner `shelfsync.koplugin` unter `koreader/plugins/` ersetzen, `koreader/settings/` unverändert lassen und KOReader vollständig neu starten.

```sh
make test
```
