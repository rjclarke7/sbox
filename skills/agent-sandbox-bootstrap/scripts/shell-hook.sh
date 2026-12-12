# Interactive POSIX shell hook for agent-sandbox-bootstrap.
# Installed to "${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/shell-hook.sh" (mode 0600).
# Must remain strictly POSIX sh-portable (works in sh, bash, and zsh).

case ":${PATH:-}:" in
  *":$HOME/.local/bin:"*) ;;
  *)
    PATH="$HOME/.local/bin${PATH:+:$PATH}"
    export PATH
    ;;
esac

_asb_is_owned_regular_file() {
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  _asb_file_uid="$(stat -f '%u' "$1" 2>/dev/null || stat -c '%u' "$1" 2>/dev/null || id -u)"
  [ "$_asb_file_uid" = "$(id -u)" ]
}

_asb_enabled_agents="claude,codex,agy"
_asb_agents_file="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/enabled-agents"
if _asb_is_owned_regular_file "$_asb_agents_file"; then
  if IFS= read -r _asb_enabled_line < "$_asb_agents_file"; then
    [ -n "$_asb_enabled_line" ] && _asb_enabled_agents="$_asb_enabled_line"
  fi
fi
unset _asb_agents_file _asb_enabled_line _asb_file_uid

case ",$_asb_enabled_agents," in
  *,claude,*) unalias claude 2>/dev/null || true ;;
esac
case ",$_asb_enabled_agents," in
  *,agy,*) unalias agy 2>/dev/null || true ;;
esac
case ",$_asb_enabled_agents," in
  *,codex,*) unalias codex 2>/dev/null || true ;;
esac

_asb_realpath() {
  if command -v realpath >/dev/null 2>&1; then
    realpath "$1" 2>/dev/null || printf '%s\n' "$1"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null || printf '%s\n' "$1"
  else
    (cd -P -- "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
  fi
}

_asb_is_under() {
  # Returns 0 if $1 equals $2 or is strictly inside directory $2.
  if [ "$1" = "$2" ]; then
    return 0
  fi
  if [ "$2" = "/" ]; then
    case "$1" in
      /*) return 0 ;;
      *) return 1 ;;
    esac
  fi
  case "$1" in
    "$2"/*) return 0 ;;
    *) return 1 ;;
  esac
}

_asb_lookup_pref() {
  # Sets _asb_pref_mode and _asb_pref_path for (_asb_cwd_real, _asb_project_root, _asb_in_git_repo).
  _asb_pref_mode=""
  _asb_pref_path=""
  _asb_best_len=-1

  _asb_state_root="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}"
  _asb_prefs_file="$_asb_state_root/dir-prefs"
  _asb_is_owned_regular_file "$_asb_prefs_file" || return 0

  _asb_tab="$(printf '\t')"
  while IFS= read -r _asb_line || [ -n "$_asb_line" ]; do
    [ -n "$_asb_line" ] || continue
    case "$_asb_line" in
      \#*) continue ;;
      *"$_asb_tab"*)
        _asb_p_mode="${_asb_line%%"$_asb_tab"*}"
        _asb_p_path="${_asb_line#*"$_asb_tab"}"
        ;;
      *)
        continue
        ;;
    esac

    [ -n "$_asb_p_path" ] || continue
    if [ -d "$_asb_p_path" ]; then
      _asb_p_path="$(_asb_realpath "$_asb_p_path")"
    fi
    case "$_asb_p_path" in
      /) ;;
      */)
        while :; do
          case "$_asb_p_path" in
            /) break ;;
            */) _asb_p_path="${_asb_p_path%/}" ;;
            *) break ;;
          esac
        done
        ;;
    esac

    case "$_asb_p_mode" in
      host)
        if [ "$_asb_cwd_real" = "$_asb_p_path" ]; then
          if [ "${#_asb_p_path}" -ge "$_asb_best_len" ]; then
            _asb_best_len="${#_asb_p_path}"
            _asb_pref_mode="host"
            _asb_pref_path="$_asb_p_path"
          fi
        fi
        ;;
      vm-dev|strict)
        if _asb_is_under "$_asb_cwd_real" "$_asb_p_path"; then
          # Block parent rule if inside a git repo strictly deeper than pref_path
          if [ "$_asb_in_git_repo" -eq 1 ] && [ "$_asb_project_root" != "$_asb_p_path" ] && _asb_is_under "$_asb_project_root" "$_asb_p_path"; then
            continue
          fi
          if [ "${#_asb_p_path}" -ge "$_asb_best_len" ]; then
            _asb_best_len="${#_asb_p_path}"
            _asb_pref_mode="$_asb_p_mode"
            _asb_pref_path="$_asb_p_path"
          fi
        fi
        ;;
      *)
        # Ignore unknown/malformed modes; never default to host.
        continue
        ;;
    esac
  done < "$_asb_prefs_file"
}

_asb_save_pref() {
  _asb_save_mode="$1"
  _asb_save_path="$2"
  _asb_state_root="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}"
  _asb_prefs_file="$_asb_state_root/dir-prefs"
  _asb_tab="$(printf '\t')"

  (
    umask 077
    mkdir -p "$_asb_state_root"
    chmod 0700 "$_asb_state_root"
  ) || return 1

  _asb_tmp="$(
    umask 077
    mktemp "$_asb_state_root/.dir-prefs.XXXXXX"
  )" || return 1

  if [ -f "$_asb_prefs_file" ]; then
    while IFS= read -r _asb_line || [ -n "$_asb_line" ]; do
      [ -n "$_asb_line" ] || continue
      case "$_asb_line" in
        *"$_asb_tab"*)
          _asb_existing_path="${_asb_line#*"$_asb_tab"}"
          if [ "$_asb_existing_path" = "$_asb_save_path" ]; then
            continue
          fi
          printf '%s\n' "$_asb_line" >> "$_asb_tmp"
          ;;
        *)
          printf '%s\n' "$_asb_line" >> "$_asb_tmp"
          ;;
      esac
    done < "$_asb_prefs_file"
  fi

  printf '%s\t%s\n' "$_asb_save_mode" "$_asb_save_path" >> "$_asb_tmp"
  chmod 0600 "$_asb_tmp"
  mv -f "$_asb_tmp" "$_asb_prefs_file"
}

_asb_warn_if_multi_repo_parent() {
  [ "$_asb_in_git_repo" -eq 0 ] || return 0
  if [ -n "${ZSH_VERSION:-}" ]; then
    setopt LOCAL_OPTIONS NULL_GLOB 2>/dev/null || true
  fi
  _asb_repo_count=0
  _asb_repo_list=""
  for _asb_child in "$_asb_project_root"/*; do
    [ -d "$_asb_child" ] || continue
    if [ -e "$_asb_child/.git" ]; then
      _asb_repo_count=$((_asb_repo_count + 1))
      _asb_repo_name="${_asb_child##*/}"
      if [ -z "$_asb_repo_list" ]; then
        _asb_repo_list="  - $_asb_repo_name"
      else
        _asb_repo_list="$_asb_repo_list
  - $_asb_repo_name"
      fi
    fi
  done
  if [ "$_asb_repo_count" -ge 2 ]; then
    printf '%s\n' "Note: $_asb_project_root is a multi-repo parent containing $_asb_repo_count git repositories:" >&2
    printf '%s\n' "$_asb_repo_list" >&2
  fi
}

_asb_cleanup_vars() {
  unset _asb_tool _asb_sbox _asb_is_tty _asb_cwd_phys _asb_cwd_real _asb_home_real \
    _asb_git_top _asb_project_root _asb_in_git_repo _asb_pref_mode _asb_pref_path \
    _asb_best_len _asb_state_root _asb_prefs_file _asb_tab _asb_line _asb_p_mode \
    _asb_p_path _asb_save_mode _asb_save_path _asb_tmp _asb_existing_path \
    _asb_repo_count _asb_repo_list _asb_child _asb_repo_name _asb_choice _asb_rc \
    _asb_c_rst _asb_c_bold _asb_c_dim _asb_c_cyan _asb_c_grn _asb_c_ylw _asb_disp_root 2>/dev/null || true
}

_asb_print_gate_prompt() {
  _asb_c_rst=""
  _asb_c_bold=""
  _asb_c_dim=""
  _asb_c_cyan=""
  _asb_c_grn=""
  _asb_c_ylw=""
  if [ -z "${NO_COLOR:-}" ] && [ -t 2 ]; then
    _asb_c_rst="$(printf '\033[0m')"
    _asb_c_bold="$(printf '\033[1m')"
    _asb_c_dim="$(printf '\033[2m')"
    _asb_c_cyan="$(printf '\033[36m')"
    _asb_c_grn="$(printf '\033[32m')"
    _asb_c_ylw="$(printf '\033[33m')"
  fi

  _asb_disp_root="$_asb_project_root"
  _asb_tilde='~'
  case "$_asb_disp_root" in
    "$_asb_home_real"/*)
      _asb_disp_root="${_asb_tilde}/${_asb_disp_root#"$_asb_home_real"/}"
      ;;
  esac

  printf '\n' >&2
  printf '  %s      .-------.%s\n' "$_asb_c_cyan" "$_asb_c_rst" >&2
  printf '  %s     /  .---.  \\%s     %sSANDBOX GATEWAY · %s%s\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_bold" "$_asb_tool" "$_asb_c_rst" >&2
  printf '  %s     |  |   |  |%s     %s──────────────────────────────────────%s\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_dim" "$_asb_c_rst" >&2
  printf '  %s    ╭───────────╮%s    %sWorkspace%s : %s\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_dim" "$_asb_c_rst" "$_asb_disp_root" >&2
  printf '  %s    │    .-.    │%s    %sFS Scope%s  : Workspace-only (virtiofs)\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_dim" "$_asb_c_rst" >&2
  printf '  %s    │    | |    │%s    %sSecrets%s   : Zero host ~/.ssh / ~/.aws\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_dim" "$_asb_c_rst" >&2
  printf '  %s    │    `-\x27    │%s    %sNetwork%s   : Host loopback & LAN blocked\n' "$_asb_c_cyan" "$_asb_c_rst" "$_asb_c_dim" "$_asb_c_rst" >&2
  printf '  %s    ╰───────────╯%s\n\n' "$_asb_c_cyan" "$_asb_c_rst" >&2

  _asb_warn_if_multi_repo_parent

  printf '  %sLaunch %s inside isolated sandbox?%s\n' "$_asb_c_bold" "$_asb_tool" "$_asb_c_rst" >&2
  printf '    %s[1]%s Yes, once (default)          %s[3]%s No, host once\n' "$_asb_c_grn" "$_asb_c_rst" "$_asb_c_ylw" "$_asb_c_rst" >&2
  printf '    %s[2]%s Yes, always for project      %s[4]%s No, always host (this dir)\n\n' "$_asb_c_grn" "$_asb_c_rst" "$_asb_c_ylw" "$_asb_c_rst" >&2
  printf '  Choice [1]: ' >&2
}

_asb_run_tool() {
  _asb_tool="$1"
  shift
  _asb_sbox="$HOME/.local/bin/sbox"

  if [ -t 0 ] && [ -t 1 ]; then
    _asb_is_tty=1
  else
    _asb_is_tty=0
  fi

  _asb_cwd_phys="$(pwd -P 2>/dev/null || printf '%s' "${PWD:-.}")"
  _asb_cwd_real="$(_asb_realpath "$_asb_cwd_phys")"
  _asb_home_real="$(_asb_realpath "$HOME")"

  _asb_git_top=""
  if command -v git >/dev/null 2>&1; then
    _asb_git_top="$(git -C "$_asb_cwd_real" rev-parse --show-toplevel 2>/dev/null || true)"
  fi
  if [ -n "$_asb_git_top" ] && [ -d "$_asb_git_top" ]; then
    _asb_project_root="$(_asb_realpath "$_asb_git_top")"
    _asb_in_git_repo=1
  else
    _asb_project_root="$_asb_cwd_real"
    _asb_in_git_repo=0
  fi

  _asb_lookup_pref
  _asb_rc=0

  if [ "$_asb_is_tty" -eq 0 ]; then
    case "$_asb_pref_mode" in
      vm-dev)
        "$_asb_sbox" "$_asb_tool" ${1+"$@"} || _asb_rc=$?
        ;;
      strict)
        "$_asb_sbox" --strict "$_asb_tool" ${1+"$@"} || _asb_rc=$?
        ;;
      host)
        command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
        ;;
      *)
        printf '%s\n' "agent-sandbox: no saved preference for '$_asb_cwd_real' in non-TTY mode. Run interactively once, use sbox $_asb_tool, or run 'command $_asb_tool' explicitly." >&2
        _asb_rc=126
        ;;
    esac
    set -- "$_asb_rc"
    _asb_cleanup_vars
    return "$1"
  fi

  # M3: Interactive TTY in /, $HOME, or ~/.ssh — never silently run unsandboxed; confirm explicitly.
  case "$_asb_cwd_real" in
    "/"|"$_asb_home_real"|"$_asb_home_real/.ssh"|"$_asb_home_real/.ssh/"*)
      printf '%s\n' "Sandbox unavailable in sensitive path '$_asb_cwd_real'." >&2
      printf '%s\n' "  1) Cancel [default]" >&2
      printf '%s\n' "  2) Run $_asb_tool unsandboxed on host once" >&2
      printf '%s' "Choice [1]: " >&2
      _asb_choice=""
      if ! IFS= read -r _asb_choice </dev/tty; then
        printf '\n%s\n' "agent-sandbox: aborted." >&2
        _asb_cleanup_vars
        return 130
      fi
      case "$_asb_choice" in
        2)
          printf '%s\n' "[HOST — UNSANDBOXED]" >&2
          command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
          ;;
        ""|1)
          printf '%s\n' "agent-sandbox: cancelled (use 'command $_asb_tool' to run on host directly)." >&2
          _asb_rc=130
          ;;
        *)
          printf '%s\n' "agent-sandbox: invalid choice '$_asb_choice'" >&2
          _asb_rc=1
          ;;
      esac
      set -- "$_asb_rc"
      _asb_cleanup_vars
      return "$1"
      ;;
  esac

  case "$_asb_pref_mode" in
    vm-dev)
      printf '%s\n' "[SANDBOX vm-dev] $_asb_pref_path" >&2
      "$_asb_sbox" "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      set -- "$_asb_rc"
      _asb_cleanup_vars
      return "$1"
      ;;
    strict)
      printf '%s\n' "[SANDBOX strict] $_asb_pref_path" >&2
      "$_asb_sbox" --strict "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      set -- "$_asb_rc"
      _asb_cleanup_vars
      return "$1"
      ;;
    host)
      printf '%s\n' "[HOST — UNSANDBOXED]" >&2
      command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      set -- "$_asb_rc"
      _asb_cleanup_vars
      return "$1"
      ;;
  esac

  _asb_print_gate_prompt

  _asb_choice=""
  if ! IFS= read -r _asb_choice </dev/tty; then
    printf '\n%s\n' "agent-sandbox: aborted." >&2
    _asb_cleanup_vars
    return 130
  fi

  case "$_asb_choice" in
    ""|1)
      "$_asb_sbox" "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      ;;
    2)
      if "$_asb_sbox" ensure; then
        if ! _asb_save_pref "vm-dev" "$_asb_project_root"; then
          printf '%s\n' "agent-sandbox: warning: failed to save dir-prefs entry" >&2
        fi
        "$_asb_sbox" "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      else
        _asb_rc=$?
      fi
      ;;
    3)
      printf '%s\n' "[HOST — UNSANDBOXED]" >&2
      command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      ;;
    4)
      if ! _asb_save_pref "host" "$_asb_cwd_real"; then
        printf '%s\n' "agent-sandbox: warning: failed to save dir-prefs entry" >&2
      fi
      printf '%s\n' "[HOST — UNSANDBOXED]" >&2
      command "$_asb_tool" ${1+"$@"} || _asb_rc=$?
      ;;
    *)
      printf '%s\n' "agent-sandbox: invalid choice '$_asb_choice'" >&2
      _asb_rc=1
      ;;
  esac

  set -- "$_asb_rc"
  _asb_cleanup_vars
  return "$1"
}

case ",$_asb_enabled_agents," in
  *,claude,*) eval 'claude() { _asb_run_tool claude ${1+"$@"}; }' ;;
esac
case ",$_asb_enabled_agents," in
  *,agy,*) eval 'agy() { _asb_run_tool agy ${1+"$@"}; }' ;;
esac
case ",$_asb_enabled_agents," in
  *,codex,*) eval 'codex() { _asb_run_tool codex ${1+"$@"}; }' ;;
esac
unset _asb_enabled_agents
