#!/usr/bin/env bash
set -euo pipefail

# Layer 0 Isolated Runtime Evals for shell-hook.sh, sbox CLI, and install.sh.
# Pure shell/Python, zero LLM calls, Bash 3.2 compatible.
# Host isolation (R6): all tests isolate HOME, AGENT_SANDBOX_STATE_ROOT, and LIMA_HOME.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SKILL_DIR="$REPO_ROOT/skills/agent-sandbox-bootstrap"
SBOX_BIN="$SKILL_DIR/scripts/sbox"
SHELL_HOOK_SRC="$SKILL_DIR/scripts/shell-hook.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-sbox-hook.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "  [PASS] $*"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "  [FAIL] $*" >&2
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "$label (expected '$expected', got '$actual')"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if grep -Fq -- "$needle" <<< "$haystack"; then
    pass "$label"
  else
    fail "$label (missing '$needle')"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if grep -Fq -- "$needle" <<< "$haystack"; then
    fail "$label (unexpectedly contained '$needle')"
  else
    pass "$label"
  fi
}

file_mode() {
  python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$1"
}

echo "=== Layer 0: Shell Hook, sbox CLI, and install.sh Evals ==="

# ---------------------------------------------------------------------------
# PART 1: Live bash -ic and zsh -ic shell-hook.sh runtime tests
# ---------------------------------------------------------------------------
echo "--- Part 1: Shell Hook Runtime (bash -ic & zsh -ic) ---"

HOOK_HOME="$TMP_ROOT/hook-home"
HOOK_STATE="$TMP_ROOT/hook-state"
HOOK_WS="$TMP_ROOT/hook-ws"
mkdir -p "$HOOK_HOME/.local/bin" "$HOOK_HOME/.ssh" "$HOOK_STATE" "$HOOK_WS"
chmod 0700 "$HOOK_STATE"

cp "$SHELL_HOOK_SRC" "$HOOK_STATE/shell-hook.sh"
chmod 0600 "$HOOK_STATE/shell-hook.sh"

# Mock ~/.local/bin/sbox that logs invocations and outputs clean stdout
MOCK_SBOX_LOG="$TMP_ROOT/mock-sbox.log"
cat <<'EOF' > "$HOOK_HOME/.local/bin/sbox"
#!/usr/bin/env bash
set -euo pipefail
printf 'SBOX:%s\n' "$*" >> "${MOCK_SBOX_LOG}"
if [[ "${1:-}" == "ensure" ]]; then
  if [[ "${MOCK_SBOX_ENSURE_FAIL:-0}" -eq 1 ]]; then
    echo "MOCK_ENSURE_FAIL" >&2
    exit 1
  fi
  exit 0
fi
if [[ "${1:-}" == "--strict" ]]; then
  shift
fi
tool="${1:-}"
shift || true
printf 'SBOX_OUT:%s:%s\n' "$tool" "$*"
EOF
chmod 0755 "$HOOK_HOME/.local/bin/sbox"

# Mock host claude binary
mkdir -p "$HOOK_HOME/mock-host-bin"
MOCK_HOST_LOG="$TMP_ROOT/mock-host.log"
cat <<'EOF' > "$HOOK_HOME/mock-host-bin/claude"
#!/usr/bin/env bash
printf 'HOST:%s\n' "$*" >> "${MOCK_HOST_LOG}"
printf 'HOST_OUT:%s\n' "$*"
EOF
chmod 0755 "$HOOK_HOME/mock-host-bin/claude"

# Configure RC files with alias hijack attempt BEFORE the hook block
cat <<'EOF' > "$HOOK_HOME/.bashrc"
alias claude='echo HIJACKED'
case $- in *i*)
  _asb_hook="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/shell-hook.sh"
  if [ -f "$_asb_hook" ] && [ -O "$_asb_hook" ] && [ ! -L "$_asb_hook" ]; then
    . "$_asb_hook"
  fi
  unset _asb_hook
;; esac
EOF

cat <<'EOF' > "$HOOK_HOME/.zshrc"
alias claude='echo HIJACKED'
case $- in *i*)
  _asb_hook="${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/shell-hook.sh"
  if [ -f "$_asb_hook" ] && [ -O "$_asb_hook" ] && [ ! -L "$_asb_hook" ]; then
    . "$_asb_hook"
  fi
  unset _asb_hook
;; esac
EOF

# Build workspace fixtures
REPO_APP="$HOOK_WS/app"
REPO_APP2="$HOOK_WS/app-2"
HOST_DIR="$HOOK_WS/host-only"
HOST_CHILD_DIR="$HOST_DIR/child"
HOST_CHILD_REPO="$HOST_DIR/child-repo"
PARENT_DIR="$HOOK_WS/parent-with-pref"
NESTED_REPO="$PARENT_DIR/nested-repo"
REAL_REPO="$HOOK_WS/real-repo"
LINK_REPO="$HOOK_WS/link-repo"
MALFORMED_DIR="$HOOK_WS/malformed-dir"
MULTI_PARENT="$HOOK_WS/multi-parent"
HIJACK_DIR="$HOOK_WS/hijack-cwd"

mkdir -p \
  "$REPO_APP" "$REPO_APP2" \
  "$HOST_DIR" "$HOST_CHILD_DIR" "$HOST_CHILD_REPO" \
  "$PARENT_DIR" "$NESTED_REPO" \
  "$REAL_REPO" "$MALFORMED_DIR" \
  "$MULTI_PARENT/repo-one" "$MULTI_PARENT/repo-two" \
  "$HIJACK_DIR"

git -C "$REPO_APP" init -q
git -C "$REPO_APP2" init -q
git -C "$HOST_CHILD_REPO" init -q
git -C "$NESTED_REPO" init -q
git -C "$REAL_REPO" init -q
git -C "$MULTI_PARENT/repo-one" init -q
git -C "$MULTI_PARENT/repo-two" init -q
git -C "$HIJACK_DIR" init -q
ln -s "$REAL_REPO" "$LINK_REPO"

# Fake ./sbox in HIJACK_DIR to verify absolute $HOME/.local/bin/sbox invocation
cat <<'EOF' > "$HIJACK_DIR/sbox"
#!/usr/bin/env bash
echo "FAKE_CWD_SBOX_HIJACKED"
exit 99
EOF
chmod 0755 "$HIJACK_DIR/sbox"

REPO_APP_REAL="$(realpath "$REPO_APP")"
PARENT_DIR_REAL="$(realpath "$PARENT_DIR")"
REAL_REPO_REAL="$(realpath "$REAL_REPO")"
HOST_DIR_REAL="$(realpath "$HOST_DIR")"
MALFORMED_DIR_REAL="$(realpath "$MALFORMED_DIR")"
HIJACK_DIR_REAL="$(realpath "$HIJACK_DIR")"

# Seed dir-prefs (mode 0600)
cat <<EOF > "$HOOK_STATE/dir-prefs"
vm-dev	$REPO_APP_REAL
strict	$REAL_REPO_REAL
host	$HOST_DIR_REAL
vm-dev	$PARENT_DIR_REAL
vm-dev	$HIJACK_DIR_REAL
bogus	$MALFORMED_DIR_REAL
malformed-line-no-tab
EOF
chmod 0600 "$HOOK_STATE/dir-prefs"

run_hook_nontty() {
  local shell_bin="$1"
  local cwd="$2"
  local cmd="$3"
  local path_val="${4:-$HOOK_HOME/mock-host-bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin}"
  local out_file="$TMP_ROOT/hook-out.$$"
  local err_file="$TMP_ROOT/hook-err.$$"
  local rc=0
  (
    cd "$cwd"
    env -i \
      HOME="$HOOK_HOME" \
      AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" \
      MOCK_SBOX_LOG="$MOCK_SBOX_LOG" \
      MOCK_HOST_LOG="$MOCK_HOST_LOG" \
      PATH="$path_val" \
      TERM="xterm-256color" \
      "$shell_bin" -ic "$cmd" < /dev/null > "$out_file" 2> "$err_file"
  ) || rc=$?
  HOOK_LAST_RC="$rc"
  HOOK_LAST_OUT="$(cat "$out_file")"
  HOOK_LAST_ERR="$(cat "$err_file")"
  rm -f "$out_file" "$err_file"
}

for sh_bin in bash zsh; do
  # 1. Alias + PATH hijacking protection
  : > "$MOCK_SBOX_LOG"
  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$HIJACK_DIR" "claude -p hi" ".:$HOOK_HOME/mock-host-bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic alias & PATH hijack protection exits 0"
  assert_eq "SBOX_OUT:claude:-p hi" "$HOOK_LAST_OUT" "$sh_bin -ic alias & PATH hijack invokes real sbox (clean stdout)"
  assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:claude -p hi" "$sh_bin -ic logged real sbox invocation"

  # 2. Non-TTY fail-closed exit 126 when no pref matches
  : > "$MOCK_SBOX_LOG"
  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$REPO_APP2" "claude -p hi"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY unconfigured dir fails closed with 126"
  assert_eq "" "$(cat "$MOCK_HOST_LOG")" "$sh_bin -ic non-TTY fail-closed never executes host claude"
  assert_contains "$HOOK_LAST_ERR" "no saved preference" "$sh_bin -ic non-TTY fail-closed prints clear stderr error"

  # 3. Non-TTY saved vm-dev pref produces clean stdout (no banner on stdout)
  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$REPO_APP" 'out=$(claude -p hi); printf "%s" "$out"'
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY vm-dev pref exits 0"
  assert_eq "SBOX_OUT:claude:-p hi" "$HOOK_LAST_OUT" "$sh_bin -ic non-TTY vm-dev stdout has zero banner contamination"

  # 4. Non-TTY saved strict pref + symlinked workspace resolution
  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$LINK_REPO" "claude --help"
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic symlinked workspace resolves real-repo strict pref"
  assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:--strict claude --help" "$sh_bin -ic strict pref passes --strict to sbox"

  # 5. Non-TTY exact-dir host pref + child directory/repo rejection
  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$HOST_DIR" "claude --version"
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY exact-dir host pref runs host claude"
  assert_eq "HOST_OUT:--version" "$HOOK_LAST_OUT" "$sh_bin -ic host pref invokes host claude"

  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$HOST_CHILD_DIR" "claude --version"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic host pref does NOT match child directory (126)"
  assert_eq "" "$(cat "$MOCK_HOST_LOG")" "$sh_bin -ic host pref child dir did not execute host claude"

  run_hook_nontty "$sh_bin" "$HOST_CHILD_REPO" "claude --version"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic host pref does NOT match child git repo (126)"

  # 6. Deeper .git root boundary test (nested git repo under vm-dev parent fails 126)
  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$NESTED_REPO" "claude -p hi"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic deeper .git root does NOT inherit parent vm-dev pref (126)"
  assert_eq "" "$(cat "$MOCK_SBOX_LOG")" "$sh_bin -ic deeper .git root did not invoke sbox"

  # 7. Malformed/unknown mode in dir-prefs fails closed (126)
  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$MALFORMED_DIR" "claude -p hi"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic malformed/unknown dir-prefs mode fails closed (126)"
  assert_eq "" "$(cat "$MOCK_HOST_LOG")" "$sh_bin -ic malformed mode never falls back to host"
done

# Python PTY runner for interactive TTY tests (uses setsid + TIOCSCTTY so /dev/tty works)
run_hook_pty() {
  local shell_bin="$1"
  local cwd="$2"
  local cmd="$3"
  local input_data="$4"
  local ensure_fail="${5:-0}"
  local out_file="$TMP_ROOT/pty-out.$$"
  local err_file="$TMP_ROOT/pty-err.$$"
  local rc=0
  python3 - "$shell_bin" "$cwd" "$cmd" "$input_data" "$HOOK_HOME" "$HOOK_STATE" "$MOCK_SBOX_LOG" "$MOCK_HOST_LOG" "$ensure_fail" "$out_file" "$err_file" <<'PY' || rc=$?
import fcntl, os, pty, select, subprocess, sys, termios, time

(shell_bin, cwd, cmd, input_data, hook_home, hook_state,
 sbox_log, host_log, ensure_fail, out_file, err_file) = sys.argv[1:]

master, slave = pty.openpty()
err_r, err_w = os.pipe()

def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

env = {
    "HOME": hook_home,
    "AGENT_SANDBOX_STATE_ROOT": hook_state,
    "MOCK_SBOX_LOG": sbox_log,
    "MOCK_HOST_LOG": host_log,
    "MOCK_SBOX_ENSURE_FAIL": ensure_fail,
    "PATH": f"{hook_home}/mock-host-bin:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
}

p = subprocess.Popen(
    [shell_bin, "-ic", cmd],
    cwd=cwd,
    stdin=slave,
    stdout=slave,
    stderr=err_w,
    preexec_fn=preexec,
    close_fds=True,
    env=env,
)
os.close(slave)
os.close(err_w)

err_buf = bytearray()
out_buf = bytearray()

if input_data:
    # Wait briefly for prompt to be written to stderr before sending TTY input
    deadline = time.time() + 3.0
    while time.time() < deadline:
        r, _, _ = select.select([err_r], [], [], 0.1)
        if r:
            chunk = os.read(err_r, 4096)
            if not chunk:
                break
            err_buf.extend(chunk)
            if b"Choice [1]:" in err_buf:
                break
        if p.poll() is not None:
            break
    os.write(master, input_data.encode("utf-8"))

while True:
    fds = []
    if master is not None:
        fds.append(master)
    if err_r is not None:
        fds.append(err_r)
    if not fds:
        break
    r, _, _ = select.select(fds, [], [], 2.0)
    if not r:
        if p.poll() is not None:
            break
        continue
    for fd in r:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            chunk = b""
        if not chunk:
            if fd == master:
                os.close(master)
                master = None
            else:
                os.close(err_r)
                err_r = None
        else:
            if fd == master:
                out_buf.extend(chunk)
            else:
                err_buf.extend(chunk)

if master is not None:
    os.close(master)
if err_r is not None:
    os.close(err_r)

rc = p.wait(timeout=5)
with open(out_file, "wb") as f:
    f.write(bytes(out_buf))
with open(err_file, "wb") as f:
    f.write(bytes(err_buf))
sys.exit(rc)
PY
  HOOK_LAST_RC="$rc"
  HOOK_LAST_OUT="$(cat "$out_file")"
  HOOK_LAST_ERR="$(cat "$err_file")"
  rm -f "$out_file" "$err_file"
}

# TTY tests across bash -ic and zsh -ic
for sh_bin in bash zsh; do
  # 8. M3: $HOME and ~/.ssh must NOT silently run on host — default Enter cancels (130), explicit '2' runs on host
  : > "$MOCK_HOST_LOG"
  run_hook_pty "$sh_bin" "$HOOK_HOME" "claude --version" $'\n'
  assert_eq "130" "$HOOK_LAST_RC" "$sh_bin TTY \$HOME default cancels with 130"
  assert_not_contains "$(cat "$MOCK_HOST_LOG")" "HOST:--version" "$sh_bin TTY \$HOME default does NOT run host claude"

  : > "$MOCK_HOST_LOG"
  run_hook_pty "$sh_bin" "$HOOK_HOME" "claude --version" $'2\n'
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin TTY \$HOME choice 2 exits 0"
  assert_contains "$HOOK_LAST_ERR" "[HOST — UNSANDBOXED]" "$sh_bin TTY \$HOME choice 2 prints [HOST — UNSANDBOXED] on stderr"
  assert_contains "$(cat "$MOCK_HOST_LOG")" "HOST:--version" "$sh_bin TTY \$HOME choice 2 runs host claude"

  : > "$MOCK_HOST_LOG"
  run_hook_pty "$sh_bin" "$HOOK_HOME/.ssh" "claude --version" $'2\n'
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin TTY ~/.ssh choice 2 exits 0"
  assert_contains "$HOOK_LAST_ERR" "[HOST — UNSANDBOXED]" "$sh_bin TTY ~/.ssh choice 2 prints [HOST — UNSANDBOXED]"
done

# Use isolated fresh dir-prefs for TTY 4-choice tests
TTY_PREFS="$HOOK_STATE/dir-prefs"
TTY_R1="$HOOK_WS/tty-r1"
TTY_R2="$HOOK_WS/tty-r2"
TTY_R2_FAIL="$HOOK_WS/tty-r2-fail"
TTY_R3="$HOOK_WS/tty-r3"
TTY_R4="$HOOK_WS/tty-r4"
TTY_EOF="$HOOK_WS/tty-eof"
mkdir -p "$TTY_R1" "$TTY_R2" "$TTY_R2_FAIL" "$TTY_R3" "$TTY_R4" "$TTY_EOF"
git -C "$TTY_R1" init -q
git -C "$TTY_R2" init -q
git -C "$TTY_R2_FAIL" init -q
git -C "$TTY_R4" init -q

# Multi-repo parent warning + Choice 1
: > "$MOCK_SBOX_LOG"
run_hook_pty zsh "$MULTI_PARENT" "claude -p test" $'1\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY choice 1 on multi-repo parent exits 0"
assert_contains "$HOOK_LAST_ERR" "multi-repo parent" "TTY multi-repo parent warning printed to stderr"
assert_contains "$HOOK_LAST_ERR" "repo-one" "TTY multi-repo warning lists repo-one"
assert_contains "$HOOK_LAST_ERR" "repo-two" "TTY multi-repo warning lists repo-two"
assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:claude -p test" "TTY choice 1 invokes sbox"
assert_not_contains "$(cat "$TTY_PREFS")" "$(realpath "$MULTI_PARENT")" "TTY choice 1 does not persist dir-prefs"

# Choice 2 when sbox ensure fails -> must NOT persist
: > "$MOCK_SBOX_LOG"
run_hook_pty bash "$TTY_R2_FAIL" "claude -p test" $'2\n' 1
if [[ "$HOOK_LAST_RC" -ne 0 ]]; then
  pass "TTY choice 2 exits non-zero when sbox ensure fails"
else
  fail "TTY choice 2 should exit non-zero when sbox ensure fails"
fi
assert_not_contains "$(cat "$TTY_PREFS")" "$(realpath "$TTY_R2_FAIL")" "TTY choice 2 does NOT persist when sbox ensure fails"

# Choice 2 when sbox ensure succeeds -> persists vm-dev\t<project_root>
: > "$MOCK_SBOX_LOG"
run_hook_pty zsh "$TTY_R2" "claude -p test" $'2\n' 0
assert_eq "0" "$HOOK_LAST_RC" "TTY choice 2 exits 0 when sbox ensure succeeds"
assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:ensure" "TTY choice 2 calls sbox ensure"
assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:claude -p test" "TTY choice 2 runs sbox claude"
assert_contains "$(cat "$TTY_PREFS")" "vm-dev	$(realpath "$TTY_R2")" "TTY choice 2 persists vm-dev rule"
assert_eq "600" "$(file_mode "$TTY_PREFS")" "dir-prefs retains mode 0600"

# Choice 3 -> host once, no persist
: > "$MOCK_HOST_LOG"
run_hook_pty bash "$TTY_R3" "claude --version" $'3\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY choice 3 exits 0"
assert_contains "$HOOK_LAST_ERR" "[HOST — UNSANDBOXED]" "TTY choice 3 prints [HOST — UNSANDBOXED]"
assert_contains "$(cat "$MOCK_HOST_LOG")" "HOST:--version" "TTY choice 3 runs host claude"
assert_not_contains "$(cat "$TTY_PREFS")" "$(realpath "$TTY_R3")" "TTY choice 3 does not persist"

# Choice 4 -> persists host\t<cwd_real> and deduplicates
printf 'legacy\t%s\n' "$(realpath "$TTY_R4")" >> "$TTY_PREFS"
: > "$MOCK_HOST_LOG"
run_hook_pty zsh "$TTY_R4" "claude --version" $'4\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY choice 4 exits 0"
assert_contains "$HOOK_LAST_ERR" "[HOST — UNSANDBOXED]" "TTY choice 4 prints [HOST — UNSANDBOXED]"
assert_contains "$(cat "$MOCK_HOST_LOG")" "HOST:--version" "TTY choice 4 runs host claude"
TTY_R4_REAL="$(realpath "$TTY_R4")"
R4_COUNT="$(grep -Fc "$TTY_R4_REAL" "$TTY_PREFS" || true)"
assert_eq "1" "$R4_COUNT" "TTY choice 4 deduplicates existing dir-prefs entry"
assert_contains "$(cat "$TTY_PREFS")" "host	$TTY_R4_REAL" "TTY choice 4 persists host rule"

# Ctrl-D / EOF abort
: > "$MOCK_SBOX_LOG"
: > "$MOCK_HOST_LOG"
run_hook_pty bash "$TTY_EOF" "claude -p hi" $'\x04'
if [[ "$HOOK_LAST_RC" -ne 0 ]]; then
  pass "TTY Ctrl-D/EOF aborts with non-zero exit"
else
  fail "TTY Ctrl-D/EOF should abort with non-zero exit"
fi
assert_eq "" "$(cat "$MOCK_SBOX_LOG")" "TTY Ctrl-D/EOF does not invoke sbox"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "TTY Ctrl-D/EOF does not invoke host claude"

# ---------------------------------------------------------------------------
# PART 2: sbox unit tests with mocked limactl and ssh
# ---------------------------------------------------------------------------
echo "--- Part 2: sbox CLI Unit Tests (Mocked limactl/ssh) ---"

SBOX_HOME="$TMP_ROOT/sbox-home"
SBOX_STATE="$TMP_ROOT/sbox-state"
SBOX_LIMA="$TMP_ROOT/sbox-lima"
MOCK_BIN="$TMP_ROOT/sbox-mock-bin"
MOCK_LIMA_LOG="$TMP_ROOT/mock-lima.log"
MOCK_SSH_LOG="$TMP_ROOT/mock-ssh.log"
mkdir -p "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_BIN"
chmod 0700 "$SBOX_STATE"

# Mock limactl supporting version, list --json, create, clone, start, stop, delete, shell
cat <<'EOF' > "$MOCK_BIN/limactl"
#!/usr/bin/env bash
set -euo pipefail
LIMA_HOME_DIR="${LIMA_HOME:-$HOME/.lima}"
mkdir -p "$LIMA_HOME_DIR"

cmd="${1:-}"
shift || true

case "$cmd" in
  --version)
    echo "limactl version 2.3.1"
    ;;
  list)
    # Emit NDJSON from instance dirs under $LIMA_HOME_DIR
    for d in "$LIMA_HOME_DIR"/*; do
      [[ -d "$d" ]] || continue
      name="$(basename "$d")"
      status="Stopped"
      [[ -f "$d/status" ]] && status="$(cat "$d/status")"
      python3 -c 'import json, sys; print(json.dumps({"name": sys.argv[1], "status": sys.argv[2], "disk": 1073741824}))' "$name" "$status"
    done
    ;;
  clone)
    printf 'CLONE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    mount_spec=""
    start_flag=0
    positional=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --mount-only) mount_spec="$2"; shift 2 ;;
        --start) start_flag=1; shift ;;
        *) positional+=("$1"); shift ;;
      esac
    done
    src="${positional[0]}"
    dst="${positional[1]}"
    mkdir -p "$LIMA_HOME_DIR/$dst"
    printf '%s\n' "$mount_spec" > "$LIMA_HOME_DIR/$dst/mount_spec"
    : > "$LIMA_HOME_DIR/$dst/ssh.config"
    if [[ "$start_flag" -eq 1 ]]; then
      echo "Running" > "$LIMA_HOME_DIR/$dst/status"
    else
      echo "Stopped" > "$LIMA_HOME_DIR/$dst/status"
    fi
    ;;
  start)
    printf 'START:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    for a in "$@"; do
      case "$a" in --*) ;; *) inst="$a" ;; esac
    done
    [[ -d "$LIMA_HOME_DIR/$inst" ]] || exit 1
    echo "Running" > "$LIMA_HOME_DIR/$inst/status"
    ;;
  stop)
    printf 'STOP:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    for a in "$@"; do
      case "$a" in --*) ;; *) inst="$a" ;; esac
    done
    [[ -d "$LIMA_HOME_DIR/$inst" ]] || exit 1
    echo "Stopped" > "$LIMA_HOME_DIR/$inst/status"
    ;;
  delete)
    printf 'DELETE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    for a in "$@"; do
      case "$a" in --*) ;; *) inst="$a" ;; esac
    done
    rm -rf "${LIMA_HOME_DIR:?}/${inst:?}"
    ;;
  shell)
    printf 'SHELL:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    workdir=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --workdir) workdir="$2"; shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) inst="$1"; shift; break ;;
      esac
    done
    if [[ "${1:-}" == "--" ]]; then
      shift
    fi
    joined="$*"
    # Respond to verify-sandbox.sh and sbox probes cleanly
    if [[ "$joined" == findmnt* ]]; then
      spec=""
      [[ -f "$LIMA_HOME_DIR/${inst:-}/mount_spec" ]] && spec="$(cat "$LIMA_HOME_DIR/$inst/mount_spec")"
      if [[ "$spec" == *:w ]]; then
        printf '%s rw,relatime\n' "${spec%:w}"
      else
        printf '%s ro,relatime\n' "$spec"
      fi
      exit 0
    fi
    if [[ "$joined" == "command -v "* ]]; then
      exit 0
    fi
    if [[ "$joined" == "sudo nft "* ]] || [[ "$joined" == "docker info"* ]] || [[ "$joined" == "test -f /etc/agent-sandbox-provisioned"* ]]; then
      exit 0
    fi
    if [[ "$joined" == *"SSH_AUTH_SOCK"* ]] || [[ "$joined" == *"192.168.5.2"* ]] || [[ "$joined" == *"BROWSER"* ]] || [[ "$joined" == *"/workspace-rw"* ]]; then
      if [[ "$joined" == *"/workspace-rw"* ]] && [[ "$joined" == *"diff --no-ext-diff HEAD"* ]]; then
        cat <<'DIFF'
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -1 +1,2 @@
 seed
+edited
DIFF
      fi
      exit 0
    fi
    exit 0
    ;;
  *)
    printf 'OTHER:%s %s\n' "$cmd" "$*" >> "${MOCK_LIMA_LOG}"
    ;;
esac
EOF
chmod 0755 "$MOCK_BIN/limactl"

cat <<'EOF' > "$MOCK_BIN/ssh"
#!/usr/bin/env bash
printf 'SSH:%s\n' "$*" >> "${MOCK_SSH_LOG}"
exit 0
EOF
chmod 0755 "$MOCK_BIN/ssh"

SBOX_WS="$TMP_ROOT/sbox-ws"
LONG_REPO="$SBOX_WS/very-long-repository-name-that-definitely-exceeds-thirty-one-characters"
NORMAL_REPO="$SBOX_WS/my-app"
COLON_REPO="$SBOX_WS/bad:repo"
COMMA_REPO="$SBOX_WS/bad,repo"
mkdir -p "$LONG_REPO" "$NORMAL_REPO" "$COLON_REPO" "$COMMA_REPO"
git -C "$LONG_REPO" init -q
git -C "$NORMAL_REPO" init -q

run_sbox() {
  local cwd="$1"
  shift
  local out_file="$TMP_ROOT/sbox-out.$$"
  local err_file="$TMP_ROOT/sbox-err.$$"
  local rc=0
  (
    cd "$cwd"
    env -i \
      HOME="$SBOX_HOME" \
      AGENT_SANDBOX_STATE_ROOT="$SBOX_STATE" \
      LIMA_HOME="$SBOX_LIMA" \
      MOCK_LIMA_LOG="$MOCK_LIMA_LOG" \
      MOCK_SSH_LOG="$MOCK_SSH_LOG" \
      PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
      "$SBOX_BIN" "$@" < /dev/null > "$out_file" 2> "$err_file"
  ) || rc=$?
  SBOX_LAST_RC="$rc"
  SBOX_LAST_OUT="$(cat "$out_file")"
  SBOX_LAST_ERR="$(cat "$err_file")"
  rm -f "$out_file" "$err_file"
}

# 0. Version flag
run_sbox "$NORMAL_REPO" --version
assert_eq "0" "$SBOX_LAST_RC" "sbox --version exits 0"
assert_contains "$SBOX_LAST_OUT" "sbox 1.0.0" "sbox --version prints version"

# 1. Sealing guards: missing sbox-base -> fail
run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "sbox refuses clone when sbox-base is missing"
else
  fail "sbox should refuse clone when sbox-base is missing"
fi

# Create unsealed Stopped sbox-base -> still refuse
mkdir -p "$SBOX_LIMA/sbox-base"
echo "Stopped" > "$SBOX_LIMA/sbox-base/status"
run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "unsealed" <<< "$SBOX_LAST_ERR"; then
  pass "sbox refuses clone when sbox-base.seal is missing"
else
  fail "sbox should refuse clone when sbox-base.seal is missing"
fi

# Seal sbox-base (and sbox-base-clean for --strict) but set status Running -> refuse
echo '{"agents":["claude"],"lima_yaml_sha256":"stale"}' > "$SBOX_STATE/sbox-base.seal"
chmod 0600 "$SBOX_STATE/sbox-base.seal"
mkdir -p "$SBOX_LIMA/sbox-base-clean"
echo "Stopped" > "$SBOX_LIMA/sbox-base-clean/status"
echo '{"agents":["claude"]}' > "$SBOX_STATE/sbox-base-clean.seal"
chmod 0600 "$SBOX_STATE/sbox-base-clean.seal"
echo "Running" > "$SBOX_LIMA/sbox-base/status"
run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Stopped" <<< "$SBOX_LAST_ERR"; then
  pass "sbox refuses clone when sbox-base is Running"
else
  fail "sbox should refuse clone when sbox-base is Running"
fi

# Set sbox-base Stopped -> ready for clones
echo "Stopped" > "$SBOX_LIMA/sbox-base/status"

# 2. Strict positional grammar & flag-collision tests
run_sbox "$NORMAL_REPO" --bogus shell
if [[ "$SBOX_LAST_RC" -eq 1 ]]; then pass "sbox rejects unknown pre-flag --bogus with exit 1"; else fail "sbox --bogus rc=$SBOX_LAST_RC"; fi

run_sbox "$NORMAL_REPO" start
if [[ "$SBOX_LAST_RC" -eq 1 ]]; then pass "sbox rejects unknown subcommand 'start' with exit 1"; else fail "sbox start rc=$SBOX_LAST_RC"; fi

run_sbox "$NORMAL_REPO" --name foo shell
if [[ "$SBOX_LAST_RC" -eq 1 ]]; then pass "sbox rejects --name flag with exit 1"; else fail "sbox --name rc=$SBOX_LAST_RC"; fi

: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" claude --strict --help
assert_eq "0" "$SBOX_LAST_RC" "sbox claude --strict --help exits 0"
assert_contains "$SBOX_LAST_ERR" "older lima-dev.yaml" "M1 seal check warns when lima_yaml_sha256 is stale"
CLONE_LINE="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 || true)"
assert_contains "$CLONE_LINE" ":w --start sbox-base sbox-my-app-" "sbox claude --strict --help runs in vm-dev mode (no -s)"
SHELL_EXEC_LINE="$(grep '^SHELL:' "$MOCK_LIMA_LOG" | tail -n1 || true)"
assert_contains "$SHELL_EXEC_LINE" "claude --strict --help" "sbox claude --strict --help forwards --strict --help verbatim"

: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" --strict claude --help
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict claude --help exits 0 (err: $SBOX_LAST_ERR)"
CLONE_STRICT_LINE="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 || true)"
assert_contains "$CLONE_STRICT_LINE" "sbox-base-clean" "H2: --strict clones from zero-credential sbox-base-clean"
assert_contains "$CLONE_STRICT_LINE" "-s" "sbox --strict claude --help selects strict (-s) VM"
SHELL_STRICT_LINE="$(grep '^SHELL:' "$MOCK_LIMA_LOG" | tail -n1 || true)"
assert_not_contains "$SHELL_STRICT_LINE" "--strict" "sbox --strict claude --help does not leak --strict to claude"
assert_contains "$SHELL_STRICT_LINE" "claude --help" "sbox --strict claude --help forwards --help verbatim"

# 3. Bounded VM name <= 31 chars for very long repo name
: > "$MOCK_LIMA_LOG"
run_sbox "$LONG_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "sbox ensure on long repo exits 0 (err: $SBOX_LAST_ERR)"
LONG_VM_NAME="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 | awk '{print $NF}' || true)"
if [[ "${#LONG_VM_NAME}" -le 31 ]] && [[ "$LONG_VM_NAME" == sbox-* ]]; then
  pass "Bounded vm-dev VM name length <= 31 (${#LONG_VM_NAME}: $LONG_VM_NAME)"
else
  fail "VM name exceeds 31 chars: '$LONG_VM_NAME' (${#LONG_VM_NAME})"
fi

: > "$MOCK_LIMA_LOG"
run_sbox "$LONG_REPO" --strict ensure
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict ensure on long repo exits 0 (err: $SBOX_LAST_ERR)"
LONG_STRICT_NAME="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 | awk '{print $NF}' || true)"
if [[ "${#LONG_STRICT_NAME}" -le 31 ]] && [[ "$LONG_STRICT_NAME" == *-s ]]; then
  pass "Bounded --strict VM name length <= 31 (${#LONG_STRICT_NAME}: $LONG_STRICT_NAME)"
else
  fail "Strict VM name exceeds 31 chars: '$LONG_STRICT_NAME' (${#LONG_STRICT_NAME})"
fi

# 4. ':' and ',' workspace path rejection, and space-containing workspace path support
run_sbox "$COLON_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then pass "sbox rejects ':' in workspace path"; else fail "sbox allowed ':' workspace"; fi
run_sbox "$COMMA_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then pass "sbox rejects ',' in workspace path"; else fail "sbox allowed ',' workspace"; fi

SPACE_REPO="$SBOX_WS/my space repo"
mkdir -p "$SPACE_REPO"
git -C "$SPACE_REPO" init -q
run_sbox "$SPACE_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "sbox ensure succeeds for workspace path containing spaces (err: $SBOX_LAST_ERR)"

# 5. Ambiguity error when both vm-dev and strict exist for NORMAL_REPO
for sub in stop destroy "forward 8080 18080" export-patch; do
  # shellcheck disable=SC2086
  run_sbox "$NORMAL_REPO" $sub
  if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Both vm-dev" <<< "$SBOX_LAST_ERR"; then
    pass "sbox $sub errors on vm-dev/strict ambiguity"
  else
    fail "sbox $sub should error on ambiguity (rc=$SBOX_LAST_RC)"
  fi
done

# 6. forward port validation & --strict block unless --allow-strict & SSH flags
for bad_fwd in "0" "65536" "80" "abc" "08080" "8080 1023" "8080 08080"; do
  # shellcheck disable=SC2086
  run_sbox "$NORMAL_REPO" --vm-dev forward $bad_fwd
  if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
    pass "sbox forward rejects invalid ports: '$bad_fwd'"
  else
    fail "sbox forward should reject '$bad_fwd'"
  fi
done

run_sbox "$NORMAL_REPO" --strict forward 8080 18080
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq -- "--allow-strict" <<< "$SBOX_LAST_ERR"; then
  pass "sbox --strict forward blocked without --allow-strict"
else
  fail "sbox --strict forward should require --allow-strict"
fi

: > "$MOCK_SSH_LOG"
run_sbox "$NORMAL_REPO" --vm-dev forward 8080 18080
assert_eq "0" "$SBOX_LAST_RC" "sbox --vm-dev forward 8080 18080 exits 0"
SSH_CMD_LINE="$(cat "$MOCK_SSH_LOG")"
assert_contains "$SSH_CMD_LINE" "-o ControlMaster=no" "sbox forward passes ControlMaster=no"
assert_contains "$SSH_CMD_LINE" "-o ControlPath=none" "sbox forward passes ControlPath=none"
assert_contains "$SSH_CMD_LINE" "-L 127.0.0.1:18080:127.0.0.1:8080" "sbox forward binds 127.0.0.1"

: > "$MOCK_SSH_LOG"
run_sbox "$NORMAL_REPO" --strict --allow-strict forward 8080 18081
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict --allow-strict forward exits 0"
assert_contains "$(cat "$MOCK_SSH_LOG")" "-L 127.0.0.1:18081:127.0.0.1:8080" "sbox --strict --allow-strict forward invokes ssh tunnel"

# 7. Disambiguated stop, export-patch, destroy, and forget
run_sbox "$NORMAL_REPO" --strict export-patch --out "$TMP_ROOT/mock-exported.patch"
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict export-patch succeeds when disambiguated"

run_sbox "$NORMAL_REPO" --vm-dev stop
assert_eq "0" "$SBOX_LAST_RC" "sbox --vm-dev stop succeeds"

run_sbox "$NORMAL_REPO" --vm-dev destroy
assert_eq "0" "$SBOX_LAST_RC" "sbox --vm-dev destroy succeeds"

run_sbox "$NORMAL_REPO" --strict destroy
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict destroy succeeds"

# 8. sbox forget (missing dir-prefs graceful + literal removal without prefix collision)
rm -f "$SBOX_STATE/dir-prefs"
run_sbox "$NORMAL_REPO" forget
assert_eq "0" "$SBOX_LAST_RC" "sbox forget handles missing dir-prefs gracefully"

NORMAL_REPO_REAL="$(realpath "$NORMAL_REPO")"
cat <<EOF > "$SBOX_STATE/dir-prefs"
vm-dev	${NORMAL_REPO_REAL}
vm-dev	${NORMAL_REPO_REAL}-2
host	/tmp/unrelated
EOF
chmod 0600 "$SBOX_STATE/dir-prefs"

run_sbox "$NORMAL_REPO" forget
assert_eq "0" "$SBOX_LAST_RC" "sbox forget exits 0"
PREFS_AFTER_FORGET="$(cat "$SBOX_STATE/dir-prefs")"
if grep -Fxq "vm-dev	${NORMAL_REPO_REAL}" "$SBOX_STATE/dir-prefs"; then
  fail "sbox forget removed exact project root"
else
  pass "sbox forget removed exact project root"
fi
assert_contains "$PREFS_AFTER_FORGET" "${NORMAL_REPO_REAL}-2" "sbox forget preserved /proj/app-2"
assert_contains "$PREFS_AFTER_FORGET" "/tmp/unrelated" "sbox forget preserved unrelated entry"

# ---------------------------------------------------------------------------
# PART 3: Isolated-home sbox install / uninstall & portable export-script tests
# ---------------------------------------------------------------------------
echo "--- Part 3: Isolated-Home sbox install/uninstall & export-script Evals ---"

# 1. sbox install --no-shell-hook
INST_NOHOOK_HOME="$TMP_ROOT/inst-nohook-home"
INST_NOHOOK_STATE="$TMP_ROOT/inst-nohook-state"
mkdir -p "$INST_NOHOOK_HOME"
env HOME="$INST_NOHOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_NOHOOK_STATE" \
  "$SBOX_BIN" install --no-shell-hook < /dev/null >/dev/null

if [[ ! -e "$INST_NOHOOK_HOME/.agents/skills/agent-sandbox-bootstrap" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.claude/skills/agent-sandbox-bootstrap" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.gemini/config/skills/agent-sandbox-bootstrap" ]] && \
   [[ -f "$INST_NOHOOK_STATE/runtime/assets/lima-dev.yaml" ]] && \
   [[ -x "$INST_NOHOOK_STATE/runtime/scripts/verify-sandbox.sh" ]] && \
   [[ -x "$INST_NOHOOK_HOME/.local/bin/sbox" ]] && \
   [[ "$(file_mode "$INST_NOHOOK_HOME/.local/bin/sbox")" == "755" ]]; then
  pass "sbox install --no-shell-hook installs sbox (0755) + runtime assets without touching skill dirs"
else
  fail "sbox install --no-shell-hook missing runtime assets/sbox or unexpectedly touched skill dirs"
fi

if [[ ! -e "$INST_NOHOOK_STATE/shell-hook.sh" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.zshrc" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.bashrc" ]]; then
  pass "sbox install --no-shell-hook does not create shell-hook.sh or touch .zshrc/.bashrc"
else
  fail "sbox install --no-shell-hook unexpectedly created shell hook or RC files"
fi

# 2. Full sbox install + symlinked dotfile preservation + broken symlink safety + idempotency
INST_HOME="$TMP_ROOT/inst-home"
INST_STATE="$TMP_ROOT/inst-state"
DOTFILES="$TMP_ROOT/dotfiles"
mkdir -p "$INST_HOME" "$DOTFILES"

printf 'export MY_EXISTING_ZSHRC=1\n' > "$DOTFILES/zshrc"
chmod 0640 "$DOTFILES/zshrc"
ln -s "$DOTFILES/zshrc" "$INST_HOME/.zshrc"
ln -s "$DOTFILES/missing-bashrc" "$INST_HOME/.bashrc"

INST_ERR="$TMP_ROOT/inst-err.log"
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" \
  "$SBOX_BIN" install < /dev/null >/dev/null 2>"$INST_ERR"

assert_eq "700" "$(file_mode "$INST_STATE")" "sbox install creates STATE_ROOT with mode 0700"
assert_eq "600" "$(file_mode "$INST_STATE/shell-hook.sh")" "sbox install installs shell-hook.sh with mode 0600"

if [[ -L "$INST_HOME/.zshrc" ]] && [[ "$(file_mode "$DOTFILES/zshrc")" == "640" ]] && \
   grep -Fq "MY_EXISTING_ZSHRC=1" "$DOTFILES/zshrc" && \
   grep -Fq "# >>> agent-sandbox shell hook >>>" "$DOTFILES/zshrc"; then
  pass "sbox install preserves symlinked .zshrc, original content, and 0640 permissions"
else
  fail "sbox install failed symlinked .zshrc preservation"
fi

if [[ -L "$INST_HOME/.bashrc" ]] && [[ ! -e "$INST_HOME/.bashrc" ]] && \
   grep -Fq "broken symlink" "$INST_ERR"; then
  pass "sbox install warns and skips broken .bashrc symlink without clobbering"
else
  fail "sbox install did not safely skip broken .bashrc symlink"
fi

# Idempotency on second install
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" \
  "$SBOX_BIN" install < /dev/null >/dev/null 2>/dev/null
HOOK_BLOCK_COUNT="$(grep -Fc "# >>> agent-sandbox shell hook >>>" "$DOTFILES/zshrc")"
assert_eq "1" "$HOOK_BLOCK_COUNT" "sbox install RC hook block injection is idempotent"

# 3. H3 & H4: Safe sbox uninstall (marker check + deletes ONLY tracked sbox VMs)
UNMARKED_STATE="$TMP_ROOT/unmarked-state"
mkdir -p "$UNMARKED_STATE"
echo "precious" > "$UNMARKED_STATE/keep.txt"
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$UNMARKED_STATE" "$SBOX_BIN" uninstall -y < /dev/null >/dev/null 2>&1 && \
   [[ -f "$UNMARKED_STATE/keep.txt" ]]; then
  pass "H3: sbox uninstall refuses to delete STATE_ROOT without .agent-sandbox-state-marker"
else
  fail "H3: sbox uninstall deleted or accepted unmarked STATE_ROOT"
fi

INST_LIMA="$TMP_ROOT/inst-lima"
mkdir -p "$INST_LIMA/sbox-base" "$INST_LIMA/sbox-base-clean" "$INST_LIMA/sbox-demo-12345678" "$INST_LIMA/sbox-untracked-999" "$INST_LIMA/other-vm"
mkdir -p "$INST_STATE/instances"
echo '{"instance":"sbox-demo-12345678"}' > "$INST_STATE/instances/sbox-demo-12345678.meta"
echo "Stopped" > "$INST_LIMA/sbox-base/status"
echo "Stopped" > "$INST_LIMA/sbox-base-clean/status"
echo "Running" > "$INST_LIMA/sbox-demo-12345678/status"
echo "Running" > "$INST_LIMA/sbox-untracked-999/status"
echo "Running" > "$INST_LIMA/other-vm/status"

env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" LIMA_HOME="$INST_LIMA" \
  MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
  "$SBOX_BIN" uninstall -y < /dev/null >/dev/null 2>/dev/null

if [[ ! -d "$INST_LIMA/sbox-base" ]] && [[ ! -d "$INST_LIMA/sbox-base-clean" ]] && \
   [[ ! -d "$INST_LIMA/sbox-demo-12345678" ]] && \
   [[ -d "$INST_LIMA/sbox-untracked-999" ]] && [[ -d "$INST_LIMA/other-vm" ]]; then
  pass "H4: sbox uninstall deletes only base + tracked meta VMs, leaving untracked sbox-* and other VMs untouched"
else
  fail "H4: sbox uninstall deleted untracked VM or missed tracked VM"
fi

if [[ ! -e "$INST_HOME/.local/bin/sbox" ]] && \
   [[ ! -e "$INST_STATE" ]]; then
  pass "sbox uninstall removes sbox and entire state/runtime dir (zero trace)"
else
  fail "sbox uninstall left artifacts behind"
fi

if [[ -L "$INST_HOME/.zshrc" ]] && [[ "$(file_mode "$DOTFILES/zshrc")" == "640" ]] && \
   grep -Fq "MY_EXISTING_ZSHRC=1" "$DOTFILES/zshrc" && \
   ! grep -Fq "# >>> agent-sandbox shell hook >>>" "$DOTFILES/zshrc"; then
  pass "sbox uninstall strips RC hook block while keeping symlinked .zshrc intact"
else
  fail "sbox uninstall did not cleanly preserve symlinked .zshrc"
fi

# 4. Portable sbox export-script (zero hardcoded workspace paths, runtime denylist validation)
PORTABLE_OUT="$TMP_ROOT/portable-sbox-bootstrap.sh"
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" \
  "$SBOX_BIN" export-script --out "$PORTABLE_OUT" >/dev/null

if [[ -x "$PORTABLE_OUT" ]] && bash -n "$PORTABLE_OUT"; then
  pass "sbox export-script generates executable bash-valid portable script"
else
  fail "sbox export-script output invalid or non-executable"
fi

if ! grep -Fq "$TMP_ROOT" "$PORTABLE_OUT" && ! grep -Fq "$REPO_ROOT" "$PORTABLE_OUT"; then
  pass "sbox export-script contains zero hardcoded host/workspace paths"
else
  fail "sbox export-script leaked hardcoded host/workspace path"
fi

if ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace / >/dev/null 2>&1 && \
   ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace "$INST_HOME" >/dev/null 2>&1; then
  pass "Exported portable script enforces runtime denylist on / and HOME"
else
  fail "Exported portable script failed runtime denylist check"
fi

if python3 -c '
import sys
guards = open(sys.argv[1], "rb").read()
exported = open(sys.argv[2], "rb").read()
sys.exit(0 if guards in exported else 1)
' "$SKILL_DIR/scripts/lib/guards.sh" "$PORTABLE_OUT"; then
  pass "Exported portable script embeds byte-identical scripts/lib/guards.sh"
else
  fail "Exported portable script does not contain byte-identical scripts/lib/guards.sh"
fi

# 5. Scoped enabled-agents (set once during sbox install --agents claude)
SCOPED_HOME="$TMP_ROOT/scoped-home"
SCOPED_STATE="$TMP_ROOT/scoped-state"
mkdir -p "$SCOPED_HOME"
env HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" \
  "$SBOX_BIN" install --agents claude < /dev/null >/dev/null

assert_eq "claude" "$(cat "$SCOPED_STATE/enabled-agents")" "sbox install --agents claude persists enabled-agents"
assert_eq "600" "$(file_mode "$SCOPED_STATE/enabled-agents")" "enabled-agents has mode 0600"

for sh_bin in bash zsh; do
  SCOPED_CHECK="$(
    env -i HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" PATH="/usr/bin:/bin" \
      "$sh_bin" -ic '
        . "$AGENT_SANDBOX_STATE_ROOT/shell-hook.sh"
        printf "claude=%s codex=%s agy=%s\n" \
          "$(type claude 2>/dev/null | grep -qi function && echo fn || echo no)" \
          "$(type codex 2>/dev/null | grep -qi function && echo fn || echo no)" \
          "$(type agy 2>/dev/null | grep -qi function && echo fn || echo no)"
      ' 2>/dev/null || true
  )"
  assert_contains "$SCOPED_CHECK" "claude=fn codex=no agy=no" "$sh_bin -ic wraps only enabled agent (claude), leaving codex & agy untouched"
done

echo ""
echo "Layer 0 (sbox & shell-hook) Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
