#!/bin/zsh -f
# Claude-Code-Hook (PermissionRequest): zeigt die Anfrage in der Notch und wartet auf Erlauben/Ablehnen.
# Ohne Antwort gibt er nichts aus, dann gilt der normale Dialog im Terminal.
exec 2>/dev/null
umask 077
input=$(cat)
here="${0:A:h}"
base="$HOME/Library/Application Support/MacNotch"
send() { print -r -- "$input" | /usr/bin/jq -c --arg e "$1" '.hook_event_name = $e' | "$here/claude-hook.sh" }
IFS=$'\t' read -r sid tool < <(print -r -- "$input" | /usr/bin/jq -r '[.session_id, .tool_name] | @tsv')
[[ "$sid" =~ '^[A-Za-z0-9-]+$' ]] || exit 0
/usr/bin/pgrep -xq MacNotch || exit 0

# Fragen und Pläne brauchen mehr als Ja/Nein: nur melden, geantwortet wird im Terminal.
if [[ "$tool" == (AskUserQuestion|ExitPlanMode) ]]; then send PermissionAsk; exit 0; fi

send PermissionRequest
# Ohne Terminal (claude -p, SDK) nicht warten.
IFS=$'\t' read -r tty cpid < <(/usr/bin/jq -r '[.tty // "-", .pid // 0] | @tsv' "$base/sessions/claude-$sid.json")
[[ "$tty" == tty* && "$cpid" -gt 1 ]] || exit 0

dir="$base/permissions"; mkdir -p "$dir"
id=$(/usr/bin/uuidgen)
req="$dir/$id.json" dec="$dir/$id.decision"
cleanup() { rm -f "$req" "$dec" "$dir/.$id" }
trap cleanup EXIT
trap 'cleanup; exit 0' TERM INT HUP
print -r -- "$input" | /usr/bin/jq -c --arg id "$id" --argjson pid $$ '
  (.tool_input // {}) as $t | def cut: if length > 20000 then .[0:20000] + "\n… (gekürzt, vollständig im Terminal)" else . end;
  {id: $id, session: ("claude-" + .session_id), agent: (.agent_id // null), agentType: (if .agent_id then .agent_type else null end), tool: .tool_name, cwd, pid: $pid, created: now,
   title: ($t.description // null),
   detail: ((if .tool_name == "Bash" or .tool_name == "Monitor" then ($t.command // ($t | tojson))
     elif .tool_name == "Edit" then ($t.file_path // "") + "\n" + (($t.old_string // "") | split("\n") | map("- " + .) | join("\n")) + "\n" + (($t.new_string // "") | split("\n") | map("+ " + .) | join("\n"))
     elif .tool_name == "Write" then ($t.file_path // "") + "\n" + ($t.content // "")
     else ($t | tojson) end) | cut)}' > "$dir/.$id" && [[ -s "$dir/.$id" ]] && mv "$dir/.$id" "$req" || exit 0

# Claude beendet den Hook nicht, wenn im Terminal geantwortet wird. Das zeigen zwei Dinge:
# das Ergebnis des Aufrufs im Transkript (auch bei Ablehnung) oder der bereits laufende Befehl.
# Subagents haben ein eigenes Transkript.
transcript=$(print -r -- "$input" | /usr/bin/jq -r 'if .agent_id then (.transcript_path | sub("\\.jsonl$"; "")) + "/subagents/agent-" + (.agent_id | ltrimstr("agent-")) + ".jsonl" else .transcript_path // empty end')
call=$(tail -c 2000000 "$transcript" | /usr/bin/jq -Rr --argjson in "$input" 'fromjson? | select(.type == "assistant")
  | .message.content[]? | select(.type == "tool_use" and .name == $in.tool_name) | . as $c
  | select($in.tool_input | contains($c.input)) | .id' | tail -1)
needle=""
if [[ "$tool" == Bash ]]; then
  needle=$(print -r -- "$input" | /usr/bin/jq -r '.tool_input.command | split("\n")[0]')
  needle=${${needle%%[\'\"\\]*}[1,80]}
  (( $#needle >= 6 )) || needle=""
fi
answered_in_terminal() {
  [[ -n "$call" ]] && tail -c 1000000 "$transcript" | grep -qF "\"tool_use_id\":\"$call\"" && return 0
  [[ -n "$needle" ]] && /bin/ps -axo ppid=,command= | grep -E "^ *$cpid " | grep -qF -- "$needle"
}

zmodload zsh/zselect
integer i
# 580 s, knapp unter dem Hook-Timeout von 600 s.
for (( i = 0; i < 2900; i++ )); do
  if [[ -s "$dec" ]]; then
    case "$(<"$dec")" in
      allow) print -r -- '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}' ;;
      deny)  print -r -- '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Vom Nutzer in MacNotch abgelehnt."}}}' ;;
    esac
    exit 0
  fi
  # App beendet, Claude beendet oder Anfrage erledigt: nicht weiter warten.
  [[ -e "$req" ]] && kill -0 "$cpid" || exit 0
  (( i % 5 )) || { answered_in_terminal && exit 0 }
  (( i % 25 )) || /usr/bin/pgrep -xq MacNotch || break
  zselect -t 20
done
send PermissionAsk
exit 0
