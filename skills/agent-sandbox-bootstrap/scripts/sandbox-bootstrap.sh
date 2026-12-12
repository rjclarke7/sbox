#!/usr/bin/env bash
set -euo pipefail

# Audited static bootstrapper for agent-sandbox-bootstrap (Apple Silicon macOS + Lima >= 2.3.0).
# Generates a self-contained, deterministic bootstrap script outside the workspace
# (~/.local/state/agent-sandbox/<name>/run-bootstrap.sh, mode 0700) and optionally executes it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LIMA_YAML="$SKILL_DIR/assets/lima-dev.yaml"
CONTRACT_MD="$SKILL_DIR/references/escalation-contract.md"
VERIFY_SCRIPT="$SCRIPT_DIR/verify-sandbox.sh"

STATE_ROOT="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}"
MIN_LIMA_VERSION="2.3.0"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage:
  sandbox-bootstrap.sh create --workspace <dir> [--workspace <dir2> ...] [options]
  sandbox-bootstrap.sh <start|shell|stop|reset|destroy|verify> <name>
  sandbox-bootstrap.sh export-patch <name> [--out <patch-file>]
  sandbox-bootstrap.sh validate-patch <patch-file>
  sandbox-bootstrap.sh stage-strict <name> <workspace> [<workspace2> ...]

Create options:
  --workspace <dir>   Project directory to mount (repeatable for multi-repo setups).
  --name <name>       Lima instance name (^[a-z0-9][a-z0-9-]{0,31}$). Default: agent-dev
  --strict            Read-only host mount + internal /workspace-rw copy (for untrusted repos).
  --cpus <n>          vCPUs (default: 4)
  --memory <gib>      Memory in GiB, e.g. 8 (default: 8)
  --disk <gib>        Disk size in GiB, e.g. 60 (default: 60)
  --out <path>        Output path for generated bootstrap script (must be outside workspace).
  --artifact-only     Generate the deterministic bootstrap script and exit without running it.
  --print-script      Print the deterministic bootstrap script to stdout and exit.
  --help              Show this help message.
EOF
}

canonicalize_dir() {
  local target="$1"
  if [[ "$target" == *$'\n'* ]] || [[ "$target" == *$'\r'* ]]; then
    die "Workspace path must not contain newlines"
  fi
  [[ -e "$target" ]] || die "Workspace path does not exist: $target"
  [[ -d "$target" ]] || die "Workspace path is not a directory: $target"
  if command -v realpath >/dev/null 2>&1; then
    realpath "$target"
  else
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$target"
  fi
}

validate_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
    die "Invalid instance name '$name' (must match ^[a-z0-9][a-z0-9-]{0,31}$)"
  fi
}

validate_workspace() {
  local ws_real="$1"
  local home_real
  home_real="$(canonicalize_dir "$HOME")"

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

  # Reject ':' and ',' because limactl --mount-only uses ':w' mode delimiter and Cobra StringSlice ',' splitting
  if [[ "$ws_real" == *:* ]] || [[ "$ws_real" == *,* ]]; then
    die "Refusing workspace path containing ':' or ',': $ws_real"
  fi

  # Reject sensitive dot-directories under $HOME
  local sensitive
  for sensitive in .ssh .aws .gnupg .config .lima .local .claude .codex .gemini .kube .docker; do
    if [[ "$ws_real" == "$home_real/$sensitive" ]] || [[ "$ws_real" == "$home_real/$sensitive/"* ]]; then
      die "Refusing to mount sensitive credential/config directory: $ws_real"
    fi
  done
}

validate_out_path_outside_workspaces() {
  local out_path="$1"
  shift
  local out_dir out_real ws
  out_dir="$(dirname "$out_path")"
  if [[ -d "$out_dir" ]]; then
    out_real="$(canonicalize_dir "$out_dir")"
  else
    out_real="$out_dir"
  fi
  for ws in "$@"; do
    if [[ "$out_real" == "$ws" ]] || [[ "$out_real" == "$ws/"* ]]; then
      die "Refusing to write host bootstrap script inside mounted workspace ($ws). Choose a host path outside the workspace."
    fi
  done
}

version_ge() {
  local have="$1"
  local want="$2"
  local lowest
  lowest="$(printf '%s\n%s\n' "$want" "$have" | sort -V | head -n1)"
  [[ "$lowest" == "$want" ]]
}

check_lima_version() {
  command -v limactl >/dev/null 2>&1 || die "limactl not found. Install Lima >= ${MIN_LIMA_VERSION} via: brew install lima"
  local raw ver
  raw="$(limactl --version 2>/dev/null || true)"
  ver="$(printf '%s\n' "$raw" | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
  [[ -n "$ver" ]] || die "Could not parse limactl version from: $raw"
  if ! version_ge "$ver" "$MIN_LIMA_VERSION"; then
    die "Lima >= ${MIN_LIMA_VERSION} is required (found ${ver}) for networkOpts.hostLoopback: false. Run: brew upgrade lima"
  fi
}

emit_bootstrap_script() {
  local name="$1"
  local strict="$2"
  local cpus="$3"
  local memory="$4"
  local disk="$5"
  shift 5
  local workspaces=("$@")

  local q_name q_cpus q_memory q_disk
  q_name="$(printf '%q' "$name")"
  q_cpus="$(printf '%q' "$cpus")"
  q_memory="$(printf '%q' "$memory")"
  q_disk="$(printf '%q' "$disk")"

  cat <<EOF
#!/usr/bin/env bash
set -euo pipefail

# Deterministic, self-contained Lima sandbox bootstrap script.
# Generated by agent-sandbox-bootstrap (audit before running on host).

INSTANCE_NAME=${q_name}
STRICT_MODE=${strict}
VM_CPUS=${q_cpus}
VM_MEMORY=${q_memory}
VM_DISK=${q_disk}
MIN_LIMA_VERSION="${MIN_LIMA_VERSION}"
STATE_DIR="\${AGENT_SANDBOX_STATE_ROOT:-\$HOME/.local/state/agent-sandbox}/\${INSTANCE_NAME}"

WORKSPACES=(
EOF
  local ws
  for ws in "${workspaces[@]}"; do
    printf '  %q\n' "$ws"
  done
  cat <<'EOF'
)

die() { echo "ERROR: $*" >&2; exit 1; }

version_ge() {
  local lowest
  lowest="$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)"
  [[ "$lowest" == "$2" ]]
}

command -v limactl >/dev/null 2>&1 || die "limactl not found. Install via: brew install lima"
LIMA_VER="$(limactl --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true)"
[[ -n "$LIMA_VER" ]] || die "Unable to parse limactl version"
version_ge "$LIMA_VER" "$MIN_LIMA_VERSION" || die "Lima >= ${MIN_LIMA_VERSION} required (found ${LIMA_VER})"

for ws in "${WORKSPACES[@]}"; do
  [[ -d "$ws" ]] || die "Workspace directory not found on this host: $ws"
done

mkdir -p "$STATE_DIR"
chmod 0700 "$STATE_DIR"

LIMA_CONFIG="$STATE_DIR/lima.yaml"
cat <<'LIMA_YAML_EOF' > "$LIMA_CONFIG"
EOF
  cat "$LIMA_YAML"
  cat <<'EOF'
LIMA_YAML_EOF
chmod 0600 "$LIMA_CONFIG"

MOUNT_ARGS=()
for ws in "${WORKSPACES[@]}"; do
  if [[ "$STRICT_MODE" -eq 1 ]]; then
    MOUNT_ARGS+=(--mount-only "$ws")
  else
    MOUNT_ARGS+=(--mount-only "${ws}:w")
  fi
done

if limactl list --json 2>/dev/null | grep -Fq "\"name\":\"${INSTANCE_NAME}\""; then
  echo "Lima instance '${INSTANCE_NAME}' already exists; ensuring it is started..."
  limactl start --tty=false "$INSTANCE_NAME"
else
  echo "Creating Lima sandbox '${INSTANCE_NAME}' (strict=${STRICT_MODE})..."
  limactl create \
    --tty=false \
    --name "$INSTANCE_NAME" \
    --cpus "$VM_CPUS" \
    --memory "$VM_MEMORY" \
    --disk "$VM_DISK" \
    "${MOUNT_ARGS[@]}" \
    "$LIMA_CONFIG"
  limactl start --tty=false "$INSTANCE_NAME"
fi

# Refresh Lima's SSH ControlMaster so new group memberships (docker) take effect immediately.
LIMA_INSTANCE_DIR="${LIMA_HOME:-$HOME/.lima}/${INSTANCE_NAME}"
if [[ -f "${LIMA_INSTANCE_DIR}/ssh.config" ]]; then
  ssh -F "${LIMA_INSTANCE_DIR}/ssh.config" -O exit "lima-${INSTANCE_NAME}" >/dev/null 2>&1 || true
fi

# Inject read-only (0444) Escalation Contract into VM global harness instruction files.
CONTRACT_CONTENT="$(cat <<'CONTRACT_EOF'
EOF
  cat "$CONTRACT_MD"
  cat <<'EOF'
CONTRACT_EOF
)"

limactl shell "$INSTANCE_NAME" -- bash -euo pipefail -c '
  mkdir -p "$HOME/.claude" "$HOME/.codex" "$HOME/.gemini"
  for target in "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"; do
    [[ -f "$target" ]] && chmod 0644 "$target"
    printf "%s\n" "$1" > "$target"
    chmod 0444 "$target"
  done
' _ "$CONTRACT_CONTENT"

if [[ "$STRICT_MODE" -eq 1 ]]; then
  echo "Initializing isolated writable copy in /workspace-rw (--strict mode)..."
  for ws in "${WORKSPACES[@]}"; do
    base_name="$(basename "$ws")"
    limactl shell "$INSTANCE_NAME" -- bash -euo pipefail -c '
      src="$1"
      dst="/workspace-rw/$2"
      sudo mkdir -p /workspace-rw
      sudo chown "$(id -u):$(id -g)" /workspace-rw
      rm -rf "$dst"
      cp -a "$src" "$dst"
      # Strip untrusted git hooks, .git file/symlink indirections, and disable fsmonitor/external diff
      find "$dst" \( -type d -o -type l \) -name hooks -path "*/.git/hooks" -exec rm -rf {} + 2>/dev/null || true
      find "$dst" \( -type f -o -type l \) -name .git -exec rm -f {} + 2>/dev/null || true
      find "$dst" -type d -name .git -exec git --git-dir={} config core.hooksPath /dev/null \; 2>/dev/null || true
      find "$dst" -type d -name .git -exec git --git-dir={} config core.fsmonitor false \; 2>/dev/null || true
    ' _ "$ws" "$base_name"
  done
fi

echo "Sandbox '${INSTANCE_NAME}' is ready."
echo "Enter with: limactl shell ${INSTANCE_NAME}"
EOF
}

validate_patch_file() {
  local patch_file="$1"
  [[ -f "$patch_file" ]] || die "Patch file not found: $patch_file"
  [[ -s "$patch_file" ]] || die "Patch file is empty: $patch_file"

  python3 - "$patch_file" <<'PYEOF'
import re
import sys

patch_path = sys.argv[1]

MODE_RE = re.compile(rb"^(?:new file mode|old mode|new mode|deleted file mode)\s+(120000|160000)(?:\s|$)")
INDEX_RE = re.compile(rb"^index\s+[0-9a-fA-F]+\.\.[0-9a-fA-F]+\s+(120000|160000)(?:\s|$)")
DIFF_GIT_RE = re.compile(rb"^diff --git\s+(.*)$")
UNIFIED_PATH_RE = re.compile(rb"^(?:---|\+\+\+)\s+(.*)$")
RENAME_COPY_RE = re.compile(rb"^(?:rename from|rename to|copy from|copy to)\s+(.*)$")

SIMPLE_ESCAPES = {
    ord("a"): 0x07,
    ord("b"): 0x08,
    ord("t"): 0x09,
    ord("n"): 0x0A,
    ord("v"): 0x0B,
    ord("f"): 0x0C,
    ord("r"): 0x0D,
    ord('"'): ord('"'),
    ord("\\"): ord("\\"),
}


def fail(msg):
    sys.stderr.write(f"ERROR: {msg}\n")
    sys.exit(1)


def parse_c_quoted(buf, pos=0):
    pos += 1  # skip opening '"'
    out = bytearray()
    n = len(buf)
    while pos < n:
        ch = buf[pos]
        if ch == ord('"'):
            return bytes(out), pos + 1
        if ch != ord("\\"):
            out.append(ch)
            pos += 1
            continue
        pos += 1
        if pos >= n:
            fail("Unsafe patch rejected: truncated escape sequence in quoted path")
        esc = buf[pos]
        if esc in SIMPLE_ESCAPES:
            out.append(SIMPLE_ESCAPES[esc])
            pos += 1
        elif 48 <= esc <= 55:  # '0'..'7'
            oct_digits = bytes([esc])
            pos += 1
            for _ in range(2):
                if pos < n and 48 <= buf[pos] <= 55:
                    oct_digits += bytes([buf[pos]])
                    pos += 1
                else:
                    break
            val = int(oct_digits, 8)
            if val > 255:
                fail("Unsafe patch rejected: out-of-range octal escape in quoted path")
            out.append(val)
        elif esc == ord("x"):
            pos += 1
            hex_digits = b""
            for _ in range(2):
                if pos < n and chr(buf[pos]) in "0123456789abcdefABCDEF":
                    hex_digits += bytes([buf[pos]])
                    pos += 1
                else:
                    break
            if not hex_digits:
                fail("Unsafe patch rejected: malformed hex escape in quoted path")
            out.append(int(hex_digits, 16))
        else:
            fail("Unsafe patch rejected: unsupported escape in quoted path")
    fail("Unsafe patch rejected: unterminated quoted path")


def parse_diff_git_tokens(rest):
    tokens = []
    pos = 0
    n = len(rest)
    while pos < n:
        while pos < n and rest[pos] in (9, 32):
            pos += 1
        if pos >= n:
            break
        if rest[pos] == ord('"'):
            val, pos = parse_c_quoted(rest, pos)
            tokens.append(val)
            if pos < n and rest[pos] not in (9, 32):
                fail("Unsafe patch rejected: malformed quoted path in diff --git header")
        else:
            start = pos
            while pos < n and rest[pos] not in (9, 32):
                pos += 1
            tokens.append(rest[start:pos])
    if b'"' not in rest:
        idx = 0
        while True:
            hit = rest.find(b" b/", idx)
            if hit == -1:
                break
            tokens.append(rest[:hit])
            tokens.append(rest[hit + 1:])
            idx = hit + 1
    return tokens


def check_decoded_path(raw_bytes, strip_ab=False):
    if raw_bytes == b"/dev/null":
        return
    if b"\x00" in raw_bytes:
        fail("Unsafe patch rejected: NUL byte in path")
    s = raw_bytes.decode("latin-1")
    if strip_ab and (s.startswith("a/") or s.startswith("b/")):
        s = s[2:]
    segs = []
    for part in s.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            if not segs:
                fail(f"Unsafe patch rejected: path traversal in patch header ({s})")
            segs.pop()
            continue
        segs.append(part)

    low_segs = [seg.lower() for seg in segs]
    for seg in low_segs:
        if seg == ".git":
            fail("Unsafe patch rejected: modifies .git/ internals")
        if seg in (".envrc", ".mcp.json"):
            fail(f"Unsafe patch rejected: modifies sensitive config ({seg})")
    for i in range(len(low_segs) - 1):
        a, b = low_segs[i], low_segs[i + 1]
        if a == ".vscode" and b == "tasks.json":
            fail("Unsafe patch rejected: modifies sensitive config (.vscode/tasks.json)")
        if a == ".claude" and b.startswith("settings") and b.endswith(".json"):
            fail("Unsafe patch rejected: modifies sensitive config (.claude/settings*.json)")


HUNK_RE = re.compile(rb"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")

with open(patch_path, "rb") as f:
    old_rem = 0
    new_rem = 0
    for raw_line in f:
        line = raw_line.rstrip(b"\r\n")
        if old_rem > 0 or new_rem > 0:
            if line.startswith(b"\\"):
                continue
            if line.startswith(b" ") or line == b"":
                old_rem = max(0, old_rem - 1)
                new_rem = max(0, new_rem - 1)
                continue
            if line.startswith(b"-"):
                old_rem = max(0, old_rem - 1)
                continue
            if line.startswith(b"+"):
                new_rem = max(0, new_rem - 1)
                continue
            old_rem = 0
            new_rem = 0

        hm = HUNK_RE.match(line)
        if hm:
            old_rem = int(hm.group(2)) if hm.group(2) is not None else 1
            new_rem = int(hm.group(4)) if hm.group(4) is not None else 1
            continue
        if MODE_RE.match(line):
            fail("Unsafe patch rejected: contains symlink (120000) or submodule (160000) mode change")
        if INDEX_RE.match(line):
            fail("Unsafe patch rejected: contains symlink (120000) or submodule (160000) index entry")
        m = DIFF_GIT_RE.match(line)
        if m:
            for tok in parse_diff_git_tokens(m.group(1)):
                check_decoded_path(tok, strip_ab=True)
            continue
        m = UNIFIED_PATH_RE.match(line)
        if m:
            rest = m.group(1).lstrip(b" \t")
            if rest.startswith(b'"'):
                tok, _ = parse_c_quoted(rest, 0)
            else:
                tok = rest.split(b"\t", 1)[0]
            check_decoded_path(tok, strip_ab=True)
            continue
        m = RENAME_COPY_RE.match(line)
        if m:
            rest = m.group(1).lstrip(b" \t")
            if rest.startswith(b'"'):
                tok, end_pos = parse_c_quoted(rest, 0)
                if rest[end_pos:].strip():
                    fail("Unsafe patch rejected: trailing garbage after quoted path")
            else:
                tok = rest
            check_decoded_path(tok, strip_ab=False)
            continue
PYEOF
}

stage_strict_workspaces() {
  local instance="$1"
  shift
  local ws base_name
  for ws in "$@"; do
    base_name="$(basename "$ws")"
    limactl shell "$instance" -- bash -euo pipefail -c '
      src="$1"
      dst="/workspace-rw/$2"
      sudo mkdir -p /workspace-rw
      sudo chown "$(id -u):$(id -g)" /workspace-rw
      rm -rf "$dst"
      cp -a "$src" "$dst"
      # Strip untrusted git hooks, .git file/symlink indirections, and disable fsmonitor/external diff
      find "$dst" \( -type d -o -type l \) -name hooks -path "*/.git/hooks" -exec rm -rf {} + 2>/dev/null || true
      find "$dst" \( -type f -o -type l \) -name .git -exec rm -f {} + 2>/dev/null || true
      find "$dst" -type d -name .git -exec git --git-dir={} config core.hooksPath /dev/null \; 2>/dev/null || true
      find "$dst" -type d -name .git -exec git --git-dir={} config core.fsmonitor false \; 2>/dev/null || true
    ' _ "$ws" "$base_name"
  done
}

cmd_stage_strict() {
  [[ $# -ge 2 ]] || die "Usage: sandbox-bootstrap.sh stage-strict <name> <workspace> [<workspace2> ...]"
  local instance="$1"
  shift
  validate_name "$instance"
  check_lima_version

  local resolved_workspaces=()
  local ws ws_real
  for ws in "$@"; do
    ws_real="$(canonicalize_dir "$ws")"
    validate_workspace "$ws_real"
    resolved_workspaces+=("$ws_real")
  done

  stage_strict_workspaces "$instance" "${resolved_workspaces[@]}"
}

cmd_create() {
  local workspaces=()
  local name="agent-dev"
  local strict=0
  local cpus="4"
  local memory="8"
  local disk="60"
  local out_path=""
  local artifact_only=0
  local print_script=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --workspace)
        [[ $# -ge 2 ]] || die "--workspace requires a directory argument"
        workspaces+=("$2")
        shift 2
        ;;
      --name)
        [[ $# -ge 2 ]] || die "--name requires an argument"
        name="$2"
        shift 2
        ;;
      --strict)
        strict=1
        shift
        ;;
      --cpus)
        [[ $# -ge 2 ]] || die "--cpus requires an argument"
        cpus="$2"
        shift 2
        ;;
      --memory)
        [[ $# -ge 2 ]] || die "--memory requires an argument"
        memory="$2"
        shift 2
        ;;
      --disk)
        [[ $# -ge 2 ]] || die "--disk requires an argument"
        disk="$2"
        shift 2
        ;;
      --out)
        [[ $# -ge 2 ]] || die "--out requires a file path"
        out_path="$2"
        shift 2
        ;;
      --artifact-only)
        artifact_only=1
        shift
        ;;
      --print-script)
        print_script=1
        shift
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done

  [[ ${#workspaces[@]} -gt 0 ]] || die "At least one --workspace <dir> is required"
  validate_name "$name"
  memory="${memory%GiB}"
  disk="${disk%GiB}"
  [[ "$cpus" =~ ^[1-9][0-9]*$ ]] || die "Invalid --cpus: $cpus"
  [[ "$memory" =~ ^[1-9][0-9]*(\.[0-9]+)?$ ]] || die "Invalid --memory: $memory (use GiB number, e.g. 8)"
  [[ "$disk" =~ ^[1-9][0-9]*(\.[0-9]+)?$ ]] || die "Invalid --disk: $disk (use GiB number, e.g. 60)"
  [[ -f "$LIMA_YAML" ]] || die "Missing audited template: $LIMA_YAML"
  [[ -f "$CONTRACT_MD" ]] || die "Missing escalation contract: $CONTRACT_MD"

  local resolved_workspaces=()
  local ws ws_real
  for ws in "${workspaces[@]}"; do
    ws_real="$(canonicalize_dir "$ws")"
    validate_workspace "$ws_real"
    resolved_workspaces+=("$ws_real")
  done

  if [[ "$print_script" -eq 1 ]]; then
    emit_bootstrap_script "$name" "$strict" "$cpus" "$memory" "$disk" "${resolved_workspaces[@]}"
    exit 0
  fi

  if [[ -z "$out_path" ]]; then
    mkdir -p "$STATE_ROOT/$name"
    chmod 0700 "$STATE_ROOT" "$STATE_ROOT/$name"
    out_path="$STATE_ROOT/$name/run-bootstrap.sh"
  else
    mkdir -p "$(dirname "$out_path")"
  fi

  validate_out_path_outside_workspaces "$out_path" "${resolved_workspaces[@]}"

  emit_bootstrap_script "$name" "$strict" "$cpus" "$memory" "$disk" "${resolved_workspaces[@]}" > "$out_path"
  chmod 0700 "$out_path"

  echo "Generated deterministic bootstrap script: $out_path"
  echo "  Instance:   $name"
  echo "  Mode:       $([[ "$strict" -eq 1 ]] && echo "strict (read-only host mount)" || echo "vm-dev (rw workspace mount)")"
  echo "  Resources:  cpus=$cpus memory=${memory}GiB disk=${disk}GiB"
  echo "  Workspaces:"
  for ws_real in "${resolved_workspaces[@]}"; do
    echo "    - $ws_real"
  done

  if [[ "$artifact_only" -eq 1 ]]; then
    echo "Artifact-only mode: review and run '$out_path' when ready."
    exit 0
  fi

  check_lima_version
  "$out_path"
  if [[ -x "$VERIFY_SCRIPT" ]]; then
    if [[ "$strict" -eq 1 ]]; then
      "$VERIFY_SCRIPT" "$name" --expected-mounts "${#resolved_workspaces[@]}" --strict
    else
      "$VERIFY_SCRIPT" "$name" --expected-mounts "${#resolved_workspaces[@]}"
    fi
  fi
}

cmd_lifecycle() {
  local action="$1"
  shift
  [[ $# -ge 1 ]] || die "Usage: sandbox-bootstrap.sh $action <name>"
  local name="$1"
  shift
  validate_name "$name"
  check_lima_version

  case "$action" in
    start)   limactl start --tty=false "$name" ;;
    shell)   limactl shell "$name" ${@+"$@"} ;;
    stop)    limactl stop "$name" ;;
    reset)
      limactl stop "$name" || true
      limactl delete --force "$name"
      local script="$STATE_ROOT/$name/run-bootstrap.sh"
      [[ -x "$script" ]] || die "No saved bootstrap script at $script; run 'create' again."
      "$script"
      ;;
    destroy)
      limactl stop "$name" || true
      limactl delete --force "$name"
      rm -rf "${STATE_ROOT:?}/${name:?}"
      echo "Destroyed sandbox '$name' and removed state."
      ;;
    verify)
      exec "$VERIFY_SCRIPT" "$name" ${@+"$@"}
      ;;
    export-patch)
      local out_patch=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --out)
            [[ $# -ge 2 ]] || die "--out requires a file path"
            out_patch="$2"
            shift 2
            ;;
          *) die "Unknown export-patch option: $1" ;;
        esac
      done
      if [[ -z "$out_patch" ]]; then
        mkdir -p "$STATE_ROOT/$name"
        chmod 0700 "$STATE_ROOT" "$STATE_ROOT/$name"
        out_patch="$STATE_ROOT/$name/exported.patch"
      fi
      local tmp_patch
      tmp_patch="$(mktemp "${TMPDIR:-/tmp}/agent-sandbox-patch.XXXXXX")"
      if ! limactl shell "$name" -- bash -euo pipefail -c '
        [[ -d /workspace-rw ]] || { echo "No /workspace-rw found (not a --strict VM?)" >&2; exit 1; }
        while IFS= read -r -d "" gitdir; do
          repo="$(dirname "$gitdir")"
          git -C "$repo" -c diff.external= diff --no-ext-diff HEAD
        done < <(find /workspace-rw -maxdepth 3 -type d -name .git -print0 | LC_ALL=C sort -z)
      ' > "$tmp_patch"; then
        rm -f "$tmp_patch"
        die "Failed to export diff from sandbox '$name'"
      fi
      if ! (validate_patch_file "$tmp_patch"); then
        rm -f "$tmp_patch"
        exit 1
      fi
      mkdir -p "$(dirname "$out_patch")"
      mv -f "$tmp_patch" "$out_patch"
      echo "Validated patch exported to: $out_patch"
      ;;
    *)
      die "Unknown command: $action"
      ;;
  esac
}

main() {
  [[ $# -ge 1 ]] || { usage; exit 1; }
  case "$1" in
    create) shift; cmd_create "$@" ;;
    start|shell|stop|reset|destroy|verify|export-patch) cmd_lifecycle "$@" ;;
    validate-patch)
      shift
      [[ $# -eq 1 ]] || die "Usage: sandbox-bootstrap.sh validate-patch <patch-file>"
      validate_patch_file "$1"
      ;;
    stage-strict)
      shift
      cmd_stage_strict "$@"
      ;;
    --help|-h) usage ;;
    *) cmd_create "$@" ;;
  esac
}

main "$@"
