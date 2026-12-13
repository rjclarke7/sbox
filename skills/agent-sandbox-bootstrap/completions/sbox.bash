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
  local cur prev cmd i
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev=""
  if (( COMP_CWORD > 0 )); then
    prev="${COMP_WORDS[COMP_CWORD-1]}"
  fi

  local preflags="--strict --vm-dev --allow-strict --version --help -h"
  local agents="claude codex agy"
  local subcommands="shell ensure exec forward setup update login install uninstall list refresh stop destroy export-patch validate-patch verify stage-strict create export-script forget"
  local auth_modes="claude=claudeai claude=console claude=sso codex=chatgpt codex=device codex=api-key agy=google"

  cmd=""
  for (( i = 1; i < COMP_CWORD; i++ )); do
    case "${COMP_WORDS[i]}" in
      --strict|--vm-dev|--allow-strict) continue ;;
      -*) return 0 ;;
      *) cmd="${COMP_WORDS[i]}"; break ;;
    esac
  done

  if [[ -z "$cmd" ]]; then
    if [[ "$cur" == -* ]]; then
      _sbox_reply_words "$cur" "$preflags"
    else
      _sbox_reply_words "$cur" "$agents $subcommands"
    fi
    return 0
  fi

  case "$cmd" in
    setup)
      if [[ "$prev" == "--agents" ]]; then
        _sbox_reply_words "$cur" "claude codex agy claude,codex claude,agy codex,agy claude,codex,agy"
      else
        _sbox_reply_words "$cur" "--agents --shell-hook --no-shell-hook --no-login --help -h"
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
    uninstall|refresh)
      _sbox_reply_words "$cur" "-y --yes --help -h"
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
      _sbox_reply_words "$cur" "--name --help -h"
      ;;
    verify)
      _sbox_reply_words "$cur" "--expected-mounts --expected-mount --strict --help -h"
      ;;
  esac
}

complete -F _sbox_completions sbox
