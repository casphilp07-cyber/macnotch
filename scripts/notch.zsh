# MacNotch: meldet lange Terminal-Befehle in der Notch. Wird aus ~/.zshrc geladen.
# Schwelle in Sekunden ändern: NOTCH_MIN_SECONDS=30 vor dem Laden setzen.
: ${NOTCH_MIN_SECONDS:=15}
typeset -ga NOTCH_IGNORE
(( $#NOTCH_IGNORE )) || NOTCH_IGNORE=(claude codex vim nvim vi nano emacs less more man ssh mosh tmux screen top htop btop watch tail python python3 ipython node irb psql sqlite3 mysql fg zsh bash)
path+=("${${(%):-%x}:A:h}/bin")
export PATH
zmodload zsh/datetime
zmodload -F zsh/files b:zf_mv b:zf_rm b:zf_mkdir
autoload -Uz add-zsh-hook
_notch_dir="$HOME/Library/Application Support/MacNotch/sessions"
_notch_id="term-$$"

# Status für die Notch-Seite „Coding“ schreiben: _notch_write status code
_notch_write() {
  [[ -d $_notch_dir ]] || zf_mkdir -p -m 700 $_notch_dir 2>/dev/null
  local cwd=${${PWD//\\/\\\\}//\"/\\\"} name=${${_notch_name//\\/\\\\}//\"/\\\"} tmp="$_notch_dir/.$_notch_id"
  { print -r -- "{\"id\":\"$_notch_id\",\"kind\":\"terminal\",\"status\":\"$1\",\"code\":$2,\"prompt\":\"$name\",\"cwd\":\"$cwd\",\"tty\":\"${TTY:t}\",\"pid\":$$,\"bundle\":\"$__CFBundleIdentifier\",\"started\":$_notch_start,\"updated\":$EPOCHREALTIME}" > $tmp &&
    zf_mv -f $tmp "$_notch_dir/$_notch_id.json" } 2>/dev/null
}
_notch_exit() { zf_rm -f "$_notch_dir/$_notch_id.json" 2>/dev/null }

_notch_preexec() {
  _notch_start=$EPOCHREALTIME
  _notch_name=""
  _notch_skip=0
  local -a w
  w=(${(z)1})
  # Variablen (FOO=bar) und sudo überspringen
  while (( $#w )) && [[ $w[1] == *=* || $w[1] == (sudo|time|env|nohup|caffeinate) ]]; do shift w; done
  (( $#w )) || { _notch_skip=1; return }
  _notch_name=${w[1]:t}
  # Interaktive Programme; "python skript.py" u. ä. zählt dagegen als normaler Befehl
  if (( ${NOTCH_IGNORE[(Ie)$_notch_name]} )); then
    [[ $_notch_name == (python|python3|node|bash|zsh) && $#w -gt 1 ]] || _notch_skip=1
  fi
  # Nur das Unterkommando zeigen, nie alle Argumente (könnten Passwörter enthalten)
  case $_notch_name in
    npm|pnpm|yarn|bun|git|swift|cargo|go|docker|brew|make|pip|pip3|conda|wrangler|npx|gh)
      [[ $w[2] == [a-z]* && $w[2] != *[=/:@]* ]] && _notch_name+=" $w[2]"
      [[ $w[2] == run && $w[3] == [a-z]* && $w[3] != *[=/@]* ]] && _notch_name+=" $w[3]" ;;
  esac
  (( _notch_skip )) || _notch_write running 0
}

_notch_precmd() {
  local code=$?
  [[ -n $_notch_start ]] || return 0
  local -i secs=$(( EPOCHREALTIME - _notch_start ))
  local name=$_notch_name skip=$_notch_skip
  # 130 = Ctrl-C, 146/148 = angehalten
  if (( skip || secs < NOTCH_MIN_SECONDS || code == 130 || code == 146 || code == 148 )); then
    _notch_exit; unset _notch_start; return 0
  fi
  if (( code == 0 )); then _notch_write done 0; else _notch_write failed $code; fi
  unset _notch_start
  local dur="$secs s"
  (( secs >= 60 )) && dur="$(( secs / 60 )) min $(( secs % 60 )) s"
  if (( code == 0 )); then
    command notch --done --session $_notch_id "$name · fertig" "$dur" &>/dev/null &!
  else
    command notch --failed --session $_notch_id "$name · fehlgeschlagen" "Code $code · $dur" &>/dev/null &!
  fi
}
add-zsh-hook preexec _notch_preexec
add-zsh-hook precmd _notch_precmd
add-zsh-hook zshexit _notch_exit
