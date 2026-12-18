# Bash completion for sbox (Bash 3.2+ compatible)

_sbox_reply_words() {
  local cur="$1"
  local words="$2"
  local item
  COMPREPLY=()
  while IFS= read -r item; do
    COMPREPLY+=("$item")
  done < <(compgen -W "$words" -- "$cur")
}

_sbox_reply_dirs() {
  local cur="$1"
  local item
  COMPREPLY=()
  while IFS= read -r item; do
    COMPREPLY+=("$item")
  done < <(compgen -d -- "$cur")
}

_sbox_reply_files() {
  local cur="$1"
  local item
  COMPREPLY=()
  while IFS= read -r item; do
    COMPREPLY+=("$item")
  done < <(compgen -f -- "$cur")
}

_sbox_completions() {
  local cur prev cmd cmd_idx i has_host
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev=""
  if (( COMP_CWORD > 0 )); then
    prev="${COMP_WORDS[COMP_CWORD-1]}"
  fi

  local preflags="--strict --vm-dev --host --allow-strict --version --help -h"
  local agents="claude codex agy"
  local subcommands="shell ensure exec on off status agents mount unmount mounts config ui approvals approve deny forward setup update login install uninstall list refresh stop destroy export-patch validate-patch verify stage-strict create export-script forget"
  local auth_modes="claude=claudeai claude=console claude=sso codex=chatgpt codex=device codex=api-key agy=google"

  cmd=""
  cmd_idx=0
  has_host=0
  for (( i = 1; i < COMP_CWORD; i++ )); do
    case "${COMP_WORDS[i]}" in
      --strict|--vm-dev|--allow-strict) continue ;;
      --host) has_host=1; continue ;;
      -*) return 0 ;;
      *) cmd="${COMP_WORDS[i]}"; cmd_idx=$i; break ;;
    esac
  done

  if [[ -z "$cmd" ]]; then
    if [[ "$cur" == -* ]]; then
      _sbox_reply_words "$cur" "$preflags"
    elif (( has_host )); then
      _sbox_reply_words "$cur" "$agents"
    else
      _sbox_reply_words "$cur" "$agents $subcommands"
    fi
    return 0
  fi

  case "$cmd" in
    on|off|list)
      _sbox_reply_words "$cur" "--help -h"
      ;;
    status|mounts)
      _sbox_reply_words "$cur" "--json --help -h"
      ;;
    approvals)
      _sbox_reply_words "$cur" "--json --watch --help -h"
      ;;
    approve)
      _sbox_reply_words "$cur" "--window --help -h"
      ;;
    deny)
      _sbox_reply_words "$cur" "--help -h"
      ;;
    agents)
      if (( COMP_CWORD == cmd_idx + 1 )); then
        if [[ "$cur" == -* ]]; then
          _sbox_reply_words "$cur" "--json --help -h"
        else
          _sbox_reply_words "$cur" "list set"
        fi
      elif [[ "${COMP_WORDS[cmd_idx+1]}" == "set" ]]; then
        if [[ "$cur" == -* ]]; then
          _sbox_reply_words "$cur" "--no-login -y --yes --help -h"
        else
          _sbox_reply_words "$cur" "claude codex agy claude,codex claude,agy codex,agy claude,codex,agy"
        fi
      else
        _sbox_reply_words "$cur" "--json --help -h"
      fi
      ;;
    mount|unmount)
      if [[ "$cur" == -* ]]; then
        _sbox_reply_words "$cur" "--restart --no-restart --json --help -h"
      else
        _sbox_reply_dirs "$cur"
      fi
      ;;
    config)
      if [[ "$prev" == "--default-workspace" ]]; then
        _sbox_reply_dirs "$cur"
      else
        _sbox_reply_words "$cur" "--default-workspace --idle-timeout --cpus --memory --disk --broker-port --restart --no-restart --json --help -h"
      fi
      ;;
    ui)
      if (( COMP_CWORD == cmd_idx + 1 )); then
        if [[ "$cur" == -* ]]; then
          _sbox_reply_words "$cur" "--help -h"
        else
          _sbox_reply_words "$cur" "start stop rebuild status"
        fi
      fi
      ;;
    forward)
      if (( COMP_CWORD == cmd_idx + 1 )); then
        if [[ "$cur" == -* ]]; then
          _sbox_reply_words "$cur" "--help -h"
        else
          _sbox_reply_words "$cur" "add remove list"
        fi
      elif [[ "$cur" == -* ]]; then
        _sbox_reply_words "$cur" "--json --help -h"
      fi
      ;;
    setup)
      if [[ "$prev" == "--agents" ]]; then
        _sbox_reply_words "$cur" "claude codex agy claude,codex claude,agy codex,agy claude,codex,agy"
      elif [[ "$prev" == "--default-workspace" ]]; then
        _sbox_reply_dirs "$cur"
      else
        _sbox_reply_words "$cur" "--agents --default-workspace --shell-hook --no-shell-hook --no-login --no-menubar --help -h"
      fi
      ;;
    update)
      if [[ "$prev" == "--agents" ]]; then
        _sbox_reply_words "$cur" "claude codex agy claude,codex claude,agy codex,agy claude,codex,agy"
      else
        _sbox_reply_words "$cur" "--agents --login --no-login --help -h"
      fi
      ;;
    login)
      if [[ "$prev" == "--auth" ]]; then
        _sbox_reply_words "$cur" "$auth_modes"
      elif [[ "$cur" == -* ]]; then
        _sbox_reply_words "$cur" "--auth --help -h"
      else
        _sbox_reply_words "$cur" "$agents"
      fi
      ;;
    install)
      if [[ "$prev" == "--agents" ]]; then
        _sbox_reply_words "$cur" "claude codex agy claude,codex claude,agy codex,agy claude,codex,agy"
      else
        _sbox_reply_words "$cur" "--agents --no-shell-hook --help -h"
      fi
      ;;
    uninstall)
      _sbox_reply_words "$cur" "-y --yes --help -h"
      ;;
    refresh)
      _sbox_reply_words "$cur" "-y --yes --clean-auth --help -h"
      ;;
    export-patch)
      if [[ "$prev" == "--out" ]]; then
        _sbox_reply_dirs "$cur"
      else
        _sbox_reply_words "$cur" "--out --name --help -h"
      fi
      ;;
    validate-patch)
      local item
      COMPREPLY=()
      while IFS= read -r item; do
        COMPREPLY+=("$item")
      done < <(compgen -f -X '!*.patch' -- "$cur")
      ;;
    export-script|create)
      if [[ "$prev" == "--workspace" ]]; then
        _sbox_reply_dirs "$cur"
      elif [[ "$prev" == "--out" ]]; then
        _sbox_reply_files "$cur"
      else
        _sbox_reply_words "$cur" "--workspace --name --strict --cpus --memory --disk --out --print-script --artifact-only --help -h"
      fi
      ;;
    destroy)
      _sbox_reply_words "$cur" "--name -y --yes --help -h"
      ;;
    verify)
      _sbox_reply_words "$cur" "--expected-mounts --expected-mount --strict --help -h"
      ;;
  esac
}

complete -F _sbox_completions sbox
