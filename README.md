# MacNotch

Verwandelt die MacBook-Notch in eine „Dynamic Island“ (SwiftUI, macOS 14+, Apple Silicon).

## Bauen & starten
```sh
./build.sh
open build/MacNotch.app      # optional nach /Applications kopieren
```

## Funktionen
- **Notch-Zustände** Idle → Compact → Detail → Expanded mit Spring-Animationen, Hover-Effekt
- **Klick** auf die Notch öffnet Home, Maus raus schließt; Rechtsklick → Menü
- **Home-Seiten:** Musik (Apple Music/Spotify, Seek, Cover-Farbe), Timer, System (CPU/RAM/Akku), Heute (Kalender), Dateien, Ablage, Memo
- **Live-Aktivitäten:** Laufen mehrere, teilen sie sich die Notch: links Cover (bzw. Terminal-Symbol), rechts Zeit > Terminal-Status > Laden. Bei Musik + Timer + Terminal sitzt der Terminal-Status als Badge am Cover. Eine ungelesene Beendung (✓/✗) steht immer rechts, bis sie auf der Coding-Seite oder im Terminal-Tab gesehen wurde.
- **Passt sich dem Display an:** Größe und Form der Notch werden beim Start und bei jedem Displaywechsel gemessen. Ohne Notch (z. B. MacBook Neo, externer Monitor) erscheint eine schmale Insel, auf der alle Live-Aktivitäten nebeneinander stehen; ein Klick öffnet die jeweilige Seite. Ausprobieren auf einem MacBook mit Notch: `MACNOTCH_FLAT=1 build/MacNotch.app/Contents/MacOS/MacNotch`
- **Weicht Menüs aus:** Fährt die Maus neben der geschlossenen Notch in die Menüleiste, zieht sie sich zurück. Wo die Lage der Menüs bekannt ist (Terminal, Safari, Vorschau und alle Apps, die unter Einstellungen → Notch erlaubt sind), weicht sie schon vorher aus, falls ein Menü im Weg ist: Symbol und Text rücken auf die freie Seite, ist nirgends Platz, bleibt ein farbiger Strich unter der Notch. Ohne Notch rutscht die Insel zur Seite. Größere Meldungen dürfen Menüs kurz verdecken
- **Meldungen** haben Vorrang vor Live-Aktivitäten, warten aufeinander und erscheinen bei offener Notch oben im Kopfbereich
- **Alerts:** Lautstärke, Ladegerät an/ab, Akku schwach, Timer fertig
- **Dateien:** zuletzt geöffnete (30 Tage) und neu gespeicherte oder geänderte (7 Tage) Dateien und Ordner über Spotlight; in Git-Projekten zählt nur das Öffnen. Klick öffnet, Herausziehen geht auch, ⌘-Klick wählt mehrere aus, ⇧-Klick einen Bereich (auch in der Ablage und bei Screenshots)
- **Ablage:** Eine Datei auf die Notch ziehen öffnet die Seite und legt sie ab (nur ein Verweis, das Original bleibt am Ort). Dazu Screenshots und Bildschirmaufnahmen der letzten 30 Tage, egal wo im Benutzerordner sie gespeichert werden, und ein Zwischenablage-Verlauf (aus, bis man ihn einschaltet; 10, 20 oder 50 Einträge, einzelne Apps und iPhone-Inhalte ausnehmbar, nur bis zum Beenden, ohne als vertraulich markierte Inhalte)
- **Zurückholen:** `⌥⌘Z` (änderbar) öffnet beendete Apps und geschlossene Fenster wieder, im Browser den letzten Tab (über dessen `⇧⌘T`). Mehrmals drücken geht weiter zurück; die Liste steht in der Ablage unter „Geschlossen“ und gilt bis zum Beenden von MacNotch. Fenster und Tabs brauchen die Berechtigung „Bedienungshilfen“. Nicht möglich: ungespeicherte Inhalte und Fenster ohne Datei, solange die App noch andere Fenster offen hat
- **Anpassbar:** Einstellungen → Funktionen: Reihenfolge per Drag-and-drop, einzelne Funktionen ausschalten (dann auch ohne Meldungen; bei Coding gilt das auch für `done`, `failed` und `waiting`)
- **Töne** für Fokus, Kalender und Coding einzeln oder ganz abschaltbar
- **URL-Schema** für eigene Hooks:
  - `macnotch://done?agent=Claude%20Code&project=Name`
  - `macnotch://failed?title=…&subtitle=…` / `macnotch://waiting?title=…&subtitle=…`
  - `macnotch://notify?title=…&subtitle=…&symbol=bell.fill`
  - `macnotch://settings`
  - `macnotch://open?page=media|timer|stats|calendar|tasks|files|shelf|coding|memo`

## Coding-Seite
Zeigt Claude-Code-Sitzungen und längere Terminal-Befehle live; Klick holt den Terminal-Tab nach vorn (Terminal, iTerm).
Subagents stehen als Unterpunkte bei ihrer Sitzung.
Status liegt als JSON in `~/Library/Application Support/MacNotch/sessions/`, geschrieben von `scripts/claude-hook.sh` und `scripts/notch.zsh`.

Freigaben: `scripts/permission-hook.sh` (Hook `PermissionRequest`) legt die Anfrage in `…/MacNotch/permissions/` ab und wartet auf
Erlauben/Ablehnen. Das geht absichtlich nicht über `macnotch://`, sonst könnten Webseiten Befehle freigeben.
Kontext und Limits: `scripts/statusline.sh` (Einstellung `statusLine`), gibt selbst nichts aus.

## Claude Code
Menüleiste → „Einstellungen …“ → Coding → „Konfiguration kopieren“ und in `~/.claude/settings.json` einfügen
(vorhandene Hooks wie `SessionStart` zusammenführen).

## Terminal
In `~/.zshrc`: `source ~/Dev/Macnotch/scripts/notch.zsh`
- Befehle ab 15 s (`NOTCH_MIN_SECONDS`) melden Erfolg oder Fehler; Ausnahmen in `NOTCH_IGNORE`
- Eigene Meldung: `notch [--done|--failed|--waiting] "Titel" "Untertitel"`

Entfernen: die Zeile aus `~/.zshrc` und `statusLine` und alle Hooks mit `claude-hook.sh`/`permission-hook.sh` aus `~/.claude/settings.json` löschen.
