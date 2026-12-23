#!/bin/zsh -f
# Claude-Code-Hook: hält den Sitzungsstatus für die Notch-Seite „Coding“ aktuell und meldet
# „fertig“ (Stop) und „wartet auf dich“ (Notification). Liest das Hook-JSON von stdin.
# Gibt nie etwas aus und endet immer mit 0, damit Claude nie blockiert wird.
exec 2>/dev/null
umask 077
input=$(cat)
dir="$HOME/Library/Application Support/MacNotch/sessions"
IFS=$'\t' read -r event id agent < <(print -r -- "$input" | /usr/bin/jq -r '[.hook_event_name, .session_id, .agent_id // ""] | @tsv')
[[ -n "$event" && "$id" =~ '^[A-Za-z0-9-]+$' ]] || exit 0
[[ -z "$agent" || "$agent" =~ '^[A-Za-z0-9_@.-]+$' ]] || exit 0
file="$dir/claude-$id.json"
if [[ "$event" == SessionEnd ]]; then rm -f "$file" "$dir/agent-$id-"*.json(N) "${dir:h}/status/claude-$id.json"; exit 0; fi
mkdir -p "$dir"
requests=("${dir:h}"/permissions/*.json(N))
# Offene Anfragen von $1 (Subagent-ID, leer = Hauptsitzung) sind erledigt; ihr Hook endet, sobald die Datei fehlt.
drop_requests() {
  (( $#requests )) || return
  local r; for r in $requests; do
    /usr/bin/jq -e --arg s "claude-$id" --arg a "$1" '.session == $s and (.agent // "") == $a' "$r" >/dev/null && rm -f "$r"
  done
}
case "$event" in
  # Kommt ohne Subagent-ID. Liegt die Anfrage schon in der Notch, ist alles gesagt.
  Notification) (( $#requests )) && grep -qF "\"session\":\"claude-$id\"" $requests && exit 0 ;;
  Stop) drop_requests "" ;;
  SubagentStop) drop_requests "$agent" ;;
  UserPromptSubmit)
    drop_requests ""
    # Fertige Subagents der letzten Runde ausblenden, im Hintergrund laufende behalten.
    for f in "$dir/agent-$id-"*.json(N); do /usr/bin/jq -e '.status == "done"' "$f" >/dev/null && rm -f "$f"; done ;;
esac

parent=""
if [[ -n "$agent" ]]; then
  # Subagents bekommen einen eigenen Eintrag unter ihrer Sitzung. Nur SubagentStart legt ihn an:
  # interne Helfer von Claude Code melden sich sonst als Unterpunkte.
  parent="$file"; file="$dir/agent-$id-$agent.json"
  [[ "$event" == SubagentStart || -s "$file" ]] || exit 0
elif [[ "$event" == Subagent* ]]; then exit 0
fi

old='{}'
[[ -s "$file" ]] && old=$(<"$file")
[[ "$event" == SubagentStart && -s "$parent" ]] && old=$(/usr/bin/jq -c '{pid, tty, bundle, cwd} | with_entries(select(.value != null))' "$parent")
pid=$(print -r -- "$old" | /usr/bin/jq -r '.pid // empty')
tty=""
if [[ "$event" == SessionStart || -z "$pid" ]] || ! kill -0 "$pid"; then
  # Den claude-Prozess über uns suchen; er kennt das Terminal (tty), der Hook selbst nicht.
  pid=""; p=$PPID
  while [[ -n "$p" && "$p" -gt 1 ]]; do
    read -r pp t comm < <(/bin/ps -o ppid=,tty=,comm= -p "$p")
    if [[ "${comm:t}" == claude* ]]; then pid=$p; [[ "$t" == tty* ]] && tty=$t; break; fi
    p=$pp
  done
fi

tmp="$dir/.claude-$id$agent.$$"
print -r -- "$input" | /usr/bin/jq -c --argjson old "$old" --arg pid "$pid" --arg tty "$tty" --arg bundle "$__CFBundleIdentifier" '
  def base: tostring | split("/") | last;
  def short: tostring | gsub("\\s+"; " ") | .[0:160];
  . as $in | .hook_event_name as $e | (.tool_input // {}) as $t
  | $old + {id: ("claude-" + .session_id), kind: "claude", updated: now,
      cwd: ($old.cwd // .cwd), transcript: (.transcript_path // $old.transcript)}
  | if ($in.agent_id // "") != "" then . + {id: ("agent-" + $in.session_id + "-" + $in.agent_id), kind: "agent",
      parent: ("claude-" + $in.session_id), agentType: ($in.agent_type // $old.agentType),
      transcript: (($in.transcript_path // "" | sub("\\.jsonl$"; "")) + "/subagents/agent-" + ($in.agent_id | ltrimstr("agent-")) + ".jsonl")} else . end
  | if $pid != "" then .pid = ($pid|tonumber) else . end
  | if $tty != "" then .tty = $tty else . end
  | if $bundle != "" then .bundle = $bundle else . end
  | if $e == "SessionStart" then (if $in.source == "compact" then . else .status = "idle" | .activity = null end)
    elif $e == "UserPromptSubmit" then .status = "running" | (if ($in.prompt | startswith("<")) then . else .prompt = ($in.prompt | short) end) | .started = now | .activity = null
    elif $e == "PreToolUse" then .status = "running" | .started = (.started // now)
      | .activity = (
          if $in.tool_name == "Bash" then ($t.description // "Befehl ausführen" | short)
          elif ($in.tool_name | IN("Edit","Write","NotebookEdit")) then "Bearbeitet " + ($t.file_path // $t.notebook_path // "" | base)
          elif $in.tool_name == "Read" then "Liest " + ($t.file_path // "" | base)
          elif ($in.tool_name | IN("Grep","Glob")) then "Durchsucht das Projekt"
          elif ($in.tool_name | IN("WebSearch","WebFetch")) then "Recherchiert im Web"
          elif ($in.tool_name | IN("Agent","Task")) then "Subagent: " + ($t.description // "" | short)
          else ($in.tool_name | base | gsub("^mcp__"; "") | gsub("__"; " · ") | short) end)
    elif $e == "SubagentStart" then .status = "running" | .started = now | .activity = null
    elif $e == "SubagentStop" then .status = "done" | .activity = null
    elif $e == "PostToolUse" then .status = "running"
    # inNotch: Anfrage liegt in der Notch; verschwindet sie, geht die App von einer Antwort aus.
    elif $e == "PermissionRequest" then .status = "waiting" | .inNotch = true
    elif $e == "PermissionAsk" then .status = "waiting" | .inNotch = false
    elif $e == "Notification" then .status = "waiting"
    elif $e == "Stop" then .status = "done" | .activity = null
    else . end' > "$tmp" && [[ -s "$tmp" ]] && mv -f "$tmp" "$file" || rm -f "$tmp"

notch="${0:A:h}/bin/notch"
cwd=$(print -r -- "$input" | /usr/bin/jq -r '.cwd // empty')
project=${${cwd:-$PWD}:t}
case "$event" in
  Stop)         "$notch" --done --session "claude-$id" "Claude Code · fertig" "$project" ;;
  Notification)
    [[ "$(print -r -- "$old" | /usr/bin/jq -r '.status')" == waiting ]] && exit 0
    "$notch" --waiting --session "claude-$id" "Claude wartet auf dich" "$project" ;;
  PermissionAsk) "$notch" --waiting --session "claude-$id" "Claude hat eine Frage" "$project" ;;
esac
exit 0
