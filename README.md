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
- **Home-Seiten:** Musik (Apple Music/Spotify, Seek, Cover-Farbe), Timer, System (CPU/RAM/Akku), Heute (Kalender), Tray/AirDrop, Memo
- **Live-Aktivitäten:** Laufen mehrere, teilen sie sich die Notch: links Cover (bzw. Terminal-Symbol), rechts Zeit > Terminal-Status > Laden. Bei Musik + Timer + Terminal sitzt der Terminal-Status als Badge am Cover. Eine ungelesene Beendung (✓/✗) steht immer rechts, bis sie auf der Coding-Seite oder im Terminal-Tab gesehen wurde.
- **Meldungen** haben Vorrang vor Live-Aktivitäten, warten aufeinander und erscheinen bei offener Notch oben im Kopfbereich
- **Alerts:** Lautstärke, Ladegerät an/ab, Akku schwach, Timer fertig
- **Dateien zur Notch ziehen** öffnet automatisch die Tray
- **URL-Schema** für eigene Hooks:
  - `macnotch://done?agent=Claude%20Code&project=Name`
  - `macnotch://failed?title=…&subtitle=…` / `macnotch://waiting?title=…&subtitle=…`
  - `macnotch://notify?title=…&subtitle=…&symbol=bell.fill`
  - `macnotch://settings`
  - `macnotch://open?page=media|timer|stats|calendar|tasks|coding|memo`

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
