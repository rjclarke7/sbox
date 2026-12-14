# Interactive POSIX shell hook for agent-sandbox-bootstrap.
# Installed to "${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/shell-hook.sh" (mode 0600).
# Must remain strictly POSIX sh-portable (works in sh, bash, and zsh).

if [ -d "$HOME/.local/bin" ]; then
  case ":${PATH:-}:" in
    *":$HOME/.local/bin:"*) ;;
    *) PATH="$HOME/.local/bin${PATH:+:$PATH}"; export PATH ;;
  esac
fi

_asb_enabled_agents="claude,codex,agy"
_asb_agents_file="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/enabled-agents"
if [ -f "$_asb_agents_file" ] && [ ! -L "$_asb_agents_file" ]; then
  _asb_uid="$(stat -f '%u' "$_asb_agents_file" 2>/dev/null || stat -c '%u' "$_asb_agents_file" 2>/dev/null || true)"
  if [ -n "$_asb_uid" ] && [ "$_asb_uid" = "$(id -u)" ]; then
    _asb_line=""
    if IFS= read -r _asb_line < "$_asb_agents_file" || [ -n "$_asb_line" ]; then
      _asb_line="$(printf '%s' "$_asb_line" | tr -d '[:space:]')"
      [ -n "$_asb_line" ] && _asb_enabled_agents="$_asb_line"
    fi
  fi
fi
unset _asb_agents_file _asb_uid _asb_line

_asb_run_tool() {
  _asb_tool="$1"; shift
  _asb_state_root="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}"
  _asb_disabled="$_asb_state_root/disabled"
  if [ -f "$_asb_disabled" ] && [ ! -L "$_asb_disabled" ]; then
    _asb_duid="$(stat -f '%u' "$_asb_disabled" 2>/dev/null || stat -c '%u' "$_asb_disabled" 2>/dev/null || true)"
    if [ -n "$_asb_duid" ] && [ "$_asb_duid" = "$(id -u)" ]; then
      unset _asb_state_root _asb_disabled _asb_duid
      _asb_rc=0
      command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      set -- "$_asb_rc"
      unset _asb_tool _asb_rc
      return "$1"
    fi
  fi
  unset _asb_state_root _asb_disabled _asb_duid
  if [ -x "$HOME/.local/bin/sbox" ]; then _asb_sbox="$HOME/.local/bin/sbox"
  elif [ -n "${HOMEBREW_PREFIX:-}" ]; then _asb_sbox="$HOMEBREW_PREFIX/bin/sbox"
  elif [ -x "/opt/homebrew/bin/sbox" ]; then _asb_sbox="/opt/homebrew/bin/sbox"
  elif [ -x "/usr/local/bin/sbox" ]; then _asb_sbox="/usr/local/bin/sbox"
  else _asb_sbox="$HOME/.local/bin/sbox"; fi
  if [ ! -x "$_asb_sbox" ]; then
    _asb_rt_sbox="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/runtime/scripts/sbox"
    if [ -x "$_asb_rt_sbox" ] && [ ! -L "$_asb_rt_sbox" ]; then
      printf '%s\n' "agent-sandbox: 'sbox' CLI not found (removed via 'brew uninstall sbox'?). Run '$_asb_rt_sbox uninstall' to clean up VMs and hooks, reinstall sbox, or run 'command $_asb_tool'." >&2
    else
      printf '%s\n' "agent-sandbox: 'sbox' binary not found at '$_asb_sbox'. Reinstall sbox, remove the hook from your shell rc file, or run 'command $_asb_tool'." >&2
    fi
    unset _asb_tool _asb_sbox _asb_rt_sbox
    return 127
  fi
  _asb_rc=0
  "$_asb_sbox" _gate "$_asb_tool" || _asb_rc=$?
  if [ "$_asb_rc" -eq 24 ]; then
    _asb_choice=""
    if ! IFS= read -r _asb_choice </dev/tty; then
      printf '\n%s\n' "agent-sandbox: aborted." >&2
      _asb_rc=130
    else
      _asb_rc=0
      "$_asb_sbox" _gate "$_asb_tool" --choice "$_asb_choice" || _asb_rc=$?
    fi
    unset _asb_choice
  fi
  case "$_asb_rc" in
    20) _asb_rc=0; "$_asb_sbox" "$_asb_tool" ${1+"$@"} || _asb_rc=$? ;;
    21) _asb_rc=0; "$_asb_sbox" --strict "$_asb_tool" ${1+"$@"} || _asb_rc=$? ;;
    22) _asb_rc=0; command "$_asb_tool" ${1+"$@"} || _asb_rc=$? ;;
  esac
  set -- "$_asb_rc"
  unset _asb_tool _asb_sbox _asb_rc
  return "$1"
}

for _asb_a in claude codex agy; do
  case ",$_asb_enabled_agents," in
    *,"$_asb_a",*)
      unalias "$_asb_a" 2>/dev/null || true
      eval "${_asb_a}() { _asb_run_tool ${_asb_a} \${1+\"\$@\"}; }"
      ;;
  esac
done
unset _asb_enabled_agents _asb_a
