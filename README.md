# FS25 AutoSectionControl

Automatische Teilbreitenschaltung für den Landwirtschafts-Simulator 25. Autor: Fab7331.

## Funktionen

**Feldspritzen** (jedes Füllgut: Herbizid, Flüssigdünger, Kalk ...)
- Teilbreiten schalten über bereits behandelter Fläche und außerhalb von Feldern ab, sonst wieder ein.
- Gestängeführung: Das Gestänge fährt hoch, wenn die Spritze aus ist oder alle Teilbreiten aus sind (z. B. am Vorgewende). Beim Weiterspritzen geht es auf die gemerkte Arbeitshöhe zurück. Min/Max werden im HUD mit SET gesetzt.
- Ausbringmenge in l/ha per HUD einstellbar (nicht bei Precision Farming, das regelt die Menge selbst).
- Signalton beim automatischen Ab- und Einschalten (im HUD abschaltbar).

**Düngerstreuer und Gülle-Gestänge** (SpreaderSectionControl, nur mit manueller Teilbreitenschaltung)
- Geschaltet wird von außen nach innen, an der Feldgrenze wird nicht weiter gestreut.
- Die von Hand eingestellte Arbeitsbreite ist die Obergrenze.
- Die Menge folgt der Fahrgeschwindigkeit.

**HUD** (Größe folgt der HUD-Skalierung des Spiels)
- Teilbreiten-Balken, Automatik an/aus, Ton, Ausbringmenge, Gestängeführung.
- Hektarzähler: heute (beginnt jeden Spieltag bei 0, mit RESET) und gesamt (nicht zurücksetzbar). Pro Fahrzeug gespeichert.
- Mit `x` ausblenden, mit Strg + J wieder einblenden.

Die behandelte Fläche wird pro Füllgut gespeichert. Multiplayer wird unterstützt.

## Steuerung

| Taste | Aktion |
|---|---|
| Strg + K | Automatik an/aus (Feldspritze) |
| T | Automatik an/aus (Streuer, Gülle-Gestänge) |
| Strg + L | Behandelte Fläche für das aktuelle Füllgut zurücksetzen |
| Strg + J | Maus-Modus: HUD verschieben, Knöpfe anklicken |

## Installation

Den Ordner als ZIP packen (`modDesc.xml` im Hauptverzeichnis der ZIP) und nach `Documents\My Games\FarmingSimulator2025\mods` kopieren.

## Hinweis

Neue Funktionen sind nicht alle im Spiel getestet. Fehler bitte mit der `log.txt` melden.
