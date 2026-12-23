#!/bin/zsh -f
# Claude-Code-Statuszeile: gibt nichts aus, sondern reicht Kontext und Nutzungslimits an MacNotch weiter.
exec 2>/dev/null
umask 077
input=$(cat)
base="$HOME/Library/Application Support/MacNotch"
sid=$(print -r -- "$input" | /usr/bin/jq -r '.session_id // empty')
[[ "$sid" =~ '^[A-Za-z0-9-]+$' ]] || exit 0
mkdir -p "$base/status"
put() { [[ -s "$1" ]] && mv -f "$1" "$2" || rm -f "$1" }
print -r -- "$input" | /usr/bin/jq -c '{context: .context_window.used_percentage, updated: now}' > "$base/status/.$sid.$$"
put "$base/status/.$sid.$$" "$base/status/claude-$sid.json"
old='{}'; [[ -s "$base/limits.json" ]] && old=$(<"$base/limits.json")
# Mehrere Sitzungen melden dieselben Limits, ältere evtl. veraltet: im selben Fenster zählt der höchste Wert.
print -r -- "$input" | /usr/bin/jq -c --argjson old "$old" '
  def newer($o; $n): if $n == null then $o elif $o == null then $n
    elif $n.resets_at > $o.resets_at + 300 then $n elif $o.resets_at > $n.resets_at + 300 then $o
    elif $n.used_percentage >= $o.used_percentage then $n else $o end;
  .rate_limits as $r | select($r != null)
  | {five_hour: newer($old.five_hour; $r.five_hour), seven_day: newer($old.seven_day; $r.seven_day)}' > "$base/.limits.$$"
put "$base/.limits.$$" "$base/limits.json"
exit 0
