# shellcheck shell=bash
# Shared security guards for agent-sandbox-bootstrap (Bash 3.2+ compatible).
# Sourced by sbox and sandbox-bootstrap.sh, and spliced verbatim into exported scripts.

die() {
  echo "ERROR: $*" >&2
  exit 1
}

version_ge() {
  local have="$1"
  local want="$2"
  local lowest
  lowest="$(printf '%s\n%s\n' "$want" "$have" | sort -V | sed -n '1p')"
  [[ "$lowest" == "$want" ]]
}

validate_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
    die "Invalid instance name '$name' (must match ^[a-z0-9][a-z0-9-]{0,31}$)"
  fi
}

canonicalize_dir() {
  local target="$1"
  if [[ "$target" == *$'\n'* ]] || [[ "$target" == *$'\r'* ]]; then
    die "Workspace path must not contain newlines"
  fi
  [[ -e "$target" ]] || die "Directory does not exist: $target"
  [[ -d "$target" ]] || die "Path is not a directory: $target"
  if command -v realpath >/dev/null 2>&1; then
    realpath "$target"
  else
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target"
  fi
}

validate_workspace() {
  local ws_real="$1"
  local home_real
  home_real="$(canonicalize_dir "$HOME")"

  if [[ "$ws_real" == *:* ]] || [[ "$ws_real" == *,* ]]; then
    die "Workspace path must not contain ':' or ',': $ws_real"
  fi

  # Reject root, system dirs, /tmp itself, /var itself, $HOME itself, and any ancestor of $HOME
  case "$ws_real" in
    /|/System|/System/*|/Library|/Library/*|/etc|/etc/*|/private/etc|/private/etc/*|/var|/private/var|/var/db|/var/db/*|/private/var/db|/private/var/db/*|/var/root|/var/root/*|/private/var/root|/private/var/root/*|/tmp|/private/tmp)
      die "Refusing to mount sensitive system path: $ws_real"
      ;;
  esac

  if [[ "$ws_real" == "$home_real" ]]; then
    die "Refusing to mount HOME directory directly: $ws_real"
  fi

  # Reject any ancestor of $HOME (e.g. /Users)
  if [[ "$home_real" == "$ws_real/"* ]]; then
    die "Refusing to mount ancestor of HOME directory: $ws_real"
  fi

  # Reject sensitive dot-directories under $HOME
  local sensitive
  for sensitive in .ssh .aws .gnupg .config .lima .local .claude .codex .gemini .kube .docker; do
    if [[ "$ws_real" == "$home_real/$sensitive" ]] || [[ "$ws_real" == "$home_real/$sensitive/"* ]]; then
      die "Refusing to mount sensitive credential/config directory: $ws_real"
    fi
  done
}
