#!/usr/bin/env bash
set -euo pipefail

# Layer 0 Isolated Runtime Evals for shell-hook.sh and sbox CLI.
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

echo "=== Layer 0: Shell Hook and sbox CLI Evals ==="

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

# Mock ~/.local/bin/sbox that forwards _gate to real sbox while logging/mocking tool/ensure calls
MOCK_SBOX_LOG="$TMP_ROOT/mock-sbox.log"
cat <<'EOF' > "$HOOK_HOME/.local/bin/sbox"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "_gate" ]]; then
  exec "${REAL_SBOX_BIN}" "$@"
fi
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
      REAL_SBOX_BIN="$SBOX_BIN" \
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
  python3 - "$shell_bin" "$cwd" "$cmd" "$input_data" "$HOOK_HOME" "$HOOK_STATE" "$SBOX_BIN" "$MOCK_SBOX_LOG" "$MOCK_HOST_LOG" "$ensure_fail" "$out_file" "$err_file" <<'PY' || rc=$?
import fcntl, os, pty, select, subprocess, sys, termios, time

(shell_bin, cwd, cmd, input_data, hook_home, hook_state,
 real_sbox_bin, sbox_log, host_log, ensure_fail, out_file, err_file) = sys.argv[1:]

master, slave = pty.openpty()
err_r, err_w = os.pipe()

def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

env = {
    "HOME": hook_home,
    "AGENT_SANDBOX_STATE_ROOT": hook_state,
    "REAL_SBOX_BIN": real_sbox_bin,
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
    # Wait briefly for prompt before sending TTY input
    deadline = time.time() + 3.0
    while time.time() < deadline:
        watch = [fd for fd in (err_r, master) if fd is not None]
        if not watch:
            break
        r, _, _ = select.select(watch, [], [], 0.1)
        if r:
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
                elif fd == master:
                    out_buf.extend(chunk)
                else:
                    err_buf.extend(chunk)
            if b"Choice [1]:" in err_buf or b"Choice [1]:" in out_buf:
                break
        if p.poll() is not None:
            break
    if master is not None:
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

# Mock limactl supporting version, list --json, create, edit, clone, start, stop, delete, shell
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
  create)
    printf 'CREATE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --name) inst="$2"; shift 2 ;;
        --name=*) inst="${1#--name=}"; shift ;;
        --cpus|--memory|--disk) shift 2 ;;
        --*) shift ;;
        *) shift ;;
      esac
    done
    [[ -n "$inst" ]] || exit 1
    mkdir -p "$LIMA_HOME_DIR/$inst"
    echo "Stopped" > "$LIMA_HOME_DIR/$inst/status"
    : > "$LIMA_HOME_DIR/$inst/ssh.config"
    printf 'hostLoopback: false\n' > "$LIMA_HOME_DIR/$inst/lima.yaml"
    ;;
  edit)
    printf 'EDIT:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    set_expr=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --set) set_expr="$2"; shift 2 ;;
        --set=*) set_expr="${1#--set=}"; shift ;;
        -*) shift ;;
        *) inst="$1"; shift ;;
      esac
    done
    [[ -n "$inst" ]] && [[ -d "$LIMA_HOME_DIR/$inst" ]] || exit 1
    if [[ -f "$LIMA_HOME_DIR/$inst/status" ]] && [[ "$(cat "$LIMA_HOME_DIR/$inst/status")" == "Running" ]]; then
      echo "instance \"$inst\" is running; stop it first" >&2
      exit 1
    fi
    if grep -Fq '"hostPort"' <<< "$set_expr"; then
      printf 'hostLoopback: false\nportForwards:\n  - guestPort: 1455\n    hostPort: 1455\n' > "$LIMA_HOME_DIR/$inst/lima.yaml"
    else
      printf 'hostLoopback: false\nportForwards:\n  - guestPort: 443\n    ignore: true\n' > "$LIMA_HOME_DIR/$inst/lima.yaml"
    fi
    ;;
  clone)
    printf 'CLONE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    mount_specs=()
    start_flag=0
    positional=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --mount-only) mount_specs+=("$2"); shift 2 ;;
        --start) start_flag=1; shift ;;
        *) positional+=("$1"); shift ;;
      esac
    done
    src="${positional[0]}"
    dst="${positional[1]}"
    mkdir -p "$LIMA_HOME_DIR/$dst"
    : > "$LIMA_HOME_DIR/$dst/mount_spec"
    for ms in "${mount_specs[@]+"${mount_specs[@]}"}"; do
      printf '%s\n' "$ms" >> "$LIMA_HOME_DIR/$dst/mount_spec"
    done
    : > "$LIMA_HOME_DIR/$dst/ssh.config"
    printf 'hostLoopback: false\n' > "$LIMA_HOME_DIR/$dst/lima.yaml"
    if [[ -f "$LIMA_HOME_DIR/$src/auth_payload" ]]; then
      cp "$LIMA_HOME_DIR/$src/auth_payload" "$LIMA_HOME_DIR/$dst/auth_payload"
    fi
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
    if [[ "${MOCK_LIMA_FAIL_START_INST:-}" == "$inst" ]]; then
      echo "MOCK_START_FAIL: $inst" >&2
      exit 1
    fi
    [[ -d "$LIMA_HOME_DIR/$inst" ]] || exit 1
    echo "Running" > "$LIMA_HOME_DIR/$inst/status"
    ;;
  stop)
    printf 'STOP:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    for a in "$@"; do
      case "$a" in --*) ;; *) inst="$a" ;; esac
    done
    if [[ "${MOCK_LIMA_FAIL_STOP_INST:-}" == "$inst" ]]; then
      echo "MOCK_STOP_FAIL: $inst" >&2
      exit 1
    fi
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
    inst=""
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
    # Respond to sbox verify and sbox probes cleanly
    if [[ "$joined" == findmnt* ]]; then
      if [[ "${MOCK_LIMA_ROSETTA_MOUNT:-0}" -eq 1 ]]; then
        printf '/mnt/lima-rosetta ro,relatime\n'
      elif [[ "${MOCK_LIMA_ROSETTA_MOUNT:-0}" == "rw" ]]; then
        printf '/mnt/lima-rosetta rw,relatime\n'
      fi
      if [[ -f "$LIMA_HOME_DIR/${inst:-}/mount_spec" ]]; then
        while IFS= read -r spec; do
          [[ -n "$spec" ]] || continue
          if [[ "$spec" == *:w ]]; then
            escaped="${spec%:w}"
            escaped="${escaped// /\\x20}"
            printf '%s rw,relatime\n' "$escaped"
          else
            escaped="${spec}"
            escaped="${escaped// /\\x20}"
            printf '%s ro,relatime\n' "$escaped"
          fi
        done < "$LIMA_HOME_DIR/$inst/mount_spec"
      fi
      exit 0
    fi
    if [[ "$joined" == "command -v "* ]]; then
      exit 0
    fi
    if [[ "$joined" == "sudo nft "* ]]; then
      cnt_file="$LIMA_HOME_DIR/${inst:-_default}/nft_cnt"
      cnt=0
      [[ -f "$cnt_file" ]] && cnt="$(cat "$cnt_file")"
      cnt=$((cnt + 1))
      printf '%s\n' "$cnt" > "$cnt_file"
      cat <<NFTEOF
table inet agent_sandbox {
  chain output {
    oifname "eth0" counter packets 1 bytes 64
    counter blocked_lan_ipv4 { packets ${cnt} bytes 0 }
    counter blocked_cgnat_ipv4 { packets ${cnt} bytes 0 }
    counter blocked_link_local_ipv4 { packets ${cnt} bytes 0 }
  }
}
NFTEOF
      exit 0
    fi
    if [[ "$joined" == "ip -o -4 route show default"* ]]; then
      echo "default via 192.168.5.2 dev eth0"
      exit 0
    fi
    if [[ "$joined" == "docker info"* ]] || [[ "$joined" == "test -f /etc/agent-sandbox-provisioned"* ]]; then
      exit 0
    fi
    if [[ "$joined" == *"exec tar -cf -"* ]]; then
      if [[ "${MOCK_LIMA_FAIL_AUTH_EXPORT:-0}" -eq 1 ]]; then
        echo "MOCK_AUTH_EXPORT_FAIL" >&2
        exit 1
      fi
      if [[ -f "$LIMA_HOME_DIR/${inst:-}/auth_payload" ]]; then
        cat "$LIMA_HOME_DIR/${inst:-}/auth_payload"
        exit 0
      fi
      exit 3
    fi
    if [[ "$joined" == *"tar --no-same-owner -xf -"* ]] || [[ "$joined" == *"tar -xf -"* ]]; then
      if [[ "${MOCK_LIMA_FAIL_AUTH_IMPORT:-0}" -eq 1 ]]; then
        echo "MOCK_AUTH_IMPORT_FAIL" >&2
        exit 1
      fi
      cat > "$LIMA_HOME_DIR/${inst:-}/auth_payload"
      exit 0
    fi
    if [[ "$joined" == *"auth', 'status'"* ]] || [[ "$joined" == *"AGENT_SIGNIN_PROBE"* ]]; then
      printf '%s\n' "${MOCK_LIMA_SIGNED_IN_JSON:-[]}"
      exit 0
    fi
    if [[ "$joined" == "python3 -"* ]]; then
      # Mock per-repo export-patch JSON payload from guest
      python3 -c '
import base64, json
diff = b"diff --git a/README.md b/README.md\nindex 1111111..2222222 100644\n--- a/README.md\n+++ b/README.md\n@@ -1 +1,2 @@\n seed\n+edited\n"
print(json.dumps({
    "repos_found": 1,
    "patches": [{"repo": "my-app", "filename": "my-app.patch", "diff_b64": base64.b64encode(diff).decode("ascii")}],
}))
'
      exit 0
    fi
    if [[ "$joined" == *"SSH_AUTH_SOCK"* ]] || [[ "$joined" == *"192.168.5.2"* ]] || [[ "$joined" == *"blocked_lan_ipv4"* ]] || [[ "$joined" == *"BROWSER"* ]] || [[ "$joined" == *"/workspace-rw"* ]]; then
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
      MOCK_LIMA_FAIL_START_INST="${MOCK_LIMA_FAIL_START_INST:-}" \
      MOCK_LIMA_FAIL_STOP_INST="${MOCK_LIMA_FAIL_STOP_INST:-}" \
      MOCK_LIMA_FAIL_AUTH_EXPORT="${MOCK_LIMA_FAIL_AUTH_EXPORT:-0}" \
      MOCK_LIMA_FAIL_AUTH_IMPORT="${MOCK_LIMA_FAIL_AUTH_IMPORT:-0}" \
      MOCK_LIMA_SIGNED_IN_JSON="${MOCK_LIMA_SIGNED_IN_JSON:-[]}" \
      MOCK_LIMA_ROSETTA_MOUNT="${MOCK_LIMA_ROSETTA_MOUNT:-0}" \
      SBOX_ROSETTA="${SBOX_ROSETTA:-1}" \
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
assert_contains "$SBOX_LAST_OUT" "sbox 0.2.0" "sbox --version prints version"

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
CLONE_STRICT_VM="$(printf '%s\n' "$CLONE_STRICT_LINE" | awk '{print $NF}')"
if [[ "$CLONE_STRICT_VM" =~ ^sbox-my-app-[0-9a-f]{8}-s$ ]]; then
  pass "sbox --strict claude --help selects strict (-s) VM ($CLONE_STRICT_VM)"
else
  fail "sbox --strict claude --help expected sbox-my-app-<hash8>-s, got '$CLONE_STRICT_VM'"
fi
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
for sub in stop destroy "forward 18080:8080" export-patch "refresh -y"; do
  # shellcheck disable=SC2086
  run_sbox "$NORMAL_REPO" $sub
  if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Both vm-dev" <<< "$SBOX_LAST_ERR"; then
    pass "sbox $sub errors on vm-dev/strict ambiguity"
  else
    fail "sbox $sub should error on ambiguity (rc=$SBOX_LAST_RC)"
  fi
done

# 6. forward port validation (multi-port <port|host:guest>...) & --strict block unless --allow-strict & SSH flags
for bad_fwd in "0" "65536" "80" "abc" "08080" "1023:8080" "08080:8080" "8080:" ":8080" "1:2:3" "3000 3000" "18080:8080 18080:9090"; do
  # shellcheck disable=SC2086
  run_sbox "$NORMAL_REPO" --vm-dev forward $bad_fwd
  if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
    pass "sbox forward rejects invalid ports: '$bad_fwd'"
  else
    fail "sbox forward should reject '$bad_fwd'"
  fi
done

run_sbox "$NORMAL_REPO" --strict forward 18080:8080
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq -- "--allow-strict" <<< "$SBOX_LAST_ERR"; then
  pass "sbox --strict forward blocked without --allow-strict"
else
  fail "sbox --strict forward should require --allow-strict"
fi

: > "$MOCK_SSH_LOG"
run_sbox "$NORMAL_REPO" --vm-dev forward 3000 18080:8080 5432
assert_eq "0" "$SBOX_LAST_RC" "sbox --vm-dev forward multi-port exits 0"
SSH_CMD_LINE="$(cat "$MOCK_SSH_LOG")"
assert_contains "$SSH_CMD_LINE" "-o ControlMaster=no" "sbox forward passes ControlMaster=no"
assert_contains "$SSH_CMD_LINE" "-o ControlPath=none" "sbox forward passes ControlPath=none"
assert_contains "$SSH_CMD_LINE" "-L 127.0.0.1:3000:127.0.0.1:3000" "sbox forward binds bare port 3000"
assert_contains "$SSH_CMD_LINE" "-L 127.0.0.1:18080:127.0.0.1:8080" "sbox forward binds host:guest 18080:8080"
assert_contains "$SSH_CMD_LINE" "-L 127.0.0.1:5432:127.0.0.1:5432" "sbox forward binds bare port 5432"

: > "$MOCK_SSH_LOG"
run_sbox "$NORMAL_REPO" --strict --allow-strict forward 18081:8080
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict --allow-strict forward exits 0"
assert_contains "$(cat "$MOCK_SSH_LOG")" "-L 127.0.0.1:18081:127.0.0.1:8080" "sbox --strict --allow-strict forward invokes ssh tunnel"

# 7. Disambiguated stop, per-repo export-patch, destroy, and forget
MOCK_PATCH_DIR="$TMP_ROOT/mock-exported-patches"
run_sbox "$NORMAL_REPO" --strict export-patch --out "$MOCK_PATCH_DIR"
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict export-patch succeeds when disambiguated"
if [[ -s "$MOCK_PATCH_DIR/my-app.patch" ]]; then
  pass "sbox --strict export-patch wrote per-repo patch file into output directory"
else
  fail "sbox --strict export-patch did not create expected my-app.patch in $MOCK_PATCH_DIR"
fi

# F-01 regression: untrusted repo with malicious core.worktree must NOT hijack mount target
VICTIM_DIR="$SBOX_WS/victim-secrets"
EVIL_WT_REPO="$SBOX_WS/evil-worktree-repo"
mkdir -p "$VICTIM_DIR" "$EVIL_WT_REPO"
git -C "$EVIL_WT_REPO" init -q
git -C "$EVIL_WT_REPO" config core.worktree "$VICTIM_DIR"
: > "$MOCK_LIMA_LOG"
run_sbox "$EVIL_WT_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "F-01: sbox ensure succeeds inside repo with core.worktree"
EVIL_CLONE_LINE="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 || true)"
assert_not_contains "$EVIL_CLONE_LINE" "victim-secrets" "F-01: sbox ignores malicious core.worktree and never mounts victim dir"
assert_contains "$EVIL_CLONE_LINE" "evil-worktree-repo:w" "F-01: sbox mounts the actual repository directory"
run_sbox "$EVIL_WT_REPO" --vm-dev destroy

# F-09 regression: non-TTY sbox login fails fast WITHOUT unsealing sbox-base
run_sbox "$NORMAL_REPO" login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && [[ -f "$SBOX_STATE/sbox-base.seal" ]]; then
  pass "F-09: non-TTY sbox login fails fast without removing sbox-base.seal"
else
  fail "F-09: non-TTY sbox login failed unexpectedly or deleted sbox-base.seal (rc=$SBOX_LAST_RC)"
fi

# P2: configure_base_port_forwards & interactive login mode selection
: > "$MOCK_LIMA_LOG"
LOGIN_PTY_RC=0
python3 - "$SBOX_BIN" "$NORMAL_REPO" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_LIMA_LOG" "$MOCK_SSH_LOG" "$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" <<'PY' || LOGIN_PTY_RC=$?
import fcntl, os, pty, select, subprocess, sys, termios, time

sbox_bin, cwd, home, state, lima, lima_log, ssh_log, path = sys.argv[1:]
master, slave = pty.openpty()

def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

env = {
    "HOME": home,
    "AGENT_SANDBOX_STATE_ROOT": state,
    "LIMA_HOME": lima,
    "MOCK_LIMA_LOG": lima_log,
    "MOCK_SSH_LOG": ssh_log,
    "PATH": path,
    "TERM": "xterm-256color",
}
p = subprocess.Popen(
    [sbox_bin, "login"],
    cwd=cwd,
    stdin=slave,
    stdout=slave,
    stderr=slave,
    preexec_fn=preexec,
    close_fds=True,
    env=env,
)
os.close(slave)

buf = bytearray()
def wait_for(needle: bytes, timeout: float = 5.0) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.1)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
            if needle in buf:
                return True
        if p.poll() is not None:
            break
    return needle in buf

assert wait_for(b"Sign-in method for 'claude'"), f"Missing claude login prompt: {buf!r}"
os.write(master, b"\n")  # default 1 -> claudeai
assert wait_for(b"Sign-in method for 'codex'"), f"Missing codex login prompt: {buf!r}"
os.write(master, b"2\n")  # 2 -> device auth

while True:
    r, _, _ = select.select([master], [], [], 2.0)
    if not r:
        if p.poll() is not None:
            break
        continue
    try:
        chunk = os.read(master, 4096)
    except OSError:
        chunk = b""
    if not chunk:
        break
    buf.extend(chunk)
os.close(master)
sys.exit(p.wait(timeout=5))
PY
assert_eq "0" "$LOGIN_PTY_RC" "P2: interactive sbox login exits 0 with mocked limactl"
EDIT_LOGIN_LINE="$(grep '^EDIT:' "$MOCK_LIMA_LOG" | sed -n '1p' || true)"
EDIT_LOCKED_LINE="$(grep '^EDIT:' "$MOCK_LIMA_LOG" | tail -n 1 || true)"
assert_contains "$EDIT_LOGIN_LINE" "1455" "P2: sbox login unlocks OAuth port 1455 via limactl edit --set"
assert_contains "$EDIT_LOGIN_LINE" "32768" "P2: sbox login unlocks OAuth port range 32768..60999 via limactl edit --set"
assert_contains "$EDIT_LOCKED_LINE" "ignore" "P2: sbox login restores locked portForwards (ignore: true) via limactl edit --set"
assert_not_contains "$EDIT_LOCKED_LINE" "hostPort" "P2: sbox login locked portForwards contains zero hostPort entries"
LOGIN_SHELL_LOG="$(cat "$MOCK_LIMA_LOG")"
assert_contains "$LOGIN_SHELL_LOG" "claude auth login --claudeai" "sbox login ran default claudeai command"
assert_contains "$LOGIN_SHELL_LOG" "codex login --device-auth" "sbox login ran chosen codex device-auth command"
assert_contains "$LOGIN_SHELL_LOG" "agy login --no-browser" "sbox login ran agy --no-browser command"
if [[ -f "$SBOX_STATE/sbox-base.seal" ]]; then
  pass "P2: sbox login re-seals sbox-base.seal after restoring locked portForwards"
else
  fail "P2: sbox login did not re-seal sbox-base.seal"
fi

# sbox login --auth flags, positional single-agent filter, and invalid flag validation
run_sbox "$NORMAL_REPO" login --auth claude=bogus
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown sign-in mode" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown --auth mode"
else
  fail "sbox login should reject unknown --auth mode (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

run_sbox "$NORMAL_REPO" login --auth nope=google
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown agent" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown --auth agent"
else
  fail "sbox login should reject unknown --auth agent (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

run_sbox "$NORMAL_REPO" login bogus-agent
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown agent" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown positional agent"
else
  fail "sbox login should reject unknown positional agent (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

: > "$MOCK_LIMA_LOG"
LOGIN_FILTER_RC=0
python3 - "$SBOX_BIN" "$NORMAL_REPO" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_LIMA_LOG" "$MOCK_SSH_LOG" "$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" <<'PY' || LOGIN_FILTER_RC=$?
import fcntl, os, pty, select, subprocess, sys, termios
sbox_bin, cwd, home, state, lima, lima_log, ssh_log, path = sys.argv[1:]
master, slave = pty.openpty()
def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "MOCK_LIMA_LOG": lima_log, "MOCK_SSH_LOG": ssh_log, "PATH": path, "TERM": "xterm-256color"}
p = subprocess.Popen([sbox_bin, "login", "claude", "--auth", "claude=console"], cwd=cwd, stdin=slave, stdout=slave, stderr=slave, preexec_fn=preexec, close_fds=True, env=env)
os.close(slave)
while True:
    r, _, _ = select.select([master], [], [], 2.0)
    if not r:
        if p.poll() is not None:
            break
        continue
    try:
        if not os.read(master, 4096):
            break
    except OSError:
        break
os.close(master)
sys.exit(p.wait(timeout=5))
PY
assert_eq "0" "$LOGIN_FILTER_RC" "sbox login claude --auth claude=console exits 0 without interactive prompts"
LOGIN_FILTER_LOG="$(cat "$MOCK_LIMA_LOG")"
assert_contains "$LOGIN_FILTER_LOG" "claude auth login --console" "sbox login claude --auth claude=console runs console login"
assert_not_contains "$LOGIN_FILTER_LOG" "codex login" "sbox login claude skips codex"
assert_not_contains "$LOGIN_FILTER_LOG" "agy login" "sbox login claude skips agy"

# sbox update --login fails fast in non-TTY before creating sbox-base-new
: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" update --login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && ! grep -Fq "CREATE:" "$MOCK_LIMA_LOG"; then
  pass "sbox update --login fails fast in non-TTY before creating sbox-base-new"
else
  fail "sbox update --login should fail fast in non-TTY without creating sbox-base-new"
fi

# sbox update with NO existing auth skips sbox-base-next double-clone
: > "$MOCK_LIMA_LOG"
rm -f "$SBOX_LIMA/sbox-base/auth_payload"
run_sbox "$NORMAL_REPO" update --no-login
assert_eq "0" "$SBOX_LAST_RC" "sbox update --no-login succeeds with empty auth"
assert_not_contains "$(grep '^CLONE:' "$MOCK_LIMA_LOG" || true)" "sbox-base-next" "sbox update skips sbox-base-next clone when no auth to carry"
assert_eq "Stopped" "$(cat "$SBOX_LIMA/sbox-base/status")" "sbox-base is Stopped after update with empty auth"

# sbox update WITH existing auth carries payload to sbox-base while keeping sbox-base-clean zero-credential
printf 'MOCK-AUTH-TAR-BYTES' > "$SBOX_LIMA/sbox-base/auth_payload"
: > "$MOCK_LIMA_LOG"
MOCK_LIMA_SIGNED_IN_JSON='["claude","codex"]' run_sbox "$NORMAL_REPO" update --no-login
assert_eq "0" "$SBOX_LAST_RC" "sbox update --no-login succeeds with auth carry-over"
assert_eq "MOCK-AUTH-TAR-BYTES" "$(cat "$SBOX_LIMA/sbox-base/auth_payload" 2>/dev/null || true)" "sbox update preserved auth payload in rebuilt sbox-base"
if [[ ! -e "$SBOX_LIMA/sbox-base-clean/auth_payload" ]]; then
  pass "sbox-base-clean never receives auth payload during sbox update"
else
  fail "sbox-base-clean unexpectedly received auth payload!"
fi
assert_eq "Stopped" "$(cat "$SBOX_LIMA/sbox-base/status")" "sbox-base is Stopped after auth carry-over"

# sbox update rollback on auth export failure: leaves sbox-base Stopped + original seal + no Python traceback
echo "export-fail-sentinel" > "$SBOX_LIMA/sbox-base/sentinel.txt"
SEAL_BEFORE_EXPORT_FAIL="$(cat "$SBOX_STATE/sbox-base.seal")"
MOCK_LIMA_FAIL_AUTH_EXPORT=1 run_sbox "$NORMAL_REPO" update --no-login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && \
   [[ "$(cat "$SBOX_LIMA/sbox-base/status")" == "Stopped" ]] && \
   [[ -f "$SBOX_LIMA/sbox-base/sentinel.txt" ]] && \
   [[ "$(cat "$SBOX_STATE/sbox-base.seal")" == "$SEAL_BEFORE_EXPORT_FAIL" ]] && \
   ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "sbox update auth export failure aborts cleanly (no traceback), stops sbox-base, and preserves seal"
else
  fail "sbox update auth export failure left bad state or traceback (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

# sbox update rollback on auth import failure: cleans sbox-base-next, leaves sbox-base Stopped + original seal + no traceback
MOCK_LIMA_FAIL_AUTH_IMPORT=1 run_sbox "$NORMAL_REPO" update --no-login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && \
   [[ ! -d "$SBOX_LIMA/sbox-base-next" ]] && \
   [[ "$(cat "$SBOX_LIMA/sbox-base/status")" == "Stopped" ]] && \
   [[ -f "$SBOX_LIMA/sbox-base/sentinel.txt" ]] && \
   [[ "$(cat "$SBOX_STATE/sbox-base.seal")" == "$SEAL_BEFORE_EXPORT_FAIL" ]] && \
   ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "sbox update auth import failure cleans sbox-base-next, preserves sbox-base/seal, and exits without traceback"
else
  fail "sbox update auth import failure left bad state or traceback (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

# StepFailedError on existing stopped project VM boot / stop exits cleanly via ERROR: without Python traceback
run_sbox "$NORMAL_REPO" ensure
run_sbox "$NORMAL_REPO" --vm-dev stop
assert_eq "0" "$SBOX_LAST_RC" "sbox --vm-dev stop succeeds before failure test"
NORM_VM_ID="$(python3 -c 'import hashlib, os, sys; p=os.path.realpath(sys.argv[1]); print("sbox-my-app-" + hashlib.sha256(p.encode()).hexdigest()[:8])' "$NORMAL_REPO")"
MOCK_LIMA_FAIL_START_INST="$NORM_VM_ID" run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "ERROR:" <<< "$SBOX_LAST_ERR" && ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "Failed boot of existing stopped project VM exits via ERROR: without Python traceback"
else
  fail "Failed boot of existing stopped project VM leaked traceback or exited 0 (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi
run_sbox "$NORMAL_REPO" ensure

MOCK_LIMA_FAIL_STOP_INST="$NORM_VM_ID" run_sbox "$NORMAL_REPO" --vm-dev stop
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "ERROR:" <<< "$SBOX_LAST_ERR" && ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "Failed sbox stop exits via ERROR: without Python traceback"
else
  fail "Failed sbox stop leaked traceback or exited 0 (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

# H4: sbox destroy --name refuses to delete untracked non-sbox Lima VM
mkdir -p "$SBOX_LIMA/default"
echo "Stopped" > "$SBOX_LIMA/default/status"
run_sbox "$NORMAL_REPO" destroy --name default
if [[ "$SBOX_LAST_RC" -ne 0 ]] && [[ -d "$SBOX_LIMA/default" ]]; then
  pass "H4: sbox destroy --name refuses to delete untracked non-sbox Lima VM 'default'"
else
  fail "H4: sbox destroy --name deleted or accepted untracked non-sbox VM 'default'"
fi
rm -rf "$SBOX_LIMA/default"

# P2: sbox update rollback test (limactl start sbox-base-new fails mid-flight -> cleans sbox-base-new, keeps sbox-base + seal intact)
echo "base-intact" > "$SBOX_LIMA/sbox-base/sentinel.txt"
SEAL_BEFORE_UPDATE="$(cat "$SBOX_STATE/sbox-base.seal")"
MOCK_LIMA_FAIL_START_INST="sbox-base-new" run_sbox "$NORMAL_REPO" update --no-login
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "P2: sbox update exits non-zero when limactl start sbox-base-new fails"
else
  fail "P2: sbox update should exit non-zero on start failure"
fi
if [[ ! -d "$SBOX_LIMA/sbox-base-new" ]] && \
   [[ -f "$SBOX_LIMA/sbox-base/sentinel.txt" ]] && \
   [[ -f "$SBOX_STATE/sbox-base.seal" ]] && \
   [[ "$(cat "$SBOX_STATE/sbox-base.seal")" == "$SEAL_BEFORE_UPDATE" ]]; then
  pass "P2: sbox update rollback removes sbox-base-new and preserves pre-existing sbox-base + sbox-base.seal"
else
  fail "P2: sbox update rollback failed to clean sbox-base-new or clobbered sbox-base/seal"
fi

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

# 3. H3 & H4: Safe sbox uninstall (non-TTY fail-closed, marker check BEFORE deletes, deletes ONLY tracked sbox VMs)
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" "$SBOX_BIN" uninstall < /dev/null >/dev/null 2>&1 && \
   [[ -x "$INST_HOME/.local/bin/sbox" ]] && [[ -d "$INST_STATE" ]]; then
  pass "F-06: sbox uninstall refuses non-interactive deletion without -y/--yes"
else
  fail "F-06: sbox uninstall should fail closed in non-TTY without -y/--yes"
fi

UNMARKED_STATE="$TMP_ROOT/unmarked-state"
mkdir -p "$UNMARKED_STATE"
echo "precious" > "$UNMARKED_STATE/keep.txt"
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$UNMARKED_STATE" "$SBOX_BIN" uninstall -y < /dev/null >/dev/null 2>&1 && \
   [[ -f "$UNMARKED_STATE/keep.txt" ]] && [[ -x "$INST_HOME/.local/bin/sbox" ]]; then
  pass "H3/F-06: sbox uninstall refuses unmarked STATE_ROOT BEFORE deleting ~/.local/bin/sbox"
else
  fail "H3/F-06: sbox uninstall deleted sbox or accepted unmarked STATE_ROOT"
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
PORTABLE_OUT="$TMP_ROOT/portable-sbox-bootstrap.py"
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" \
  "$SBOX_BIN" export-script --out "$PORTABLE_OUT" >/dev/null

if [[ -x "$PORTABLE_OUT" ]] && python3 -m py_compile "$PORTABLE_OUT"; then
  pass "sbox export-script generates executable Python-valid portable script"
else
  fail "sbox export-script output invalid or non-executable"
fi

if ! grep -Fq "$TMP_ROOT" "$PORTABLE_OUT" && ! grep -Fq "$REPO_ROOT" "$PORTABLE_OUT"; then
  pass "sbox export-script contains zero hardcoded host/workspace paths"
else
  fail "sbox export-script leaked hardcoded host/workspace path"
fi

mkdir -p "$INST_HOME/Library"
if ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace / >/dev/null 2>&1 && \
   ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace "$INST_HOME" >/dev/null 2>&1 && \
   ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace /private >/dev/null 2>&1 && \
   ! env HOME="$INST_HOME" "$PORTABLE_OUT" --workspace "$INST_HOME/Library" >/dev/null 2>&1; then
  pass "Exported portable script enforces runtime denylist on /, HOME, /private, and ~/Library"
else
  fail "Exported portable script failed runtime denylist check"
fi

# Verify determinism across PYTHONHASHSEED values and full runtime execution with mocked limactl
PORTABLE_SEED1="$TMP_ROOT/portable-seed1.py"
PORTABLE_SEED2="$TMP_ROOT/portable-seed2.py"
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" PYTHONHASHSEED=1 \
  "$SBOX_BIN" export-script --out "$PORTABLE_SEED1" >/dev/null
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" PYTHONHASHSEED=42 \
  "$SBOX_BIN" export-script --out "$PORTABLE_SEED2" >/dev/null
if cmp -s "$PORTABLE_SEED1" "$PORTABLE_SEED2"; then
  pass "Exported portable script is byte-identical across PYTHONHASHSEED values"
else
  fail "Exported portable script varied across PYTHONHASHSEED values"
fi

PORTABLE_LIMA="$TMP_ROOT/portable-lima"
PORTABLE_STATE="$TMP_ROOT/portable-state"
PORTABLE_WS="$TMP_ROOT/portable-ws"
mkdir -p "$PORTABLE_LIMA" "$PORTABLE_WS"
if env -i HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$PORTABLE_STATE" LIMA_HOME="$PORTABLE_LIMA" \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$PORTABLE_OUT" --workspace "$PORTABLE_WS" --strict >/dev/null 2>&1 && \
   [[ -n "$(find "$PORTABLE_STATE/instances" -name 'sbox-portable-ws-*-s.meta' 2>/dev/null)" ]]; then
  pass "Exported portable script executes full --strict lifecycle with injected shared helpers"
else
  fail "Exported portable script failed runtime execution with mocked limactl"
fi

PORTABLE_FAIL_ERR="$TMP_ROOT/portable-fail.err"
if ! env -i HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$PORTABLE_STATE" LIMA_HOME="$PORTABLE_LIMA" \
       MOCK_LIMA_LOG="$MOCK_LIMA_LOG" MOCK_LIMA_FAIL_START_INST="portable-fail-vm" \
       PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
       "$PORTABLE_OUT" --workspace "$PORTABLE_WS" --name portable-fail-vm >/dev/null 2>"$PORTABLE_FAIL_ERR" && \
   grep -Fq "ERROR:" "$PORTABLE_FAIL_ERR" && ! grep -Fq "Traceback" "$PORTABLE_FAIL_ERR"; then
  pass "Exported portable script exits cleanly via ERROR: without traceback on limactl failure"
else
  fail "Exported portable script leaked traceback or exited 0 on limactl failure"
fi

# 5. Scoped enabled-agents & P2 RC-block live loading test (without manually sourcing shell-hook.sh)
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
        printf "claude=%s codex=%s agy=%s\n" \
          "$(type claude 2>/dev/null | grep -qi function && echo fn || echo no)" \
          "$(type codex 2>/dev/null | grep -qi function && echo fn || echo no)" \
          "$(type agy 2>/dev/null | grep -qi function && echo fn || echo no)"
      ' 2>/dev/null || true
  )"
  assert_contains "$SCOPED_CHECK" "claude=fn codex=no agy=no" "P2: $sh_bin -ic auto-loads shell-hook via RC block and wraps only enabled agent (claude)"
done

# 6. F-10 shell-hook regression tests: enabled-agents without trailing newline, Bash failglob, sensitive path in non-TTY
NONL_STATE="$TMP_ROOT/nonl-state"
mkdir -p "$NONL_STATE"
printf 'claude' > "$NONL_STATE/enabled-agents"
chmod 0600 "$NONL_STATE/enabled-agents"
NONL_CHECK="$(
  env -i HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$NONL_STATE" PATH="/usr/bin:/bin" \
    bash -ic '
      . "'"$SKILL_DIR"'/scripts/shell-hook.sh"
      printf "claude=%s codex=%s\n" \
        "$(type claude 2>/dev/null | grep -qi function && echo fn || echo no)" \
        "$(type codex 2>/dev/null | grep -qi function && echo fn || echo no)"
    ' 2>/dev/null || true
)"
assert_contains "$NONL_CHECK" "claude=fn codex=no" "F-10: shell-hook honors enabled-agents without trailing newline"

EMPTY_FG_DIR="$TMP_ROOT/empty-failglob"
mkdir -p "$EMPTY_FG_DIR"
FG_OUT="$(
  env -i HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" PATH="/usr/bin:/bin" \
    bash -c '
      shopt -s failglob
      . "'"$SKILL_DIR"'/scripts/shell-hook.sh"
      echo FG_OK
    ' 2>/dev/null || true
)"
assert_contains "$FG_OUT" "FG_OK" "F-10: shell-hook handles Bash failglob cleanly on empty state/dir"

SENS_AWS_DIR="$SCOPED_HOME/.aws"
mkdir -p "$SENS_AWS_DIR"
printf 'host\t%s\n' "$(realpath "$SENS_AWS_DIR")" > "$SCOPED_STATE/dir-prefs"
chmod 0600 "$SCOPED_STATE/dir-prefs"
SENS_RC=0
env -i HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" PATH="/usr/bin:/bin" \
  bash -ic 'cd "'"$SENS_AWS_DIR"'" && . "'"$SKILL_DIR"'/scripts/shell-hook.sh" && claude' </dev/null >/dev/null 2>&1 || SENS_RC=$?
assert_eq "126" "$SENS_RC" "F-10: shell-hook blocks ~/.aws in non-TTY even with saved host dir-prefs (exit 126)"

# 7. Homebrew layout tests (libexec + write_env_script wrapper, HOMEBREW_PREFIX hook resolution, uninstall reminder)
HB_ROOT="$TMP_ROOT/homebrew-sim"
HB_CELLAR="$HB_ROOT/Cellar/sbox/0.2.0"
HB_HOME="$TMP_ROOT/hb-home"
HB_STATE="$TMP_ROOT/hb-state"
mkdir -p "$HB_CELLAR/libexec" "$HB_CELLAR/bin" "$HB_CELLAR/share/sbox/assets" "$HB_CELLAR/share/sbox/references" "$HB_CELLAR/share/sbox/scripts" "$HB_ROOT/opt" "$HB_ROOT/bin" "$HB_HOME"
cp "$SBOX_BIN" "$HB_CELLAR/libexec/sbox"
chmod 0755 "$HB_CELLAR/libexec/sbox"
cp "$SKILL_DIR/assets/lima-dev.yaml" "$HB_CELLAR/share/sbox/assets/lima-dev.yaml"
cp "$SKILL_DIR/references/escalation-contract.md" "$HB_CELLAR/share/sbox/references/escalation-contract.md"
cp "$SKILL_DIR/scripts/shell-hook.sh" "$HB_CELLAR/share/sbox/scripts/shell-hook.sh"
ln -s "$HB_CELLAR" "$HB_ROOT/opt/sbox"
cat <<EOF > "$HB_CELLAR/bin/sbox"
#!/bin/bash
AGENT_SANDBOX_SKILL_DIR="$HB_ROOT/opt/sbox/share/sbox" SBOX_MANAGED_BY="homebrew" exec "$HB_CELLAR/libexec/sbox" "\$@"
EOF
chmod 0755 "$HB_CELLAR/bin/sbox"
ln -s "$HB_CELLAR/bin/sbox" "$HB_ROOT/bin/sbox"

HB_EXPORT_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" export-script --print-script 2>/dev/null || true)"
assert_contains "$HB_EXPORT_OUT" "MIN_LIMA_VERSION" "Homebrew write_env_script layout resolves opt_pkgshare assets"

HB_INST_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" install --agents claude --no-shell-hook </dev/null 2>&1 || true)"
if [[ ! -e "$HB_HOME/.local/bin/sbox" ]] && [[ -f "$HB_STATE/enabled-agents" ]] && [[ -f "$HB_STATE/.agent-sandbox-state-marker" ]]; then
  pass "Homebrew sbox install skips ~/.local/bin/sbox copy while configuring state and enabled-agents"
else
  fail "Homebrew sbox install created ~/.local/bin/sbox or missed state files: $HB_INST_OUT"
fi
assert_contains "$HB_INST_OUT" "Homebrew-managed" "Homebrew sbox install reports Homebrew-managed detection"

# Verify shell-hook.sh resolves sbox via custom HOMEBREW_PREFIX when ~/.local/bin/sbox is absent
HB_HOOK_PREFIX="$TMP_ROOT/hb-custom-prefix"
mkdir -p "$HB_HOOK_PREFIX/bin" "$HB_HOME/proj-hb"
git -C "$HB_HOME/proj-hb" init -q
printf 'vm-dev\t%s\n' "$(realpath "$HB_HOME/proj-hb")" > "$HB_STATE/dir-prefs"
chmod 0600 "$HB_STATE/dir-prefs"
cat <<'EOF' > "$HB_HOOK_PREFIX/bin/sbox"
#!/usr/bin/env bash
if [[ "${1:-}" == "_gate" ]]; then
  exit 20
fi
printf 'HB_PREFIX_SBOX:%s\n' "$*"
EOF
chmod 0755 "$HB_HOOK_PREFIX/bin/sbox"
HB_HOOK_OUT="$(
  cd "$HB_HOME/proj-hb" && \
  env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" HOMEBREW_PREFIX="$HB_HOOK_PREFIX" PATH="/usr/bin:/bin" \
    bash -ic '. "'"$SKILL_DIR"'/scripts/shell-hook.sh" && claude --ping' </dev/null 2>/dev/null || true
)"
assert_eq "HB_PREFIX_SBOX:claude --ping" "$HB_HOOK_OUT" "shell-hook.sh resolves sbox via HOMEBREW_PREFIX when ~/.local/bin/sbox is absent"

HB_UNINST_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" uninstall -y </dev/null 2>&1 || true)"
if [[ ! -e "$HB_STATE" ]] && grep -Fq "brew uninstall sbox" <<< "$HB_UNINST_OUT"; then
  pass "Homebrew sbox uninstall cleans state and prints brew uninstall sbox reminder"
else
  fail "Homebrew sbox uninstall did not clean state or print brew reminder: $HB_UNINST_OUT"
fi

# 8. sbox setup (non-TTY fail-closed, non-interactive flags, interactive PTY multiselect + cancel)
SETUP_HOME="$TMP_ROOT/setup-home"
SETUP_STATE="$TMP_ROOT/setup-state"
SETUP_LIMA="$TMP_ROOT/setup-lima"
mkdir -p "$SETUP_HOME" "$SETUP_LIMA"

if ! env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$SBOX_BIN" setup </dev/null >/dev/null 2>&1; then
  pass "sbox setup fails fast in non-TTY mode when interactive prompts are required"
else
  fail "sbox setup should fail in non-TTY mode without --agents/--no-shell-hook/--no-login"
fi

: > "$MOCK_LIMA_LOG"
if env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$SBOX_BIN" setup --agents claude --no-shell-hook --no-login </dev/null >/dev/null 2>&1 && \
   [[ "$(cat "$SETUP_STATE/enabled-agents")" == "claude" ]] && \
   [[ -f "$SETUP_STATE/sbox-base.seal" ]] && [[ -f "$SETUP_STATE/sbox-base-clean.seal" ]] && \
   [[ ! -e "$SETUP_HOME/.zshrc" ]]; then
  pass "sbox setup --agents claude --no-shell-hook --no-login runs install + update cleanly"
else
  fail "sbox setup non-interactive run failed or left incomplete state"
fi

# Interactive PTY multiselect: Down (codex), Space (uncheck codex), Enter (confirm claude,agy), then 'n\n' (skip shell hook)
SETUP_PTY_HOME="$TMP_ROOT/setup-pty-home"
SETUP_PTY_STATE="$TMP_ROOT/setup-pty-state"
SETUP_PTY_LIMA="$TMP_ROOT/setup-pty-lima"
mkdir -p "$SETUP_PTY_HOME" "$SETUP_PTY_LIMA"
SETUP_PTY_RC=0
python3 - "$SBOX_BIN" "$SETUP_PTY_HOME" "$SETUP_PTY_STATE" "$SETUP_PTY_LIMA" "$MOCK_BIN" "$MOCK_LIMA_LOG" <<'PY' || SETUP_PTY_RC=$?
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

sbox_bin, home, state, lima_home, mock_bin, lima_log = sys.argv[1:7]
master, slave = pty.openpty()
# Explicitly set 80x24 PTY size so header lines must fit without wrapping
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
env = {
    "HOME": home,
    "AGENT_SANDBOX_STATE_ROOT": state,
    "LIMA_HOME": lima_home,
    "MOCK_LIMA_LOG": lima_log,
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--no-login"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True, env=env,
)
os.close(slave)

buf = bytearray()
def wait_for(needle: bytes, timeout: float = 5.0) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.1)
        if r:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
            if needle in buf:
                return True
        if p.poll() is not None:
            break
    return needle in buf

assert wait_for(b"Select coding agents"), f"Missing multiselect prompt: {buf!r}"
os.write(master, b"\x1b[B \r")  # Down -> Space (toggle codex off) -> Enter
assert wait_for(b"Enable interactive sandbox prompt"), f"Missing shell-hook prompt: {buf!r}"
assert b"\x1b[6A\r" in buf, f"Expected 6-row cursor-up redraw on 80-col PTY, got: {buf!r}"
os.write(master, b"n\n")

while True:
    r, _, _ = select.select([master], [], [], 0.5)
    if not r:
        if p.poll() is not None:
            break
        continue
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf.extend(chunk)
os.close(master)
rc = p.wait(timeout=10)
sys.exit(rc)
PY
assert_eq "0" "$SETUP_PTY_RC" "sbox setup interactive PTY multiselect exits 0"
assert_eq "claude,agy" "$(cat "$SETUP_PTY_STATE/enabled-agents" 2>/dev/null || true)" "sbox setup interactive multiselect saved toggled agents (claude,agy)"
if [[ -f "$SETUP_PTY_STATE/sbox-base.seal" ]] && [[ -f "$SETUP_PTY_STATE/sbox-base-clean.seal" ]] && [[ ! -e "$SETUP_PTY_HOME/.zshrc" ]]; then
  pass "sbox setup interactive PTY completed install + update and respected shell-hook=n"
else
  fail "sbox setup interactive PTY did not complete seals or unexpectedly edited .zshrc"
fi

# sbox setup skips login step completely when all enabled agents' sign-ins were carried over
printf 'CARRIED-AUTH' > "$SETUP_PTY_LIMA/sbox-base/auth_payload"
: > "$MOCK_LIMA_LOG"
SETUP_SKIP_RC=0
python3 - "$SBOX_BIN" "$SETUP_PTY_HOME" "$SETUP_PTY_STATE" "$SETUP_PTY_LIMA" "$MOCK_BIN" "$MOCK_LIMA_LOG" <<'PY' || SETUP_SKIP_RC=$?
import os, pty, select, subprocess, sys
sbox_bin, home, state, lima_home, mock_bin, lima_log = sys.argv[1:7]
master, slave = pty.openpty()
env = {
    "HOME": home,
    "AGENT_SANDBOX_STATE_ROOT": state,
    "LIMA_HOME": lima_home,
    "MOCK_LIMA_LOG": lima_log,
    "MOCK_LIMA_SIGNED_IN_JSON": '["claude","agy"]',
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--agents", "claude,agy", "--no-shell-hook"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True, env=env,
)
os.close(slave)
while True:
    r, _, _ = select.select([master], [], [], 2.0)
    if not r:
        if p.poll() is not None:
            break
        continue
    try:
        if not os.read(master, 4096):
            break
    except OSError:
        break
os.close(master)
sys.exit(p.wait(timeout=10))
PY
assert_eq "0" "$SETUP_SKIP_RC" "sbox setup skips login when all enabled agents were carried over"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "EDIT:" "sbox setup did not boot/unlock sbox-base for login when all sign-ins carried over"

# Interactive PTY cancel (Ctrl-C) exits 130 without writing state
SETUP_CANCEL_HOME="$TMP_ROOT/setup-cancel-home"
SETUP_CANCEL_STATE="$TMP_ROOT/setup-cancel-state"
mkdir -p "$SETUP_CANCEL_HOME"
SETUP_CANCEL_RC=0
python3 - "$SBOX_BIN" "$SETUP_CANCEL_HOME" "$SETUP_CANCEL_STATE" "$SETUP_PTY_LIMA" "$MOCK_BIN" "$MOCK_LIMA_LOG" <<'PY' || SETUP_CANCEL_RC=$?
import os, pty, select, subprocess, sys, time

sbox_bin, home, state, lima_home, mock_bin, lima_log = sys.argv[1:7]
master, slave = pty.openpty()
env = {
    "HOME": home,
    "AGENT_SANDBOX_STATE_ROOT": state,
    "LIMA_HOME": lima_home,
    "MOCK_LIMA_LOG": lima_log,
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--no-login"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True, env=env,
)
os.close(slave)
buf = bytearray()
end = time.time() + 5.0
while time.time() < end:
    r, _, _ = select.select([master], [], [], 0.1)
    if r:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf.extend(chunk)
        if b"Select coding agents" in buf:
            break
os.write(master, b"\x03")
while p.poll() is None:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            if not os.read(master, 4096):
                break
        except OSError:
            break
os.close(master)
sys.exit(p.wait(timeout=5))
PY
assert_eq "130" "$SETUP_CANCEL_RC" "sbox setup interactive PTY Ctrl-C exits 130"
if [[ ! -e "$SETUP_CANCEL_STATE" ]]; then
  pass "sbox setup cancelled via Ctrl-C leaves zero state behind"
else
  fail "sbox setup cancelled via Ctrl-C unexpectedly created state dir"
fi

# 9. U-03: Auth sync (eager for running, lazy for stopped), non-destructive sbox update + sbox refresh, U-02 Rosetta, U-07 worktrees
REFRESH_REPO="$SBOX_WS/refresh-repo"
REFRESH_STOPPED="$SBOX_WS/refresh-stopped"
mkdir -p "$REFRESH_REPO" "$REFRESH_STOPPED"
git -C "$REFRESH_REPO" init -q
git -C "$REFRESH_STOPPED" init -q
python3 - "$SBOX_STATE/sbox-base.seal" "$SBOX_STATE/sbox-base-clean.seal" <<'PY'
import json, sys
for p, inst in [(sys.argv[1], "sbox-base"), (sys.argv[2], "sbox-base-clean")]:
    with open(p, "w", encoding="utf-8") as f:
        json.dump({
            "version": 2, "instance": inst, "agents": ["claude"],
            "image_id": "img-v1", "auth_id": "auth-v1" if inst == "sbox-base" else "",
            "sealed_at": "2026-12-12T00:00:01Z",
        }, f)
PY

: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "Initial vm-dev clone succeeds with image_id/auth_id"
run_sbox "$REFRESH_REPO" --strict ensure
assert_eq "0" "$SBOX_LAST_RC" "Initial --strict clone succeeds with image_id"
run_sbox "$REFRESH_STOPPED" ensure
assert_eq "0" "$SBOX_LAST_RC" "Second vm-dev clone succeeds"
run_sbox "$REFRESH_STOPPED" --vm-dev stop
assert_eq "0" "$SBOX_LAST_RC" "Second vm-dev VM stopped cleanly"

REFRESH_RUN_VM="$(python3 -c 'import hashlib, os, sys; p=os.path.realpath(sys.argv[1]); print("sbox-refresh-repo-" + hashlib.sha256(p.encode()).hexdigest()[:8])' "$REFRESH_REPO")"
REFRESH_STRICT_VM="${REFRESH_RUN_VM}-s"
REFRESH_STOP_VM="$(python3 -c 'import hashlib, os, sys; p=os.path.realpath(sys.argv[1]); print("sbox-refresh-stoppe-" + hashlib.sha256(p.encode()).hexdigest()[:8])' "$REFRESH_STOPPED")"

# U-03a: sbox login eagerly syncs auth into Running vm-dev VM, leaves Stopped vm-dev VM stopped, never touches --strict or deletes VMs
printf 'NEW-OAUTH-TOKEN-V2' > "$SBOX_LIMA/sbox-base/auth_payload"
rm -f "$SBOX_LIMA/$REFRESH_RUN_VM/auth_payload" "$SBOX_LIMA/$REFRESH_STOP_VM/auth_payload" "$SBOX_LIMA/$REFRESH_STRICT_VM/auth_payload"
: > "$MOCK_LIMA_LOG"
LOGIN_SYNC_RC=0
python3 - "$SBOX_BIN" "$REFRESH_REPO" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_LIMA_LOG" "$MOCK_SSH_LOG" "$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" <<'PY' || LOGIN_SYNC_RC=$?
import fcntl, os, pty, select, subprocess, sys, termios
sbox_bin, cwd, home, state, lima, lima_log, ssh_log, path = sys.argv[1:]
master, slave = pty.openpty()
def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "MOCK_LIMA_LOG": lima_log, "MOCK_SSH_LOG": ssh_log, "PATH": path, "TERM": "xterm-256color"}
p = subprocess.Popen([sbox_bin, "login", "claude", "--auth", "claude=claudeai"], cwd=cwd, stdin=slave, stdout=slave, stderr=slave, preexec_fn=preexec, close_fds=True, env=env)
os.close(slave)
while True:
    r, _, _ = select.select([master], [], [], 2.0)
    if not r:
        if p.poll() is not None:
            break
        continue
    try:
        if not os.read(master, 4096):
            break
    except OSError:
        break
os.close(master)
sys.exit(p.wait(timeout=5))
PY
assert_eq "0" "$LOGIN_SYNC_RC" "U-03: sbox login exits 0 while syncing running vm-dev VMs"
assert_eq "NEW-OAUTH-TOKEN-V2" "$(cat "$SBOX_LIMA/$REFRESH_RUN_VM/auth_payload" 2>/dev/null || true)" "U-03: sbox login eagerly synced auth into running vm-dev VM"
assert_eq "Stopped" "$(cat "$SBOX_LIMA/$REFRESH_STOP_VM/status")" "U-03: sbox login did not boot stopped vm-dev VM"
if [[ ! -e "$SBOX_LIMA/$REFRESH_STRICT_VM/auth_payload" ]]; then
  pass "U-03: sbox login never writes auth into --strict VM"
else
  fail "U-03: sbox login leaked auth into --strict VM"
fi

# Entering running vm-dev VM after login must NOT destroy or re-clone it
: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: warm vm-dev re-entry after sbox login succeeds"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: sbox login does NOT trigger destroy/re-clone of vm-dev VM"

# Entering previously stopped vm-dev VM lazily syncs auth without destroying it
: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_STOPPED" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: previously stopped vm-dev VM starts and lazily syncs auth"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: lazy auth sync does NOT destroy stopped vm-dev VM"
assert_eq "NEW-OAUTH-TOKEN-V2" "$(cat "$SBOX_LIMA/$REFRESH_STOP_VM/auth_payload" 2>/dev/null || true)" "U-03: lazy auth sync delivered updated auth to previously stopped vm-dev VM"
assert_eq "Stopped" "$(cat "$SBOX_LIMA/sbox-base/status")" "U-03: lazy auth sync left sbox-base Stopped"

# U-03b: Base image update must NOT auto-destroy vm-dev or --strict; shows (stale) in list and notice on entry; explicit sbox refresh rebuilds
python3 - "$SBOX_STATE/sbox-base.seal" "$SBOX_STATE/sbox-base-clean.seal" <<'PY'
import json, sys
for p, inst in [(sys.argv[1], "sbox-base"), (sys.argv[2], "sbox-base-clean")]:
    with open(p, "w", encoding="utf-8") as f:
        json.dump({
            "version": 2, "instance": inst, "agents": ["claude", "codex"],
            "image_id": "img-v2", "auth_id": "auth-v2" if inst == "sbox-base" else "",
            "sealed_at": "2026-12-12T00:05:00Z",
        }, f)
PY

: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: stale vm-dev VM entry succeeds without silent auto-destroy"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: base image update does NOT auto-destroy vm-dev VM"
assert_contains "$SBOX_LAST_ERR" "sbox refresh" "U-03: stale vm-dev entry prints non-destructive sbox refresh notice"

run_sbox "$REFRESH_REPO" list
assert_contains "$SBOX_LAST_OUT" "vm-dev (stale)" "U-03: sbox list marks stale vm-dev VM as (stale)"
assert_contains "$SBOX_LAST_OUT" "strict (stale)" "U-03: sbox list marks stale --strict VM as (stale)"

# Non-TTY sbox refresh without -y fails closed
run_sbox "$REFRESH_REPO" --vm-dev refresh
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "U-03: non-TTY sbox refresh refuses without -y/--yes"
else
  fail "U-03: non-TTY sbox refresh should fail closed without -y/--yes"
fi

# Explicit sbox --vm-dev refresh -y deletes and re-clones from updated sbox-base
: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_REPO" --vm-dev refresh -y
assert_eq "0" "$SBOX_LAST_RC" "U-03: sbox --vm-dev refresh -y succeeds"
assert_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: sbox refresh -y removes stale VM"
assert_contains "$(cat "$MOCK_LIMA_LOG")" "CLONE:--tty=false --mount-only" "U-03: sbox refresh -y re-clones from updated sbox-base"

# --strict remains untouched unless explicitly refreshed
: > "$MOCK_LIMA_LOG"
run_sbox "$REFRESH_REPO" --strict ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: stale --strict VM re-entry succeeds without auto-destroy"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: stale --strict VM is NOT auto-destroyed (protects /workspace-rw)"

# U-02: Rosetta host fallback (SBOX_ROSETTA=0) and verify allowlist for RO /mnt/lima-rosetta
SBOX_ROSETTA=0 run_sbox "$REFRESH_REPO" update --no-login
assert_eq "0" "$SBOX_LAST_RC" "U-02: sbox update succeeds when Rosetta 2 is absent (SBOX_ROSETTA=0)"
assert_contains "$SBOX_LAST_ERR" "Rosetta 2 is not installed" "U-02: sbox update prints Rosetta fallback note when absent"
assert_contains "$(cat "$SBOX_STATE/sbox-base/lima.yaml")" "enabled: false" "U-02: generated lima.yaml disables Rosetta when absent on host"

MOCK_LIMA_ROSETTA_MOUNT=1 run_sbox "$REFRESH_REPO" verify "$REFRESH_RUN_VM" --expected-mounts 1 --expected-mount "$(realpath "$REFRESH_REPO")"
assert_eq "0" "$SBOX_LAST_RC" "U-02: sbox verify accepts read-only /mnt/lima-rosetta alongside 1 workspace mount"

MOCK_LIMA_ROSETTA_MOUNT=rw run_sbox "$REFRESH_REPO" verify "$REFRESH_RUN_VM" --expected-mounts 1 --expected-mount "$(realpath "$REFRESH_REPO")"
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "U-02: sbox verify rejects writable /mnt/lima-rosetta"
else
  fail "U-02: sbox verify should reject writable /mnt/lima-rosetta"
fi

# U-07: Standalone Git worktree detection (and normal submodule inside real repo still works)
WT_DIR="$SBOX_WS/standalone-worktree"
mkdir -p "$WT_DIR"
printf 'gitdir: /tmp/other-repo/.git/worktrees/standalone-worktree\n' > "$WT_DIR/.git"
run_sbox "$WT_DIR" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "worktree" <<< "$SBOX_LAST_ERR"; then
  pass "U-07: sbox detects standalone Git worktree (.git file) and exits with actionable error"
else
  fail "U-07: sbox should reject standalone Git worktree with actionable message (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

SUBMOD_DIR="$REFRESH_REPO/nested-submod"
mkdir -p "$SUBMOD_DIR"
printf 'gitdir: ../.git/modules/nested-submod\n' > "$SUBMOD_DIR/.git"
run_sbox "$SUBMOD_DIR" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-07: submodule inside real parent repo still resolves parent repo cleanly"

run_sbox "$REFRESH_REPO" --vm-dev destroy
run_sbox "$REFRESH_REPO" --strict destroy
run_sbox "$REFRESH_STOPPED" --vm-dev destroy

echo ""
echo "Layer 0 (sbox & shell-hook) Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
