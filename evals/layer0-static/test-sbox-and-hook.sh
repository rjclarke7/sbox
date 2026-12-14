#!/usr/bin/env bash
set -euo pipefail

# Layer 0 Isolated Runtime Evals for shell-hook.sh and sbox CLI (v0.3.0).
# Pure shell/Python, zero LLM calls, Bash 3.2 compatible.
# Host isolation: all tests isolate HOME, AGENT_SANDBOX_STATE_ROOT, LIMA_HOME, and set SBOX_NO_LAUNCHD=1.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SKILL_DIR="$REPO_ROOT/skills/agent-sandbox-bootstrap"
SBOX_BIN="$SKILL_DIR/scripts/sbox"
SHELL_HOOK_SRC="$SKILL_DIR/scripts/shell-hook.sh"

export SBOX_NO_LAUNCHD=1

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-sbox-hook.XXXXXX")"
BRK_STATE=""
BRK_PID=""
ECHO_PID=""

cleanup_all() {
  if [[ -n "$BRK_PID" ]]; then
    kill -TERM "$BRK_PID" 2>/dev/null || true
    wait "$BRK_PID" 2>/dev/null || true
  fi
  if [[ -n "$ECHO_PID" ]]; then
    kill -TERM "$ECHO_PID" 2>/dev/null || true
    wait "$ECHO_PID" 2>/dev/null || true
  fi
  if [[ -n "$BRK_STATE" ]]; then
    rm -rf "$BRK_STATE"
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup_all EXIT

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
# PART 1: Live bash -ic and zsh -ic shell-hook.sh runtime tests (v0.3.0)
# ---------------------------------------------------------------------------
echo "--- Part 1: Shell Hook Runtime (bash -ic & zsh -ic) ---"

HOOK_HOME="$TMP_ROOT/hook-home"
HOOK_STATE="$TMP_ROOT/hook-state"
HOOK_LIMA="$TMP_ROOT/hook-lima"
HOOK_WS="$TMP_ROOT/hook-ws"
mkdir -p "$HOOK_HOME/.local/bin" "$HOOK_HOME/.ssh" "$HOOK_HOME/.aws" "$HOOK_HOME/.antigravity" \
  "$HOOK_HOME/go" "$HOOK_HOME/bin" "$HOOK_HOME/workspaces" "$HOOK_HOME/Desktop" \
  "$HOOK_HOME/sbox-workspace" "$HOOK_STATE" "$HOOK_LIMA" "$HOOK_WS"
chmod 0700 "$HOOK_STATE" "$HOOK_HOME/.ssh"

cp "$SHELL_HOOK_SRC" "$HOOK_STATE/shell-hook.sh"
chmod 0600 "$HOOK_STATE/shell-hook.sh"

# Mock ~/.local/bin/sbox that forwards _gate to real sbox while logging/mocking tool calls
MOCK_SBOX_LOG="$TMP_ROOT/mock-sbox.log"
cat <<'EOF' > "$HOOK_HOME/.local/bin/sbox"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "_gate" ]]; then
  exec "${REAL_SBOX_BIN}" "$@"
fi
printf 'SBOX:%s\n' "$*" >> "${MOCK_SBOX_LOG}"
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
DEFAULT_HOOK_WS="$HOOK_HOME/sbox-workspace"
MOUNTED_APP="$HOOK_WS/mounted-app"
MOUNTED_CHILD="$MOUNTED_APP/nested"
REAL_REPO="$HOOK_WS/real-repo"
LINK_REPO="$HOOK_WS/link-repo"
HIJACK_DIR="$HOOK_WS/hijack-cwd"
UNMOUNTED_REPO="$HOOK_WS/unmounted-repo"
UNMOUNTED_NONGIT="$HOOK_WS/unmounted-nongit"
COLLAPSE_PARENT="$HOOK_WS/collapse-parent"
COLLAPSE_CHILD="$COLLAPSE_PARENT/child-mounted"
WORKTREE_DIR="$HOOK_WS/standalone-wt"

mkdir -p \
  "$MOUNTED_CHILD" "$REAL_REPO" "$HIJACK_DIR" \
  "$UNMOUNTED_REPO" "$UNMOUNTED_NONGIT" \
  "$COLLAPSE_CHILD" "$WORKTREE_DIR"

git -C "$MOUNTED_APP" init -q
git -C "$REAL_REPO" init -q
git -C "$HIJACK_DIR" init -q
git -C "$UNMOUNTED_REPO" init -q
git -C "$COLLAPSE_PARENT" init -q
git -C "$COLLAPSE_CHILD" init -q
ln -s "$REAL_REPO" "$LINK_REPO"
printf 'gitdir: /tmp/other-repo/.git/worktrees/standalone-wt\n' > "$WORKTREE_DIR/.git"

# Fake ./sbox in HIJACK_DIR to verify absolute $HOME/.local/bin/sbox invocation
cat <<'EOF' > "$HIJACK_DIR/sbox"
#!/usr/bin/env bash
echo "FAKE_CWD_SBOX_HIJACKED"
exit 99
EOF
chmod 0755 "$HIJACK_DIR/sbox"

DEFAULT_HOOK_WS_REAL="$(realpath "$DEFAULT_HOOK_WS")"
MOUNTED_APP_REAL="$(realpath "$MOUNTED_APP")"
REAL_REPO_REAL="$(realpath "$REAL_REPO")"
HIJACK_DIR_REAL="$(realpath "$HIJACK_DIR")"
COLLAPSE_CHILD_REAL="$(realpath "$COLLAPSE_CHILD")"

write_hook_config() {
  local enabled_val="$1"
  python3 - "$HOOK_STATE/config.json" "$enabled_val" "$DEFAULT_HOOK_WS_REAL" \
    "$MOUNTED_APP_REAL" "$REAL_REPO_REAL" "$HIJACK_DIR_REAL" "$COLLAPSE_CHILD_REAL" <<'PY'
import json, os, sys
path, enabled_s, dw = sys.argv[1:4]
mounts = [dw] + sys.argv[4:]
cfg = {
    "version": 1,
    "enabled": (enabled_s == "true"),
    "default_workspace": dw,
    "mounts": mounts,
    "broker_port": 22220,
    "idle_timeout_minutes": 45,
    "vm_cpus": 2,
    "vm_memory_gib": 4,
    "vm_disk_gib": 80,
    "ssh_managed": True,
    "menubar_enabled": False,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
os.chmod(path, 0o600)
PY
}

write_hook_config "true"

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
      LIMA_HOME="$HOOK_LIMA" \
      SBOX_NO_LAUNCHD="1" \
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

  # 2. Mounted dir, nested subdir, and symlinked mounted dir -> instant exit 20 pass-through (zero prompt, clean stdout)
  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$MOUNTED_APP" 'out=$(claude -p hi); printf "%s" "$out"'
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY mounted dir exits 0"
  assert_eq "SBOX_OUT:claude:-p hi" "$HOOK_LAST_OUT" "$sh_bin -ic non-TTY mounted stdout has zero banner contamination"

  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$MOUNTED_CHILD" "claude --help"
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic nested child of mounted dir passes through (0)"

  : > "$MOCK_SBOX_LOG"
  run_hook_nontty "$sh_bin" "$LINK_REPO" "claude --help"
  assert_eq "0" "$HOOK_LAST_RC" "$sh_bin -ic symlinked mounted repo resolves real path and exits 0"

  # 3. Non-TTY unmounted dir fails closed with 126
  : > "$MOCK_SBOX_LOG"
  : > "$MOCK_HOST_LOG"
  run_hook_nontty "$sh_bin" "$UNMOUNTED_REPO" "claude -p hi"
  assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY unmounted dir fails closed with 126"
  assert_eq "" "$(cat "$MOCK_HOST_LOG")" "$sh_bin -ic non-TTY unmounted never executes host claude"
  assert_contains "$HOOK_LAST_ERR" "not mounted" "$sh_bin -ic non-TTY unmounted prints clear stderr error"

  # 4. Non-TTY sensitive paths & standalone worktree fail closed with 126
  for sens_dir in \
    "$HOOK_HOME" \
    "$HOOK_HOME/.ssh" \
    "$HOOK_HOME/.aws" \
    "$HOOK_HOME/.antigravity" \
    "$HOOK_HOME/go" \
    "$HOOK_HOME/bin" \
    "$HOOK_HOME/workspaces" \
    "$WORKTREE_DIR"; do
    : > "$MOCK_HOST_LOG"
    run_hook_nontty "$sh_bin" "$sens_dir" "claude -p hi"
    assert_eq "126" "$HOOK_LAST_RC" "$sh_bin -ic non-TTY refuses $(basename "$sens_dir") (126)"
    assert_eq "" "$(cat "$MOCK_HOST_LOG")" "$sh_bin -ic non-TTY $(basename "$sens_dir") never runs host claude"
  done
done

# 5. Fail-closed config.json checks (corrupt, symlinked, non-bool enabled, missing)
cp "$HOOK_STATE/config.json" "$TMP_ROOT/hook-config.bak"

printf '{corrupt json' > "$HOOK_STATE/config.json"
: > "$MOCK_HOST_LOG"
run_hook_nontty bash "$MOUNTED_APP" "claude --version"
assert_eq "126" "$HOOK_LAST_RC" "Corrupt config.json fails closed with 126"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "Corrupt config.json never falls back to host"

printf '{"version":1,"enabled":"false","default_workspace":"%s","mounts":["%s"],"broker_port":22220,"idle_timeout_minutes":45,"vm_cpus":2,"vm_memory_gib":4,"vm_disk_gib":80}\n' \
  "$DEFAULT_HOOK_WS_REAL" "$DEFAULT_HOOK_WS_REAL" > "$HOOK_STATE/config.json"
: > "$MOCK_HOST_LOG"
run_hook_nontty zsh "$MOUNTED_APP" "claude --version"
assert_eq "126" "$HOOK_LAST_RC" "Non-bool enabled='false' in config.json fails closed with 126"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "Non-bool enabled never falls back to host"

printf '{"version":1,"enabled":false,"default_workspace":"%s","mounts":["%s"],"broker_port":22220,"idle_timeout_minutes":45,"vm_cpus":2,"vm_memory_gib":4,"vm_disk_gib":80}\n' \
  "$DEFAULT_HOOK_WS_REAL" "$DEFAULT_HOOK_WS_REAL" > "$TMP_ROOT/symlinked-target.json"
rm -f "$HOOK_STATE/config.json"
ln -s "$TMP_ROOT/symlinked-target.json" "$HOOK_STATE/config.json"
: > "$MOCK_HOST_LOG"
run_hook_nontty bash "$MOUNTED_APP" "claude --version"
assert_eq "126" "$HOOK_LAST_RC" "Symlinked config.json fails closed with 126"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "Symlinked config.json never falls back to host"

rm -f "$HOOK_STATE/config.json"
: > "$MOCK_HOST_LOG"
run_hook_nontty bash "$UNMOUNTED_REPO" "claude --version"
assert_eq "126" "$HOOK_LAST_RC" "Missing config.json defaults to enabled=True (fails closed 126 on unmounted dir)"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "Missing config.json never silently falls back to host"

cp "$TMP_ROOT/hook-config.bak" "$HOOK_STATE/config.json"
chmod 0600 "$HOOK_STATE/config.json"

# 6. Global OFF: disabled sentinel 0ms POSIX sh fast-path + symlink rejection + config.json enabled=false fallback
printf 'disabled\n' > "$HOOK_STATE/disabled"
chmod 0600 "$HOOK_STATE/disabled"
: > "$MOCK_SBOX_LOG"
: > "$MOCK_HOST_LOG"
# Verify POSIX sh fast-path works with zero sbox invocation (even with REAL_SBOX_BIN pointing to /nonexistent)
FAST_OUT="$(
  cd "$UNMOUNTED_REPO"
  env -i HOME="$HOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" REAL_SBOX_BIN="/nonexistent" \
    MOCK_SBOX_LOG="$MOCK_SBOX_LOG" MOCK_HOST_LOG="$MOCK_HOST_LOG" \
    PATH="$HOOK_HOME/mock-host-bin:/usr/bin:/bin" \
    sh -c '. "'"$HOOK_STATE"'/shell-hook.sh" && claude --fast-off' </dev/null
)"
assert_eq "HOST_OUT:--fast-off" "$FAST_OUT" "POSIX sh disabled sentinel fast-path runs host binary without Python/sbox"
assert_eq "" "$(cat "$MOCK_SBOX_LOG")" "POSIX sh disabled sentinel fast-path never invokes sbox"

# Symlinked disabled sentinel MUST be ignored (falls through to _gate -> fail closed 126 on unmounted dir)
rm -f "$HOOK_STATE/disabled"
printf 'disabled\n' > "$TMP_ROOT/evil-disabled"
ln -s "$TMP_ROOT/evil-disabled" "$HOOK_STATE/disabled"
: > "$MOCK_HOST_LOG"
run_hook_nontty bash "$UNMOUNTED_REPO" "claude --version"
assert_eq "126" "$HOOK_LAST_RC" "Symlinked disabled sentinel is ignored by shell-hook.sh (fails closed 126)"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "Symlinked disabled sentinel never executes host claude"
rm -f "$HOOK_STATE/disabled"

# config.json enabled=false without disabled sentinel -> _gate returns 22 -> runs host
write_hook_config "false"
: > "$MOCK_HOST_LOG"
run_hook_nontty zsh "$UNMOUNTED_REPO" "claude --cfg-off"
assert_eq "0" "$HOOK_LAST_RC" "_gate exits 22 and runs host when config.json enabled=false"
assert_eq "HOST_OUT:--cfg-off" "$HOOK_LAST_OUT" "config.json enabled=false runs host claude"

write_hook_config "true"

# Python PTY runner for interactive TTY tests (uses setsid + TIOCSCTTY so /dev/tty works)
run_hook_pty() {
  local shell_bin="$1"
  local cwd="$2"
  local cmd="$3"
  local input_data="$4"
  local out_file="$TMP_ROOT/pty-out.$$"
  local err_file="$TMP_ROOT/pty-err.$$"
  local rc=0
  python3 - "$shell_bin" "$cwd" "$cmd" "$input_data" "$HOOK_HOME" "$HOOK_STATE" "$HOOK_LIMA" "$SBOX_BIN" "$MOCK_SBOX_LOG" "$MOCK_HOST_LOG" "$out_file" "$err_file" <<'PY' || rc=$?
import fcntl, os, pty, select, subprocess, sys, termios, time

(shell_bin, cwd, cmd, input_data, hook_home, hook_state, hook_lima,
 real_sbox_bin, sbox_log, host_log, out_file, err_file) = sys.argv[1:]

master, slave = pty.openpty()
err_r, err_w = os.pipe()

def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

env = {
    "HOME": hook_home,
    "AGENT_SANDBOX_STATE_ROOT": hook_state,
    "LIMA_HOME": hook_lima,
    "SBOX_NO_LAUNCHD": "1",
    "REAL_SBOX_BIN": real_sbox_bin,
    "MOCK_SBOX_LOG": sbox_log,
    "MOCK_HOST_LOG": host_log,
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
            joined = bytes(err_buf) + bytes(out_buf)
            if b"Choice [1]:" in joined or b"[Y/n/h]:" in joined or b"[y/N/h]:" in joined:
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
  # Sensitive paths ($HOME, ~/.ssh, ~/.antigravity, standalone worktree) -> Enter cancels (130), choice 2 runs host once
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

  : > "$MOCK_HOST_LOG"
  run_hook_pty "$sh_bin" "$HOOK_HOME/.antigravity" "claude --version" $'\n'
  assert_eq "130" "$HOOK_LAST_RC" "$sh_bin TTY ~/.antigravity default cancels with 130"
done

# Unmounted git repo: [Y/n/h] defaults to Y
TTY_GIT_Y="$HOOK_WS/tty-git-y"
TTY_GIT_N="$HOOK_WS/tty-git-n"
TTY_GIT_H="$HOOK_WS/tty-git-h"
TTY_EOF="$HOOK_WS/tty-eof"
mkdir -p "$TTY_GIT_Y" "$TTY_GIT_N" "$TTY_GIT_H" "$TTY_EOF"
git -C "$TTY_GIT_Y" init -q
git -C "$TTY_GIT_N" init -q
git -C "$TTY_GIT_H" init -q

: > "$MOCK_SBOX_LOG"
run_hook_pty zsh "$TTY_GIT_Y" "claude -p test" $'\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY unmounted git repo Enter defaults to [Y/n/h] and exits 0"
assert_contains "$HOOK_LAST_ERR" "[Y/n/h]:" "TTY unmounted git repo prompts with [Y/n/h]"
assert_contains "$(cat "$MOCK_SBOX_LOG")" "SBOX:claude -p test" "TTY unmounted git repo Enter invokes sbox claude"
assert_contains "$(cat "$HOOK_STATE/config.json")" "$(realpath "$TTY_GIT_Y")" "TTY mount adds git repo to config.json mounts"

: > "$MOCK_SBOX_LOG"
: > "$MOCK_HOST_LOG"
run_hook_pty bash "$TTY_GIT_N" "claude -p test" $'n\n'
assert_eq "130" "$HOOK_LAST_RC" "TTY unmounted git repo 'n' cancels with 130"
assert_not_contains "$(cat "$HOOK_STATE/config.json")" "$(realpath "$TTY_GIT_N")" "TTY 'n' does not mount dir"
assert_eq "" "$(cat "$MOCK_HOST_LOG")" "TTY 'n' does not run host"

: > "$MOCK_HOST_LOG"
run_hook_pty zsh "$TTY_GIT_H" "claude --version" $'h\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY unmounted git repo 'h' exits 0"
assert_contains "$HOOK_LAST_ERR" "[HOST — UNSANDBOXED]" "TTY 'h' prints [HOST — UNSANDBOXED]"
assert_contains "$(cat "$MOCK_HOST_LOG")" "HOST:--version" "TTY 'h' runs host claude"
assert_not_contains "$(cat "$HOOK_STATE/config.json")" "$(realpath "$TTY_GIT_H")" "TTY 'h' does not mount dir"

# Non-git dir, broad dir (Desktop), and parent-collapse git repo -> safe [y/N/h] default NO
: > "$MOCK_SBOX_LOG"
run_hook_pty bash "$UNMOUNTED_NONGIT" "claude -p test" $'\n'
assert_eq "130" "$HOOK_LAST_RC" "TTY unmounted non-git dir Enter defaults to No (130)"
assert_contains "$HOOK_LAST_ERR" "[y/N/h]:" "TTY unmounted non-git dir prompts with [y/N/h]"
assert_not_contains "$(cat "$HOOK_STATE/config.json")" "$(realpath "$UNMOUNTED_NONGIT")" "TTY non-git Enter does not mount"

: > "$MOCK_SBOX_LOG"
run_hook_pty zsh "$HOOK_HOME/Desktop" "claude -p test" $'\n'
assert_eq "130" "$HOOK_LAST_RC" "TTY ~/Desktop Enter defaults to No (130)"
assert_contains "$HOOK_LAST_ERR" "[y/N/h]:" "TTY ~/Desktop prompts with [y/N/h]"

: > "$MOCK_SBOX_LOG"
run_hook_pty bash "$COLLAPSE_PARENT" "claude -p test" $'\n'
assert_eq "130" "$HOOK_LAST_RC" "TTY parent-collapse git repo Enter defaults to No (130)"
assert_contains "$HOOK_LAST_ERR" "[y/N/h]:" "TTY parent-collapse prompts with [y/N/h]"
assert_contains "$HOOK_LAST_ERR" "consolidate existing child mount" "TTY parent-collapse prints consolidation warning"

: > "$MOCK_SBOX_LOG"
run_hook_pty zsh "$COLLAPSE_PARENT" "claude -p test" $'y\n'
assert_eq "0" "$HOOK_LAST_RC" "TTY parent-collapse 'y' mounts parent and exits 0"
assert_contains "$(cat "$HOOK_STATE/config.json")" "$(realpath "$COLLAPSE_PARENT")" "TTY parent-collapse adds parent to config.json"
assert_not_contains "$(cat "$HOOK_STATE/config.json")" "$COLLAPSE_CHILD_REAL" "TTY parent-collapse collapses child out of config.json"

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

# sbox --host validation
: > "$MOCK_HOST_LOG"
HOST_ERR_LOG="$TMP_ROOT/sbox-host.err"
HOST_OUT_LOG="$TMP_ROOT/sbox-host.out"
env -i HOME="$HOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" LIMA_HOME="$HOOK_LIMA" SBOX_NO_LAUNCHD=1 \
  MOCK_HOST_LOG="$MOCK_HOST_LOG" PATH="$HOOK_HOME/mock-host-bin:/usr/bin:/bin" \
  "$SBOX_BIN" --host claude --version > "$HOST_OUT_LOG" 2> "$HOST_ERR_LOG"
assert_eq "HOST_OUT:--version" "$(cat "$HOST_OUT_LOG")" "sbox --host claude executes host claude"
assert_contains "$(cat "$HOST_ERR_LOG")" "[sbox --host — UNSANDBOXED]" "sbox --host prints [sbox --host — UNSANDBOXED]"

if ! env -i HOME="$HOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" PATH="/usr/bin:/bin" \
     "$SBOX_BIN" --host bogus >/dev/null 2>&1; then
  pass "sbox --host rejects unknown agent"
else
  fail "sbox --host should reject unknown agent"
fi

if ! env -i HOME="$HOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" PATH="/usr/bin:/bin" \
     "$SBOX_BIN" --strict --host claude >/dev/null 2>&1; then
  pass "sbox --strict --host claude rejected"
else
  fail "sbox --strict --host claude should be rejected"
fi

HOST_MISSING_RC=0
env -i HOME="$HOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$HOOK_STATE" PATH="/usr/bin:/bin" \
  "$SBOX_BIN" --host claude >/dev/null 2>&1 || HOST_MISSING_RC=$?
assert_eq "127" "$HOST_MISSING_RC" "sbox --host returns 127 when host agent binary is absent"

# ---------------------------------------------------------------------------
# PART 2: sbox unit tests with mocked limactl/ssh + live broker foreground tests
# ---------------------------------------------------------------------------
echo "--- Part 2: sbox CLI & Broker Unit Tests ---"

SBOX_HOME="$TMP_ROOT/sbox-home"
SBOX_STATE="$TMP_ROOT/sbox-state"
SBOX_LIMA="$TMP_ROOT/sbox-lima"
MOCK_BIN="$TMP_ROOT/sbox-mock-bin"
MOCK_LIMA_LOG="$TMP_ROOT/mock-lima.log"
MOCK_SSH_LOG="$TMP_ROOT/mock-ssh.log"
mkdir -p "$SBOX_HOME/.ssh" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_BIN"
chmod 0700 "$SBOX_HOME/.ssh" "$SBOX_STATE"

# Mock limactl supporting version, list --json, create, edit, clone, start, stop, delete, shell
cat <<'EOF' > "$MOCK_BIN/limactl"
#!/usr/bin/env bash
set -euo pipefail
LIMA_HOME_DIR="${LIMA_HOME:-$HOME/.lima}"
mkdir -p "$LIMA_HOME_DIR"

cmd="${1:-}"
shift || true

write_mock_lima_yaml() {
  local inst_dir="$1"
  local pf_mode="${2:-locked}"
  local mount_file="$inst_dir/mount_spec"
  python3 - "$inst_dir/lima.yaml" "$mount_file" "$pf_mode" <<'PY'
import os, sys
yaml_path, mount_file, pf_mode = sys.argv[1:4]
lines = ["hostLoopback: false"]
if pf_mode == "login":
    lines.extend([
        "portForwards:",
        "  - guestPort: 1455",
        "    hostPort: 1455",
        "  - guestPortRange: [32768, 60999]",
        "    hostPortRange: [32768, 60999]",
    ])
else:
    lines.extend([
        "portForwards:",
        "  - guestPort: 443",
        "    ignore: true",
    ])
specs = []
if os.path.isfile(mount_file):
    with open(mount_file, "r", encoding="utf-8") as f:
        specs = [ln.rstrip("\n") for ln in f if ln.strip()]
if specs:
    lines.append("mounts:")
    for sp in specs:
        if sp.endswith(":w"):
            loc = sp[:-2]
            w = "true"
        else:
            loc = sp
            w = "false"
        loc_esc = loc.replace("\\", "\\\\").replace('"', '\\"')
        lines.append(f'  - location: "{loc_esc}"')
        lines.append(f"    writable: {w}")
else:
    lines.append("mounts: []")
with open(yaml_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY
}

write_mock_ssh_config() {
  local inst="$1"
  cat <<SSHEOF > "$LIMA_HOME_DIR/$inst/ssh.config"
Host lima-$inst
  HostName 127.0.0.1
  Port 60022
  User evaluser
SSHEOF
  chmod 0600 "$LIMA_HOME_DIR/$inst/ssh.config"
}

case "$cmd" in
  --version)
    echo "limactl version 2.3.1"
    ;;
  list)
    for d in "$LIMA_HOME_DIR"/*; do
      [[ -d "$d" ]] || continue
      name="$(basename "$d")"
      [[ "$name" == _* ]] && continue
      status="Stopped"
      [[ -f "$d/status" ]] && status="$(cat "$d/status")"
      python3 -c 'import json, sys; print(json.dumps({"name": sys.argv[1], "status": sys.argv[2], "disk": 1073741824}))' "$name" "$status"
    done
    ;;
  create)
    printf 'CREATE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    mount_specs=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --name) inst="$2"; shift 2 ;;
        --name=*) inst="${1#--name=}"; shift ;;
        --mount-only) mount_specs+=("$2"); shift 2 ;;
        --cpus|--memory|--disk) shift 2 ;;
        --*) shift ;;
        *) shift ;;
      esac
    done
    [[ -n "$inst" ]] || exit 1
    mkdir -p "$LIMA_HOME_DIR/$inst"
    echo "Stopped" > "$LIMA_HOME_DIR/$inst/status"
    : > "$LIMA_HOME_DIR/$inst/mount_spec"
    for ms in "${mount_specs[@]+"${mount_specs[@]}"}"; do
      printf '%s\n' "$ms" >> "$LIMA_HOME_DIR/$inst/mount_spec"
    done
    write_mock_ssh_config "$inst"
    write_mock_lima_yaml "$LIMA_HOME_DIR/$inst" "locked"
    ;;
  edit)
    printf 'EDIT:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    inst=""
    set_expr=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --cpus|--memory|--disk) shift 2 ;;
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
    if [[ "$set_expr" == .mounts* ]]; then
      python3 - "$LIMA_HOME_DIR/$inst/mount_spec" "$set_expr" <<'PY'
import json, sys
mount_file, expr = sys.argv[1:3]
raw_json = expr.split("=", 1)[1].strip()
items = json.loads(raw_json)
with open(mount_file, "w", encoding="utf-8") as f:
    for it in items:
        loc = it["location"]
        f.write(f"{loc}:w\n" if it.get("writable") else f"{loc}\n")
PY
    fi
    pf_mode="locked"
    if [[ "$set_expr" == .portForwards* ]] && grep -Fq '"hostPort"' <<< "$set_expr"; then
      pf_mode="login"
    elif [[ -f "$LIMA_HOME_DIR/$inst/lima.yaml" ]] && grep -Fq "hostPort:" "$LIMA_HOME_DIR/$inst/lima.yaml" && [[ "$set_expr" != .portForwards* ]]; then
      pf_mode="login"
    fi
    write_mock_lima_yaml "$LIMA_HOME_DIR/$inst" "$pf_mode"
    ;;
  clone)
    printf 'CLONE:%s\n' "$*" >> "${MOCK_LIMA_LOG}"
    mount_specs=()
    start_flag=0
    positional=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --cpus|--memory|--disk) shift 2 ;;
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
    write_mock_ssh_config "$dst"
    write_mock_lima_yaml "$LIMA_HOME_DIR/$dst" "locked"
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
    inst=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --tty=*) shift ;;
        --workdir) shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) inst="$1"; shift; break ;;
      esac
    done
    if [[ "${1:-}" == "--" ]]; then
      shift
    fi
    joined="$*"
    if [[ "$joined" == "printenv HOME" ]]; then
      echo "/home/evaluser.linux"
      exit 0
    fi
    if [[ "$joined" == "cat /etc/ssh/ssh_host_ed25519_key.pub" ]]; then
      echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockEvalHostKey1234567890eval mock@sbox-dev"
      exit 0
    fi
    if [[ "$joined" == "sudo /usr/sbin/sshd -T" ]]; then
      cat <<'SSHDEOF'
allowtcpforwarding local
allowstreamlocalforwarding no
allowagentforwarding no
x11forwarding no
permittunnel no
gatewayports no
permituserenvironment no
maxsessions 20
subsystem sftp /usr/lib/openssh/sftp-server
SSHDEOF
      exit 0
    fi
    if [[ "$joined" == *"/etc/sbox/host-home"* ]]; then
      exit 0
    fi
    if [[ "$joined" == findmnt* ]]; then
      if [[ "${MOCK_LIMA_ROSETTA_MOUNT:-0}" -eq 1 ]]; then
        printf '/mnt/lima-rosetta mount0 / ro,relatime\n'
      elif [[ "${MOCK_LIMA_ROSETTA_MOUNT:-0}" == "rw" ]]; then
        printf '/mnt/lima-rosetta mount0 / rw,relatime\n'
      fi
      home_real="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$HOME")"
      if [[ -f "$LIMA_HOME_DIR/${inst:-}/mount_spec" ]]; then
        idx=0
        while IFS= read -r spec; do
          [[ -n "$spec" ]] || continue
          if [[ "$spec" == *:w ]]; then
            host_p="${spec%:w}"
            opt="rw,relatime"
          else
            host_p="$spec"
            opt="ro,relatime"
          fi
          escaped="${host_p// /\\x20}"
          printf '%s mount%d / %s\n' "$escaped" "$idx" "$opt"
          if [[ "$inst" == "sbox-dev" ]] && [[ "${MOCK_LIMA_NO_MIRRORS:-0}" -ne 1 ]]; then
            if [[ "$host_p" == "$home_real/"* ]]; then
              rel="${host_p#"$home_real"/}"
              mir_esc="/home/evaluser.linux/${rel// /\\x20}"
              printf '%s mount%d / %s\n' "$mir_esc" "$idx" "$opt"
            fi
          fi
          idx=$((idx + 1))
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
    if [[ "$joined" == *"jetski-standalone-oauth-token-unified"* ]]; then
      # Last positional arg is rel_path
      last_arg=""
      for _a in "$@"; do last_arg="$_a"; done
      tok_file="$LIMA_HOME_DIR/${inst:-}/desktop_$(basename "$last_arg")"
      if [[ "$joined" == *"sys.stdout.buffer.write"* ]]; then
        if [[ -f "$tok_file" ]]; then
          cat "$tok_file"
          exit 0
        fi
        exit 3
      elif [[ "$joined" == *"sys.stdin.buffer.read"* ]]; then
        cat > "$tok_file"
        exit 0
      fi
    fi
    if [[ "$joined" == *"auth', 'status'"* ]] || [[ "$joined" == *"AGENT_SIGNIN_PROBE"* ]]; then
      printf '%s\n' "${MOCK_LIMA_SIGNED_IN_JSON:-[]}"
      exit 0
    fi
    if [[ "$joined" == *"/usr/local/bin/"*"--version"* ]]; then
      echo '{"claude":"1.0.0"}'
      exit 0
    fi
    if [[ "${MOCK_LIMA_ENABLE_STATE_SHELL:-0}" -eq 1 ]]; then
      guest_home="$LIMA_HOME_DIR/${inst:-_default}/guest_home"
      mkdir -p "$guest_home"
      if [[ "$joined" == *"--warning=no-file-changed -czf -"* ]]; then
        script_body="${@: -1}"
        script_body="${script_body//--warning=no-file-changed /}"
        HOME="$guest_home" bash -euo pipefail -c "$script_body"
        exit $?
      fi
      if [[ "$joined" == *"tar --no-same-owner -xzf -"* ]]; then
        script_body="${@: -1}"
        script_body="${script_body//--no-same-owner /}"
        HOME="$guest_home" bash -euo pipefail -c "$script_body"
        exit $?
      fi
      if [[ "$joined" == *"AGENT_PERMISSION_PRESET_TURBO"* ]] && [[ "$joined" == *"enableTerminalSandbox"* ]]; then
        HOME="$guest_home" "$@"
        exit $?
      fi
    fi
    if [[ "$joined" == *"diff_b64"* ]]; then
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

SBOX_WS="$SBOX_HOME/ws"
LONG_REPO="$SBOX_WS/very-long-repository-name-that-definitely-exceeds-thirty-one-characters"
NORMAL_REPO="$SBOX_WS/my-app"
COLON_REPO="$SBOX_WS/bad:repo"
COMMA_REPO="$SBOX_WS/bad,repo"
mkdir -p "$LONG_REPO" "$NORMAL_REPO" "$COLON_REPO" "$COMMA_REPO" "$SBOX_HOME/sbox-workspace"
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
      SBOX_NO_LAUNCHD="1" \
      MOCK_LIMA_LOG="$MOCK_LIMA_LOG" \
      MOCK_SSH_LOG="$MOCK_SSH_LOG" \
      MOCK_LIMA_FAIL_START_INST="${MOCK_LIMA_FAIL_START_INST:-}" \
      MOCK_LIMA_FAIL_STOP_INST="${MOCK_LIMA_FAIL_STOP_INST:-}" \
      MOCK_LIMA_FAIL_AUTH_EXPORT="${MOCK_LIMA_FAIL_AUTH_EXPORT:-0}" \
      MOCK_LIMA_FAIL_AUTH_IMPORT="${MOCK_LIMA_FAIL_AUTH_IMPORT:-0}" \
      MOCK_LIMA_SIGNED_IN_JSON="${MOCK_LIMA_SIGNED_IN_JSON:-[]}" \
      MOCK_LIMA_ROSETTA_MOUNT="${MOCK_LIMA_ROSETTA_MOUNT:-0}" \
      MOCK_LIMA_ENABLE_STATE_SHELL="${MOCK_LIMA_ENABLE_STATE_SHELL:-0}" \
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
assert_contains "$SBOX_LAST_OUT" "sbox 0.3.1" "sbox --version prints sbox 0.3.1"

# 1. Sealing guards: missing sbox-base -> fail
run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "sbox refuses clone when sbox-base is missing"
else
  fail "sbox should refuse clone when sbox-base is missing"
fi

mkdir -p "$SBOX_LIMA/sbox-base"
echo "Stopped" > "$SBOX_LIMA/sbox-base/status"
run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "unsealed" <<< "$SBOX_LAST_ERR"; then
  pass "sbox refuses clone when sbox-base.seal is missing"
else
  fail "sbox should refuse clone when sbox-base.seal is missing"
fi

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

echo "Stopped" > "$SBOX_LIMA/sbox-base/status"

# 2. Strict positional grammar & flag-collision tests
run_sbox "$NORMAL_REPO" --bogus shell
assert_eq "1" "$SBOX_LAST_RC" "sbox rejects unknown pre-flag --bogus with exit 1"

run_sbox "$NORMAL_REPO" start
assert_eq "1" "$SBOX_LAST_RC" "sbox rejects unknown subcommand 'start' with exit 1"

run_sbox "$NORMAL_REPO" --name foo shell
assert_eq "1" "$SBOX_LAST_RC" "sbox rejects --name flag with exit 1"

# Unmounted repo cannot invoke `sbox claude` directly until mounted
run_sbox "$NORMAL_REPO" claude --help
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "not mounted" <<< "$SBOX_LAST_ERR"; then
  pass "sbox claude refuses unmounted directory"
else
  fail "sbox claude should refuse unmounted directory (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

# Mount NORMAL_REPO into config.json & verify sbox claude --strict --help runs in sbox-dev (no -s)
run_sbox "$NORMAL_REPO" mount
assert_eq "0" "$SBOX_LAST_RC" "sbox mount succeeds for NORMAL_REPO (err: $SBOX_LAST_ERR)"

: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" claude --strict --help
assert_eq "0" "$SBOX_LAST_RC" "sbox claude --strict --help exits 0 (err: $SBOX_LAST_ERR)"
assert_contains "$SBOX_LAST_ERR" "older lima-dev.yaml" "M1 seal check warns when lima_yaml_sha256 is stale"
CLONE_LINE="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 || true)"
assert_contains "$CLONE_LINE" "sbox-base sbox-dev" "sbox claude --strict --help targets shared sbox-dev"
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

# 3. Bounded --strict VM name <= 31 chars for very long repo name
: > "$MOCK_LIMA_LOG"
run_sbox "$LONG_REPO" --strict ensure
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict ensure on long repo exits 0 (err: $SBOX_LAST_ERR)"
LONG_STRICT_NAME="$(grep '^CLONE:' "$MOCK_LIMA_LOG" | head -n1 | awk '{print $NF}' || true)"
if [[ "${#LONG_STRICT_NAME}" -le 31 ]] && [[ "$LONG_STRICT_NAME" == *-s ]]; then
  pass "Bounded --strict VM name length <= 31 (${#LONG_STRICT_NAME}: $LONG_STRICT_NAME)"
else
  fail "Strict VM name exceeds 31 chars: '$LONG_STRICT_NAME' (${#LONG_STRICT_NAME})"
fi

# 4. ':' and ',' workspace path rejection, new sensitive path blocks, and space-containing path support
run_sbox "$COLON_REPO" mount
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then pass "sbox mount rejects ':' in workspace path"; else fail "sbox allowed ':' workspace"; fi
run_sbox "$COMMA_REPO" mount
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then pass "sbox mount rejects ',' in workspace path"; else fail "sbox allowed ',' workspace"; fi

mkdir -p "$SBOX_HOME/.antigravity" "$SBOX_HOME/go" "$SBOX_HOME/bin" "$SBOX_HOME/workspaces"
for sens_m in "$SBOX_HOME/.antigravity" "$SBOX_HOME/go" "$SBOX_HOME/bin" "$SBOX_HOME/workspaces"; do
  run_sbox "$sens_m" mount -- "$sens_m"
  if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
    pass "sbox mount rejects sensitive HOME path $(basename "$sens_m")"
  else
    fail "sbox mount should reject $(basename "$sens_m")"
  fi
done
if [[ -d /opt/homebrew ]]; then
  run_sbox "$NORMAL_REPO" mount -- /opt/homebrew
  if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
    pass "sbox mount rejects /opt/homebrew"
  else
    fail "sbox mount should reject /opt/homebrew"
  fi
fi

SPACE_REPO="$SBOX_WS/my space repo"
mkdir -p "$SPACE_REPO"
git -C "$SPACE_REPO" init -q
run_sbox "$SPACE_REPO" mount --restart
assert_eq "0" "$SBOX_LAST_RC" "sbox mount succeeds for workspace path containing spaces (err: $SBOX_LAST_ERR)"

# 5. normalize_mounts() overlap collapsing, already_mounted, needs_restart, & unmount protection
CHILD_OVERLAP="$NORMAL_REPO/child-sub"
mkdir -p "$CHILD_OVERLAP"
run_sbox "$CHILD_OVERLAP" mount -- "$CHILD_OVERLAP" --json
assert_eq "0" "$SBOX_LAST_RC" "sbox mount on already-mounted child exits 0"
assert_contains "$SBOX_LAST_OUT" '"already_mounted"' "sbox mount on covered child returns already_mounted"

# Active CLI session lock blocks silent restart when --no-restart is passed without mutating config.json
mkdir -p "$SBOX_STATE/sessions"
chmod 0700 "$SBOX_STATE/sessions"
UNMOUNT_EXTRA="$SBOX_WS/extra-dir"
mkdir -p "$UNMOUNT_EXTRA"
python3 - "$SBOX_STATE/sessions/test-active.lock" "$SBOX_BIN" "$UNMOUNT_EXTRA" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_BIN" <<'PY'
import fcntl, json, os, subprocess, sys
lock_p, sbox_bin, extra_dir, home, state, lima, mock_bin = sys.argv[1:8]
cfg_before = open(os.path.join(state, "config.json"), "r", encoding="utf-8").read()
fd = os.open(lock_p, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    r = subprocess.run(
        [sbox_bin, "mount", "--", extra_dir, "--no-restart", "--json"],
        env={"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "SBOX_NO_LAUNCHD": "1", "PATH": f"{mock_bin}:/usr/bin:/bin"},
        capture_output=True, text=True,
    )
    assert r.returncode == 25, f"Expected exit 25, got {r.returncode}: {r.stderr}"
    data = json.loads(r.stdout)
    assert data["status"] == "needs_restart" and data["active_sessions"] >= 1, data
    cfg_after = open(os.path.join(state, "config.json"), "r", encoding="utf-8").read()
    assert cfg_before == cfg_after, "config.json mutated on needs_restart abort!"
finally:
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    os.unlink(lock_p)
PY
pass "sbox mount --no-restart exits 25 with needs_restart JSON without mutating config.json"

# Active CLI session lock also causes sbox config --cpus / --default-workspace --no-restart --json to exit 25 without mutating config.json
CONFIG_NEEDS_DW="$SBOX_WS/config-needs-restart-dw"
python3 - "$SBOX_STATE/sessions/test-cfg-active.lock" "$SBOX_BIN" "$CONFIG_NEEDS_DW" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_BIN" <<'PY'
import fcntl, json, os, subprocess, sys
lock_p, sbox_bin, new_dw, home, state, lima, mock_bin = sys.argv[1:8]
cfg_before = open(os.path.join(state, "config.json"), "r", encoding="utf-8").read()
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "SBOX_NO_LAUNCHD": "1", "PATH": f"{mock_bin}:/usr/bin:/bin"}
fd = os.open(lock_p, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    r1 = subprocess.run([sbox_bin, "config", "--cpus", "1", "--no-restart", "--json"], env=env, capture_output=True, text=True)
    assert r1.returncode == 25, f"Expected exit 25 for config --cpus --no-restart, got {r1.returncode}: {r1.stderr}"
    d1 = json.loads(r1.stdout)
    assert d1["status"] == "needs_restart" and d1["active_sessions"] >= 1, d1
    assert open(os.path.join(state, "config.json"), "r", encoding="utf-8").read() == cfg_before, "config.json mutated on config --cpus needs_restart!"

    r2 = subprocess.run([sbox_bin, "config", "--", "--default-workspace", new_dw, "--no-restart", "--json"], env=env, capture_output=True, text=True)
    assert r2.returncode == 25, f"Expected exit 25 for config --default-workspace --no-restart, got {r2.returncode}: {r2.stderr}"
    d2 = json.loads(r2.stdout)
    assert d2["status"] == "needs_restart" and d2["active_sessions"] >= 1, d2
    assert open(os.path.join(state, "config.json"), "r", encoding="utf-8").read() == cfg_before, "config.json mutated on config --default-workspace needs_restart!"
    assert not os.path.exists(new_dw), "new_dw directory was created despite needs_restart abort!"
finally:
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    os.unlink(lock_p)
PY
pass "sbox config --cpus / --default-workspace --no-restart exits 25 with needs_restart JSON without mutating config.json"

run_sbox "$NORMAL_REPO" config -- --idle-timeout 30 --json
assert_eq "0" "$SBOX_LAST_RC" "sbox config -- --idle-timeout 30 --json exits 0"
python3 - "$SBOX_LAST_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["status"] == "updated", d
assert d["config"]["idle_timeout_minutes"] == 30, d
PY
pass "sbox config --json returns {status: updated, config: ...}"
run_sbox "$NORMAL_REPO" config --idle-timeout 45 >/dev/null

# Overlap collapse: mounting parent collapses child mounts; unmount refuses parent of default_workspace
DW_REAL="$(realpath "$SBOX_HOME/sbox-workspace")"
run_sbox "$DW_REAL" unmount -- "$DW_REAL"
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "default_workspace" <<< "$SBOX_LAST_ERR"; then
  pass "sbox unmount refuses to unmount default_workspace"
else
  fail "sbox unmount should refuse default_workspace (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi
run_sbox "$SBOX_WS" mount -- "$SBOX_WS" --restart
assert_eq "0" "$SBOX_LAST_RC" "sbox mount collapses child mounts into parent $SBOX_WS"
assert_contains "$(cat "$SBOX_STATE/config.json")" "$(realpath "$SBOX_WS")" "config.json contains collapsed parent mount"
assert_not_contains "$(cat "$SBOX_STATE/config.json")" "$(realpath "$NORMAL_REPO")" "config.json collapsed child mount NORMAL_REPO"

# Also test parent of default_workspace cannot be unmounted
DW_PARENT_TEST_HOME="$TMP_ROOT/dw-parent-home"
DW_PARENT_TEST_STATE="$TMP_ROOT/dw-parent-state"
DW_PARENT_TEST_LIMA="$TMP_ROOT/dw-parent-lima"
mkdir -p "$DW_PARENT_TEST_HOME/sbox-workspace" "$DW_PARENT_TEST_HOME/parent/sbox-workspace" "$DW_PARENT_TEST_STATE" "$DW_PARENT_TEST_LIMA"
chmod 0700 "$DW_PARENT_TEST_STATE"
env -i HOME="$DW_PARENT_TEST_HOME" AGENT_SANDBOX_STATE_ROOT="$DW_PARENT_TEST_STATE" LIMA_HOME="$DW_PARENT_TEST_LIMA" SBOX_NO_LAUNCHD=1 \
  PATH="$MOCK_BIN:/usr/bin:/bin" "$SBOX_BIN" config --default-workspace "$DW_PARENT_TEST_HOME/parent/sbox-workspace" --no-restart >/dev/null
env -i HOME="$DW_PARENT_TEST_HOME" AGENT_SANDBOX_STATE_ROOT="$DW_PARENT_TEST_STATE" LIMA_HOME="$DW_PARENT_TEST_LIMA" SBOX_NO_LAUNCHD=1 \
  PATH="$MOCK_BIN:/usr/bin:/bin" "$SBOX_BIN" mount -- "$DW_PARENT_TEST_HOME/parent" --no-restart >/dev/null
if ! env -i HOME="$DW_PARENT_TEST_HOME" AGENT_SANDBOX_STATE_ROOT="$DW_PARENT_TEST_STATE" LIMA_HOME="$DW_PARENT_TEST_LIMA" SBOX_NO_LAUNCHD=1 \
     PATH="$MOCK_BIN:/usr/bin:/bin" "$SBOX_BIN" unmount -- "$DW_PARENT_TEST_HOME/parent" >/dev/null 2>&1; then
  pass "sbox unmount refuses to unmount parent directory containing default_workspace"
else
  fail "sbox unmount should refuse to unmount parent of default_workspace"
fi

# Bare sbox destroy refuses to delete sbox-dev
run_sbox "$NORMAL_REPO" destroy
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Refusing bare 'sbox destroy'" <<< "$SBOX_LAST_ERR"; then
  pass "Bare sbox destroy refuses to delete shared sbox-dev"
else
  fail "Bare sbox destroy should refuse against sbox-dev (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi

# 6. Managed ~/.ssh/config fenced block (top of file, defensive Host * overrides, update, symlink reject)
SSH_CFG_PATH="$SBOX_HOME/.ssh/config"
cat <<'EOF' > "$SSH_CFG_PATH"
Host *
  ForwardAgent yes
  ControlMaster auto
  User otheruser
EOF
chmod 0600 "$SSH_CFG_PATH"
run_sbox "$NORMAL_REPO" config --broker-port 22225 --no-restart
assert_eq "0" "$SBOX_LAST_RC" "sbox config --broker-port updates ~/.ssh/config"
python3 - "$SSH_CFG_PATH" <<'PY'
import sys
txt = open(sys.argv[1], "r", encoding="utf-8").read()
assert txt.startswith("# >>> sbox ssh >>>\nHost sbox\n"), f"Block not at top: {txt[:80]!r}"
assert "  Port 22225\n" in txt
for directive in (
    "  ForwardAgent no",
    "  IdentityAgent none",
    "  ForwardX11 no",
    "  ForwardX11Trusted no",
    "  ProxyCommand none",
    "  ProxyJump none",
    "  PermitLocalCommand no",
    "  ControlMaster no",
    "  ControlPath none",
    "  GatewayPorts no",
    "  Tunnel no",
    "  GlobalKnownHostsFile /dev/null",
    "  CheckHostIP no",
    "  StrictHostKeyChecking yes",
    "  HostKeyAlias lima-sbox-dev",
):
    assert directive in txt, f"Missing defensive override {directive}"
assert txt.index("# <<< sbox ssh <<<") < txt.index("Host *"), "sbox block must precede Host *"
assert "  User otheruser" in txt, "Existing user SSH config lost"
PY
pass "Managed ~/.ssh/config places fenced Host sbox at top with all Host * overrides"
assert_eq "600" "$(file_mode "$SSH_CFG_PATH")" "Managed ~/.ssh/config preserves mode 0600"

# Symlink rejection on ~/.ssh/config
mv "$SSH_CFG_PATH" "$TMP_ROOT/ssh-cfg-orig"
ln -s "$TMP_ROOT/nonexistent-ssh-target" "$SSH_CFG_PATH"
run_sbox "$NORMAL_REPO" config --broker-port 22226 --no-restart
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "broken symlink" <<< "$SBOX_LAST_ERR"; then
  pass "sync_ssh_config rejects broken symlink at ~/.ssh/config"
else
  fail "sync_ssh_config should reject broken symlink at ~/.ssh/config (rc=$SBOX_LAST_RC err=$SBOX_LAST_ERR)"
fi
rm -f "$SSH_CFG_PATH"
mv "$TMP_ROOT/ssh-cfg-orig" "$SSH_CFG_PATH"

# 7. forward port validation (multi-port <port|host:guest>...) & --strict block unless --allow-strict & SSH flags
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

# 8. --strict export-patch
MOCK_PATCH_DIR="$TMP_ROOT/mock-exported-patches"
run_sbox "$NORMAL_REPO" --strict export-patch --out "$MOCK_PATCH_DIR"
assert_eq "0" "$SBOX_LAST_RC" "sbox --strict export-patch succeeds"
if [[ -s "$MOCK_PATCH_DIR/my-app.patch" ]]; then
  pass "sbox --strict export-patch wrote per-repo patch file into output directory"
else
  fail "sbox --strict export-patch did not create expected my-app.patch"
fi

# 9. sbox status --json schema & sbox list labeling (shared vs legacy vs strict)
mkdir -p "$SBOX_LIMA/sbox-legacy-12345678"
echo "Stopped" > "$SBOX_LIMA/sbox-legacy-12345678/status"
cat <<'EOF' > "$SBOX_STATE/instances/sbox-legacy-12345678.meta"
{"instance": "sbox-legacy-12345678", "workspace": "/tmp/legacy-proj", "mode": "vm-dev"}
EOF

run_sbox "$NORMAL_REPO" status --json
assert_eq "0" "$SBOX_LAST_RC" "sbox status --json exits 0"
python3 - "$SBOX_LAST_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
required = (
    "sbox_version", "enabled", "enabled_agents", "vm_name", "vm_status", "stale_image", "stale_base",
    "vm_cpus", "vm_memory_gib", "vm_disk_gib", "host_cpus", "host_ram_gib",
    "broker_running", "broker_port", "active_ssh_connections",
    "active_cli_sessions", "default_workspace", "mounts", "forwards",
    "idle_timeout_minutes", "strict_vms",
)
for k in required:
    assert k in d, f"Missing key in sbox status --json: {k}"
assert d["sbox_version"] == "0.3.1"
assert d["vm_name"] == "sbox-dev"
assert isinstance(d["enabled"], bool)
assert isinstance(d["enabled_agents"], list) and len(d["enabled_agents"]) >= 1
for int_k in ("vm_cpus", "vm_memory_gib", "vm_disk_gib", "host_cpus", "host_ram_gib"):
    assert type(d[int_k]) is int and d[int_k] > 0, (int_k, d[int_k])
assert isinstance(d["mounts"], list)
assert isinstance(d["strict_vms"], list) and len(d["strict_vms"]) >= 1
PY
pass "sbox status --json emits complete v0.3.0 schema"

run_sbox "$NORMAL_REPO" status
assert_eq "0" "$SBOX_LAST_RC" "sbox status plain-text exits 0"
assert_contains "$SBOX_LAST_OUT" "Agents:" "sbox status plain-text displays Agents"

run_sbox "$NORMAL_REPO" list
assert_eq "0" "$SBOX_LAST_RC" "sbox list exits 0"
assert_contains "$SBOX_LAST_OUT" "vm-dev (shared" "sbox list labels sbox-dev as vm-dev (shared)"
assert_contains "$SBOX_LAST_OUT" "vm-dev (legacy" "sbox list labels pre-v0.3.0 VM as vm-dev (legacy)"
assert_contains "$SBOX_LAST_OUT" "strict" "sbox list labels --strict VM as strict"
rm -rf "$SBOX_LIMA/sbox-legacy-12345678" "$SBOX_STATE/instances/sbox-legacy-12345678.meta"

# 10. sbox _broker --foreground unit test (short /tmp/sbox-b0-XXXX STATE_ROOT + TCP echo upstream)
BRK_STATE="$(mktemp -d /tmp/sbox-b0-XXXXXX)"
chmod 0700 "$BRK_STATE"
BRK_WS="$TMP_ROOT/brk-ws"
mkdir -p "$BRK_WS"
ECHO_PORT_FILE="$TMP_ROOT/echo.port"

python3 - "$ECHO_PORT_FILE" <<'PY' &
import socket, sys, threading
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(16)
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write(str(srv.getsockname()[1]))

def handle(conn):
    try:
        while True:
            data = conn.recv(4096)
            if not data:
                break
            conn.sendall(data)
    except OSError:
        pass
    finally:
        conn.close()

while True:
    try:
        c, _ = srv.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()
    except OSError:
        break
PY
ECHO_PID=$!

for _ in $(seq 1 30); do
  [[ -s "$ECHO_PORT_FILE" ]] && break
  sleep 0.1
done
ECHO_PORT="$(cat "$ECHO_PORT_FILE")"
BRK_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

python3 - "$BRK_STATE/config.json" "$BRK_PORT" "$(realpath "$BRK_WS")" <<'PY'
import json, os, sys
p, port_s, ws = sys.argv[1:4]
with open(p, "w", encoding="utf-8") as f:
    json.dump({
        "version": 1,
        "enabled": True,
        "default_workspace": ws,
        "mounts": [ws],
        "broker_port": int(port_s),
        "idle_timeout_minutes": 45,
        "vm_cpus": 2,
        "vm_memory_gib": 4,
        "vm_disk_gib": 80,
        "ssh_managed": False,
        "menubar_enabled": False,
    }, f)
os.chmod(p, 0o600)
PY

env -i HOME="$SBOX_HOME" AGENT_SANDBOX_STATE_ROOT="$BRK_STATE" LIMA_HOME="$SBOX_LIMA" \
  SBOX_NO_LAUNCHD=1 SBOX_BROKER_TEST_UPSTREAM_PORT="$ECHO_PORT" PATH="/usr/bin:/bin" \
  "$SBOX_BIN" _broker --foreground >/dev/null 2>"$TMP_ROOT/broker-fg.err" &
BRK_PID=$!

for _ in $(seq 1 40); do
  [[ -S "$BRK_STATE/broker.sock" ]] && break
  sleep 0.1
done

if [[ -S "$BRK_STATE/broker.sock" ]]; then
  pass "sbox _broker --foreground created broker.sock in short /tmp STATE_ROOT"
else
  fail "sbox _broker --foreground failed to create broker.sock (err: $(cat "$TMP_ROOT/broker-fg.err" 2>/dev/null || true))"
fi
assert_eq "600" "$(file_mode "$BRK_STATE/broker.sock")" "broker.sock has mode 0600"

if python3 - "$BRK_STATE/broker.sock" "$BRK_PORT" "$BRK_STATE/config.json" <<'PY'
import json, socket, sys, time

sock_path, brk_port_s, cfg_path = sys.argv[1:4]
brk_port = int(brk_port_s)

def rpc(method, params=None):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(5.0)
    s.connect(sock_path)
    try:
        s.sendall((json.dumps({"method": method, "params": params or {}}) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            ch = s.recv(4096)
            if not ch:
                break
            buf += ch
        return json.loads(buf.decode("utf-8"))
    finally:
        s.close()

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        ch = sock.recv(n - len(buf))
        if not ch:
            break
        buf += ch
    return buf

# 1. status RPC (verifies LOCAL_PEERCRED)
st = rpc("status")
assert st.get("ok") is True and st.get("sbox_version") == "0.3.1", st
assert st.get("enabled") is True and st.get("broker_port") == brk_port, st

# 2. TCP splice echo
c = socket.create_connection(("127.0.0.1", brk_port), timeout=5.0)
c.sendall(b"SSH-2.0-BrokerEval\r\n")
echoed = recv_exact(c, len(b"SSH-2.0-BrokerEval\r\n"))
c.close()
assert echoed == b"SSH-2.0-BrokerEval\r\n", f"Expected echo, got {echoed!r}"

# 3. HTTP and TLS probe drops
for probe in (b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", b"\x16\x03\x01\x00\x20hello"):
    p = socket.create_connection(("127.0.0.1", brk_port), timeout=5.0)
    p.sendall(probe)
    resp = p.recv(1024)
    p.close()
    assert resp == b"", f"Expected probe drop (EOF), got {resp!r}"

# 4. forward_add strict validation
for bad_params in (
    {"host_port": True, "guest_port": 8080},
    {"host_port": 8080, "guest_port": False},
    {"host_port": brk_port, "guest_port": 8080},
    {"host_port": 1023, "guest_port": 8080},
    {"host_port": 65536, "guest_port": 8080},
    {"host_port": 18080, "guest_port": 0},
    {"host_port": 18080, "guest_port": 65536},
):
    res = rpc("forward_add", bad_params)
    assert res.get("ok") is False, f"forward_add unexpectedly accepted {bad_params}: {res}"

# 5. disable closes listener & active splice
hold = socket.create_connection(("127.0.0.1", brk_port), timeout=5.0)
hold.sendall(b"SSH-2.0-Hold\n")
assert recv_exact(hold, len(b"SSH-2.0-Hold\n")) == b"SSH-2.0-Hold\n"
dis = rpc("disable")
assert dis.get("ok") is True and dis.get("enabled") is False, dis
hold.settimeout(2.0)
assert hold.recv(1024) == b"", "Expected active splice to close on disable"
hold.close()
refused = False
try:
    t = socket.create_connection(("127.0.0.1", brk_port), timeout=1.0)
    t.close()
except OSError:
    refused = True
assert refused, "TCP listener still accepted connections after disable"

# 6. enable restores listener
with open(cfg_path, "r+", encoding="utf-8") as f:
    cfg = json.load(f)
    cfg["enabled"] = True
    f.seek(0); f.truncate()
    json.dump(cfg, f)
en = rpc("enable")
assert en.get("ok") is True and en.get("enabled") is True, en
c2 = socket.create_connection(("127.0.0.1", brk_port), timeout=5.0)
c2.sendall(b"SSH-2.0-Restored\r\n")
assert recv_exact(c2, len(b"SSH-2.0-Restored\r\n")) == b"SSH-2.0-Restored\r\n"
c2.close()
PY
then
  pass "Broker RPCs, LOCAL_PEERCRED, TCP splice echo, HTTP/TLS drop, disable teardown, enable, & forward_add validation passed"
else
  fail "Broker foreground functional test failed"
fi

rm -f "$BRK_STATE/config.json"
MISSING_CFG_STATUS="$(env -i HOME="$SBOX_HOME" AGENT_SANDBOX_STATE_ROOT="$BRK_STATE" LIMA_HOME="$SBOX_LIMA" SBOX_NO_LAUNCHD=1 PATH="$MOCK_BIN:/usr/bin:/bin" "$SBOX_BIN" status --json)"
MISSING_CFG_DEF="$(env -i HOME="$SBOX_HOME" AGENT_SANDBOX_STATE_ROOT="$BRK_STATE" LIMA_HOME="$SBOX_LIMA" SBOX_NO_LAUNCHD=1 PATH="$MOCK_BIN:/usr/bin:/bin" "$SBOX_BIN" config --json)"
if python3 - "$BRK_PORT" "$MISSING_CFG_STATUS" "$MISSING_CFG_DEF" <<'PY'
import json, sys
want = int(sys.argv[1])
st = json.loads(sys.argv[2])
cf = json.loads(sys.argv[3])
assert st["broker_port"] == want, st
assert cf["broker_port"] == want, cf
PY
then
  pass "Missing config.json adopts live broker_port instead of drifting to another port"
else
  fail "Missing config.json drifted broker_port (status=$MISSING_CFG_STATUS cfg=$MISSING_CFG_DEF)"
fi

kill -TERM "$BRK_PID" 2>/dev/null || true
BRK_EXIT=0
wait "$BRK_PID" 2>/dev/null || BRK_EXIT=$?
BRK_PID=""
assert_eq "0" "$BRK_EXIT" "Broker clean SIGTERM shutdown exits 0"
if [[ ! -e "$BRK_STATE/broker.sock" ]]; then
  pass "Broker SIGTERM unlinks broker.sock cleanly"
else
  fail "Broker SIGTERM left broker.sock behind"
fi
kill -TERM "$ECHO_PID" 2>/dev/null || true
wait "$ECHO_PID" 2>/dev/null || true
ECHO_PID=""

# 11. F-01 regression: untrusted repo with malicious core.worktree must NOT hijack mount target
VICTIM_DIR="$SBOX_WS/victim-secrets"
EVIL_WT_REPO="$SBOX_WS/evil-worktree-repo"
mkdir -p "$VICTIM_DIR" "$EVIL_WT_REPO"
git -C "$EVIL_WT_REPO" init -q
git -C "$EVIL_WT_REPO" config core.worktree "$VICTIM_DIR"
run_sbox "$EVIL_WT_REPO" mount -- "$EVIL_WT_REPO"
assert_eq "0" "$SBOX_LAST_RC" "F-01: sbox mount succeeds inside repo with core.worktree"
assert_not_contains "$(cat "$SBOX_STATE/config.json")" "victim-secrets" "F-01: sbox ignores malicious core.worktree and never mounts victim dir"

# 12. F-09 regression: non-TTY sbox login fails fast WITHOUT unsealing sbox-base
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
    "SBOX_NO_LAUNCHD": "1",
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
os.write(master, b"\n")
assert wait_for(b"Sign-in method for 'codex'"), f"Missing codex login prompt: {buf!r}"
os.write(master, b"2\n")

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

# sbox login --auth flags
run_sbox "$NORMAL_REPO" login --auth claude=bogus
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown sign-in mode" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown --auth mode"
else
  fail "sbox login should reject unknown --auth mode"
fi

run_sbox "$NORMAL_REPO" login --auth nope=google
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown agent" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown --auth agent"
else
  fail "sbox login should reject unknown --auth agent"
fi

run_sbox "$NORMAL_REPO" login bogus-agent
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "Unknown agent" <<< "$SBOX_LAST_ERR"; then
  pass "sbox login rejects unknown positional agent"
else
  fail "sbox login should reject unknown positional agent"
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
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "SBOX_NO_LAUNCHD": "1", "MOCK_LIMA_LOG": lima_log, "MOCK_SSH_LOG": ssh_log, "PATH": path, "TERM": "xterm-256color"}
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

# sbox update rollback on auth export / import failure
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
  fail "sbox update auth export failure left bad state or traceback"
fi

MOCK_LIMA_FAIL_AUTH_IMPORT=1 run_sbox "$NORMAL_REPO" update --no-login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && \
   [[ ! -d "$SBOX_LIMA/sbox-base-next" ]] && \
   [[ "$(cat "$SBOX_LIMA/sbox-base/status")" == "Stopped" ]] && \
   [[ -f "$SBOX_LIMA/sbox-base/sentinel.txt" ]] && \
   [[ "$(cat "$SBOX_STATE/sbox-base.seal")" == "$SEAL_BEFORE_EXPORT_FAIL" ]] && \
   ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "sbox update auth import failure cleans sbox-base-next, preserves sbox-base/seal, and exits without traceback"
else
  fail "sbox update auth import failure left bad state or traceback"
fi

# StepFailedError on existing stopped sbox-dev boot / stop exits cleanly via ERROR: without Python traceback
run_sbox "$NORMAL_REPO" ensure
run_sbox "$NORMAL_REPO" stop
assert_eq "0" "$SBOX_LAST_RC" "sbox stop succeeds before failure test"
MOCK_LIMA_FAIL_START_INST="sbox-dev" run_sbox "$NORMAL_REPO" ensure
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "ERROR:" <<< "$SBOX_LAST_ERR" && ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "Failed boot of existing stopped sbox-dev exits via ERROR: without Python traceback"
else
  fail "Failed boot of existing stopped sbox-dev leaked traceback or exited 0"
fi
run_sbox "$NORMAL_REPO" ensure

MOCK_LIMA_FAIL_STOP_INST="sbox-dev" run_sbox "$NORMAL_REPO" stop
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "ERROR:" <<< "$SBOX_LAST_ERR" && ! grep -Fq "Traceback" <<< "$SBOX_LAST_ERR"; then
  pass "Failed sbox stop exits via ERROR: without Python traceback"
else
  fail "Failed sbox stop leaked traceback or exited 0"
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

# P2: sbox update rollback when limactl start sbox-base-new fails mid-flight
echo "base-intact" > "$SBOX_LIMA/sbox-base/sentinel.txt"
SEAL_BEFORE_UPDATE="$(cat "$SBOX_STATE/sbox-base.seal")"
MOCK_LIMA_FAIL_START_INST="sbox-base-new" run_sbox "$NORMAL_REPO" update --no-login
if [[ "$SBOX_LAST_RC" -ne 0 ]] && \
   [[ ! -d "$SBOX_LIMA/sbox-base-new" ]] && \
   [[ -f "$SBOX_LIMA/sbox-base/sentinel.txt" ]] && \
   [[ -f "$SBOX_STATE/sbox-base.seal" ]] && \
   [[ "$(cat "$SBOX_STATE/sbox-base.seal")" == "$SEAL_BEFORE_UPDATE" ]]; then
  pass "P2: sbox update rollback removes sbox-base-new and preserves sbox-base + seal"
else
  fail "P2: sbox update rollback failed"
fi

# U-03: Auth sync & non-destructive update + sbox refresh (desktop token preservation + --clean-auth)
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

run_sbox "$NORMAL_REPO" stop
run_sbox "$NORMAL_REPO" destroy --name sbox-dev -y
run_sbox "$NORMAL_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "Initial sbox-dev clone succeeds with image_id/auth_id"

# Eager auth sync on login into Running sbox-dev
printf 'NEW-OAUTH-TOKEN-V2' > "$SBOX_LIMA/sbox-base/auth_payload"
rm -f "$SBOX_LIMA/sbox-dev/auth_payload"
STRICT_VM_NAME="$(python3 -c 'import hashlib, os, sys; p=os.path.realpath(sys.argv[1]); print("sbox-my-app-" + hashlib.sha256(p.encode()).hexdigest()[:8] + "-s")' "$NORMAL_REPO")"
rm -f "$SBOX_LIMA/$STRICT_VM_NAME/auth_payload"

LOGIN_SYNC_RC=0
python3 - "$SBOX_BIN" "$NORMAL_REPO" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_LIMA_LOG" "$MOCK_SSH_LOG" "$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" <<'PY' || LOGIN_SYNC_RC=$?
import fcntl, os, pty, select, subprocess, sys, termios
sbox_bin, cwd, home, state, lima, lima_log, ssh_log, path = sys.argv[1:]
master, slave = pty.openpty()
def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "SBOX_NO_LAUNCHD": "1", "MOCK_LIMA_LOG": lima_log, "MOCK_SSH_LOG": ssh_log, "PATH": path, "TERM": "xterm-256color"}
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
assert_eq "0" "$LOGIN_SYNC_RC" "U-03: sbox login exits 0 while syncing running sbox-dev"
assert_eq "NEW-OAUTH-TOKEN-V2" "$(cat "$SBOX_LIMA/sbox-dev/auth_payload" 2>/dev/null || true)" "U-03: sbox login eagerly synced auth into running sbox-dev"
if [[ ! -e "$SBOX_LIMA/$STRICT_VM_NAME/auth_payload" ]]; then
  pass "U-03: sbox login never writes auth into --strict VM"
else
  fail "U-03: sbox login leaked auth into --strict VM"
fi

# Stale base image notice & non-destructive entry; refresh -y preserves desktop token and --clean-auth omits it
python3 - "$SBOX_STATE/sbox-base.seal" "$SBOX_STATE/sbox-base-clean.seal" <<'PY'
import json, sys
for p, inst in [(sys.argv[1], "sbox-base"), (sys.argv[2], "sbox-base-clean")]:
    with open(p, "w", encoding="utf-8") as f:
        json.dump({
            "version": 2, "instance": inst, "agents": ["claude", "codex"],
            "image_id": "img-v2", "auth_id": "auth-v2" if inst == "sbox-base" else "",
            "lima_yaml_sha256": "stale-hash-value",
            "sealed_at": "2026-12-12T00:05:00Z",
        }, f)
PY

run_sbox "$NORMAL_REPO" status --json
python3 - "$SBOX_LAST_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["stale_base"] is True, d
assert d["stale_image"] is True, d
PY
pass "sbox status --json sets stale_base=True when sbox-base.seal template hash is outdated"

python3 - "$SBOX_STATE/sbox-base.seal" "$SKILL_DIR/assets/lima-dev.yaml" <<'PY'
import hashlib, json, sys
p, yml = sys.argv[1:3]
d = json.load(open(p, "r", encoding="utf-8"))
d["lima_yaml_sha256"] = hashlib.sha256(open(yml, "rb").read()).hexdigest()
json.dump(d, open(p, "w", encoding="utf-8"))
PY

run_sbox "$NORMAL_REPO" status --json
python3 - "$SBOX_LAST_OUT" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["stale_base"] is False, d
assert d["stale_image"] is True, d
PY
pass "sbox status --json clears stale_base after base update while keeping stale_image=True until sbox refresh"

: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: stale sbox-dev entry succeeds without silent auto-destroy"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: base image update does NOT auto-destroy sbox-dev"
assert_contains "$SBOX_LAST_ERR" "sbox refresh" "U-03: stale sbox-dev entry prints non-destructive sbox refresh notice"

run_sbox "$NORMAL_REPO" refresh
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "U-03: non-TTY sbox refresh refuses without -y/--yes"
else
  fail "U-03: non-TTY sbox refresh should fail closed without -y/--yes"
fi

printf 'SYNTHETIC-DESKTOP-TOKEN' > "$SBOX_LIMA/sbox-dev/desktop_jetski-standalone-oauth-token-unified"
: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" refresh -y
assert_eq "0" "$SBOX_LAST_RC" "U-03: sbox refresh -y succeeds on sbox-dev"
assert_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: sbox refresh -y removes stale sbox-dev"
assert_eq "SYNTHETIC-DESKTOP-TOKEN" "$(cat "$SBOX_LIMA/sbox-dev/desktop_jetski-standalone-oauth-token-unified" 2>/dev/null || true)" "U-03: sbox refresh -y preserves desktop OAuth token"

run_sbox "$NORMAL_REPO" refresh -y --clean-auth
assert_eq "0" "$SBOX_LAST_RC" "U-03: sbox refresh -y --clean-auth succeeds"
if [[ ! -e "$SBOX_LIMA/sbox-dev/desktop_jetski-standalone-oauth-token-unified" ]]; then
  pass "U-03: sbox refresh -y --clean-auth omits desktop OAuth token"
else
  fail "U-03: sbox refresh -y --clean-auth should omit desktop token"
fi

# --strict remains untouched unless explicitly refreshed
: > "$MOCK_LIMA_LOG"
run_sbox "$NORMAL_REPO" --strict ensure
assert_eq "0" "$SBOX_LAST_RC" "U-03: stale --strict VM re-entry succeeds without auto-destroy"
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "DELETE:" "U-03: stale --strict VM is NOT auto-destroyed"

# U-02: Rosetta host fallback (SBOX_ROSETTA=0) and verify allowlist for RO /mnt/lima-rosetta
SBOX_ROSETTA=0 run_sbox "$NORMAL_REPO" update --no-login
assert_eq "0" "$SBOX_LAST_RC" "U-02: sbox update succeeds when Rosetta 2 is absent (SBOX_ROSETTA=0)"
assert_contains "$SBOX_LAST_ERR" "Rosetta 2 is not installed" "U-02: sbox update prints Rosetta fallback note when absent"
assert_contains "$(cat "$SBOX_STATE/sbox-base/lima.yaml")" "enabled: false" "U-02: generated lima.yaml disables Rosetta when absent on host"

MOCK_LIMA_ROSETTA_MOUNT=1 run_sbox "$NORMAL_REPO" verify "$STRICT_VM_NAME" --expected-mounts 1 --expected-mount "$(realpath "$NORMAL_REPO")" --strict
assert_eq "0" "$SBOX_LAST_RC" "U-02: sbox verify accepts read-only /mnt/lima-rosetta alongside 1 workspace mount"

MOCK_LIMA_ROSETTA_MOUNT=rw run_sbox "$NORMAL_REPO" verify "$STRICT_VM_NAME" --expected-mounts 1 --expected-mount "$(realpath "$NORMAL_REPO")" --strict
if [[ "$SBOX_LAST_RC" -ne 0 ]]; then
  pass "U-02: sbox verify rejects writable /mnt/lima-rosetta"
else
  fail "U-02: sbox verify should reject writable /mnt/lima-rosetta"
fi

# U-07: Standalone Git worktree detection (and normal submodule inside real repo still works)
WT_DIR="$SBOX_WS/standalone-worktree"
mkdir -p "$WT_DIR"
printf 'gitdir: /tmp/other-repo/.git/worktrees/standalone-worktree\n' > "$WT_DIR/.git"
run_sbox "$WT_DIR" mount
if [[ "$SBOX_LAST_RC" -ne 0 ]] && grep -Fq "worktree" <<< "$SBOX_LAST_ERR"; then
  pass "U-07: sbox detects standalone Git worktree (.git file) and exits with actionable error"
else
  fail "U-07: sbox should reject standalone Git worktree"
fi

SUBMOD_DIR="$NORMAL_REPO/nested-submod"
mkdir -p "$SUBMOD_DIR"
printf 'gitdir: ../.git/modules/nested-submod\n' > "$SUBMOD_DIR/.git"
run_sbox "$SUBMOD_DIR" ensure
assert_eq "0" "$SBOX_LAST_RC" "U-07: submodule inside real parent repo still works cleanly"

run_sbox "$NORMAL_REPO" --strict destroy
run_sbox "$NORMAL_REPO" destroy --name sbox-dev -y

# 13. sbox forget (migration notice + legacy dir-prefs cleanup)
rm -f "$SBOX_STATE/dir-prefs"
run_sbox "$NORMAL_REPO" forget
assert_eq "0" "$SBOX_LAST_RC" "sbox forget handles missing dir-prefs gracefully"
assert_contains "$SBOX_LAST_ERR" "deprecated" "sbox forget prints v0.3.0 migration notice"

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
assert_contains "$PREFS_AFTER_FORGET" "${NORMAL_REPO_REAL}-2" "sbox forget preserved sibling"
assert_contains "$PREFS_AFTER_FORGET" "/tmp/unrelated" "sbox forget preserved unrelated entry"

# ---------------------------------------------------------------------------
# PART 3: Isolated-home sbox install / uninstall, setup & portable export-script tests
# ---------------------------------------------------------------------------
echo "--- Part 3: Isolated-Home sbox install/uninstall, setup & export-script Evals ---"

# 1. sbox install --no-shell-hook
INST_NOHOOK_HOME="$TMP_ROOT/inst-nohook-home"
INST_NOHOOK_STATE="$TMP_ROOT/inst-nohook-state"
mkdir -p "$INST_NOHOOK_HOME"
env HOME="$INST_NOHOOK_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_NOHOOK_STATE" SBOX_NO_LAUNCHD=1 \
  "$SBOX_BIN" install --no-shell-hook < /dev/null >/dev/null

if [[ ! -e "$INST_NOHOOK_HOME/.agents/skills/agent-sandbox-bootstrap" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.claude/skills/agent-sandbox-bootstrap" ]] && \
   [[ ! -e "$INST_NOHOOK_HOME/.gemini/config/skills/agent-sandbox-bootstrap" ]] && \
   [[ -f "$INST_NOHOOK_STATE/runtime/assets/lima-dev.yaml" ]] && \
   [[ -f "$INST_NOHOOK_STATE/runtime/menubar/SboxMenu.swift" ]] && \
   [[ -f "$INST_NOHOOK_STATE/config.json" ]] && \
   [[ -x "$INST_NOHOOK_HOME/.local/bin/sbox" ]] && \
   [[ "$(file_mode "$INST_NOHOOK_HOME/.local/bin/sbox")" == "755" ]]; then
  pass "sbox install --no-shell-hook installs sbox (0755), runtime assets (incl. menubar), & config.json"
else
  fail "sbox install --no-shell-hook missing runtime assets/menubar/config or unexpectedly touched skill dirs"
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
mkdir -p "$INST_HOME/.ssh" "$INST_HOME/Library/LaunchAgents" "$INST_HOME/sbox-workspace" "$DOTFILES"
chmod 0700 "$INST_HOME/.ssh"

printf 'export MY_EXISTING_ZSHRC=1\n' > "$DOTFILES/zshrc"
chmod 0640 "$DOTFILES/zshrc"
ln -s "$DOTFILES/zshrc" "$INST_HOME/.zshrc"
ln -s "$DOTFILES/missing-bashrc" "$INST_HOME/.bashrc"

INST_ERR="$TMP_ROOT/inst-err.log"
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" SBOX_NO_LAUNCHD=1 \
  "$SBOX_BIN" install < /dev/null >/dev/null 2>"$INST_ERR"

assert_eq "700" "$(file_mode "$INST_STATE")" "sbox install creates STATE_ROOT with mode 0700"
assert_eq "600" "$(file_mode "$INST_STATE/shell-hook.sh")" "sbox install installs shell-hook.sh with mode 0600"
assert_eq "600" "$(file_mode "$INST_STATE/config.json")" "sbox install creates config.json with mode 0600"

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

env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" SBOX_NO_LAUNCHD=1 \
  "$SBOX_BIN" install < /dev/null >/dev/null 2>/dev/null
HOOK_BLOCK_COUNT="$(grep -Fc "# >>> agent-sandbox shell hook >>>" "$DOTFILES/zshrc")"
assert_eq "1" "$HOOK_BLOCK_COUNT" "sbox install RC hook block injection is idempotent"

# 3. Safe sbox uninstall (non-TTY fail-closed, symlink check, workspace-overlap refusal, marker check, deletes sbox-dev + plists + SSH block)
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" SBOX_NO_LAUNCHD=1 "$SBOX_BIN" uninstall < /dev/null >/dev/null 2>&1 && \
   [[ -x "$INST_HOME/.local/bin/sbox" ]] && [[ -d "$INST_STATE" ]]; then
  pass "F-06: sbox uninstall refuses non-interactive deletion without -y/--yes"
else
  fail "F-06: sbox uninstall should fail closed in non-TTY without -y/--yes"
fi

SYM_REAL_TARGET="$TMP_ROOT/sym-real-state"
SYM_STATE_LINK="$TMP_ROOT/sym-state-link"
mkdir -p "$SYM_REAL_TARGET"
touch "$SYM_REAL_TARGET/.agent-sandbox-state-marker"
ln -s "$SYM_REAL_TARGET" "$SYM_STATE_LINK"
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$SYM_STATE_LINK" SBOX_NO_LAUNCHD=1 "$SBOX_BIN" uninstall -y </dev/null >/dev/null 2>&1 && \
   [[ -d "$SYM_REAL_TARGET" ]] && [[ -L "$SYM_STATE_LINK" ]]; then
  pass "sbox uninstall refuses symlinked STATE_ROOT before touching target"
else
  fail "sbox uninstall should refuse symlinked STATE_ROOT"
fi

OVERLAP_STATE="$TMP_ROOT/overlap-state"
mkdir -p "$OVERLAP_STATE/nested-ws"
touch "$OVERLAP_STATE/.agent-sandbox-state-marker"
python3 - "$OVERLAP_STATE/config.json" "$(realpath "$OVERLAP_STATE/nested-ws")" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump({"version": 1, "enabled": True, "default_workspace": sys.argv[2], "mounts": [sys.argv[2]]}, f)
PY
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$OVERLAP_STATE" SBOX_NO_LAUNCHD=1 "$SBOX_BIN" uninstall -y </dev/null >/dev/null 2>&1 && \
   [[ -d "$OVERLAP_STATE/nested-ws" ]]; then
  pass "sbox uninstall refuses STATE_ROOT containing configured workspace/mount"
else
  fail "sbox uninstall should refuse STATE_ROOT overlapping configured mount"
fi

UNMARKED_STATE="$TMP_ROOT/unmarked-state"
mkdir -p "$UNMARKED_STATE"
echo "precious" > "$UNMARKED_STATE/keep.txt"
if ! env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$UNMARKED_STATE" SBOX_NO_LAUNCHD=1 "$SBOX_BIN" uninstall -y < /dev/null >/dev/null 2>&1 && \
   [[ -f "$UNMARKED_STATE/keep.txt" ]] && [[ -x "$INST_HOME/.local/bin/sbox" ]]; then
  pass "H3/F-06: sbox uninstall refuses unmarked STATE_ROOT BEFORE deleting ~/.local/bin/sbox"
else
  fail "H3/F-06: sbox uninstall deleted sbox or accepted unmarked STATE_ROOT"
fi

INST_LIMA="$TMP_ROOT/inst-lima"
mkdir -p "$INST_LIMA/sbox-base" "$INST_LIMA/sbox-base-clean" "$INST_LIMA/sbox-dev" "$INST_LIMA/sbox-demo-12345678" "$INST_LIMA/sbox-untracked-999" "$INST_LIMA/other-vm"
mkdir -p "$INST_STATE/instances"
echo '{"instance":"sbox-demo-12345678"}' > "$INST_STATE/instances/sbox-demo-12345678.meta"
echo "Stopped" > "$INST_LIMA/sbox-base/status"
echo "Stopped" > "$INST_LIMA/sbox-base-clean/status"
echo "Running" > "$INST_LIMA/sbox-dev/status"
echo "Running" > "$INST_LIMA/sbox-demo-12345678/status"
echo "Running" > "$INST_LIMA/sbox-untracked-999/status"
echo "Running" > "$INST_LIMA/other-vm/status"
touch "$INST_HOME/Library/LaunchAgents/dev.sbox.broker.plist" "$INST_HOME/Library/LaunchAgents/dev.sbox.menubar.plist"
cat <<'EOF' > "$INST_HOME/.ssh/config"
# >>> sbox ssh >>>
Host sbox
  HostName 127.0.0.1
# <<< sbox ssh <<<

Host my-personal-server
  HostName example.com
EOF
chmod 0600 "$INST_HOME/.ssh/config"

env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" LIMA_HOME="$INST_LIMA" SBOX_NO_LAUNCHD=1 \
  MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
  "$SBOX_BIN" uninstall -y < /dev/null >/dev/null 2>/dev/null

if [[ ! -d "$INST_LIMA/sbox-base" ]] && [[ ! -d "$INST_LIMA/sbox-base-clean" ]] && \
   [[ ! -d "$INST_LIMA/sbox-dev" ]] && [[ ! -d "$INST_LIMA/sbox-demo-12345678" ]] && \
   [[ -d "$INST_LIMA/sbox-untracked-999" ]] && [[ -d "$INST_LIMA/other-vm" ]]; then
  pass "H4: sbox uninstall deletes base, sbox-dev (even without .meta), & tracked VMs, leaving untracked VMs untouched"
else
  fail "H4: sbox uninstall deleted untracked VM or missed sbox-dev/base/tracked VM"
fi

if [[ ! -e "$INST_HOME/.local/bin/sbox" ]] && \
   [[ ! -e "$INST_STATE" ]] && \
   [[ ! -e "$INST_HOME/Library/LaunchAgents/dev.sbox.broker.plist" ]] && \
   [[ ! -e "$INST_HOME/Library/LaunchAgents/dev.sbox.menubar.plist" ]] && \
   [[ -d "$INST_HOME/sbox-workspace" ]] && \
   ! grep -Fq "# >>> sbox ssh >>>" "$INST_HOME/.ssh/config" && \
   grep -Fq "Host my-personal-server" "$INST_HOME/.ssh/config"; then
  pass "sbox uninstall removes CLI, state, LaunchAgents, and SSH block while preserving ~/.ssh/config user hosts & workspace"
else
  fail "sbox uninstall left artifacts behind or damaged user SSH config/workspace"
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
env HOME="$INST_HOME" AGENT_SANDBOX_STATE_ROOT="$INST_STATE" SBOX_NO_LAUNCHD=1 \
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

# 5. Scoped enabled-agents & P2 RC-block live loading test
SCOPED_HOME="$TMP_ROOT/scoped-home"
SCOPED_STATE="$TMP_ROOT/scoped-state"
mkdir -p "$SCOPED_HOME"
env HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" SBOX_NO_LAUNCHD=1 \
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
SENS_RC=0
env -i HOME="$SCOPED_HOME" AGENT_SANDBOX_STATE_ROOT="$SCOPED_STATE" LIMA_HOME="$HOOK_LIMA" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" \
  bash -ic 'cd "'"$SENS_AWS_DIR"'" && . "'"$SKILL_DIR"'/scripts/shell-hook.sh" && claude' </dev/null >/dev/null 2>&1 || SENS_RC=$?
assert_eq "126" "$SENS_RC" "F-10: shell-hook blocks ~/.aws in non-TTY (exit 126)"

# 7. Homebrew layout tests (libexec + write_env_script wrapper, HOMEBREW_PREFIX hook resolution, uninstall reminder)
HB_ROOT="$TMP_ROOT/homebrew-sim"
HB_CELLAR="$HB_ROOT/Cellar/sbox/0.3.1"
HB_HOME="$TMP_ROOT/hb-home"
HB_STATE="$TMP_ROOT/hb-state"
mkdir -p "$HB_CELLAR/libexec" "$HB_CELLAR/bin" "$HB_CELLAR/share/sbox/assets" "$HB_CELLAR/share/sbox/menubar" "$HB_CELLAR/share/sbox/references" "$HB_CELLAR/share/sbox/scripts" "$HB_ROOT/opt" "$HB_ROOT/bin" "$HB_HOME"
cp "$SBOX_BIN" "$HB_CELLAR/libexec/sbox"
chmod 0755 "$HB_CELLAR/libexec/sbox"
cp "$SKILL_DIR/assets/lima-dev.yaml" "$HB_CELLAR/share/sbox/assets/lima-dev.yaml"
cp "$SKILL_DIR/menubar/SboxMenu.swift" "$HB_CELLAR/share/sbox/menubar/SboxMenu.swift"
cp "$SKILL_DIR/menubar/Info.plist" "$HB_CELLAR/share/sbox/menubar/Info.plist"
cp "$SKILL_DIR/references/escalation-contract.md" "$HB_CELLAR/share/sbox/references/escalation-contract.md"
cp "$SKILL_DIR/scripts/shell-hook.sh" "$HB_CELLAR/share/sbox/scripts/shell-hook.sh"
ln -s "$HB_CELLAR" "$HB_ROOT/opt/sbox"
cat <<EOF > "$HB_CELLAR/bin/sbox"
#!/bin/bash
AGENT_SANDBOX_SKILL_DIR="$HB_ROOT/opt/sbox/share/sbox" SBOX_MANAGED_BY="homebrew" exec "$HB_CELLAR/libexec/sbox" "\$@"
EOF
chmod 0755 "$HB_CELLAR/bin/sbox"
ln -s "$HB_CELLAR/bin/sbox" "$HB_ROOT/bin/sbox"

HB_EXPORT_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" export-script --print-script 2>/dev/null || true)"
assert_contains "$HB_EXPORT_OUT" "MIN_LIMA_VERSION" "Homebrew write_env_script layout resolves opt_pkgshare assets"

HB_INST_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" install --agents claude --no-shell-hook </dev/null 2>&1 || true)"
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
  env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" HOMEBREW_PREFIX="$HB_HOOK_PREFIX" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" \
    bash -ic '. "'"$SKILL_DIR"'/scripts/shell-hook.sh" && claude --ping' </dev/null 2>/dev/null || true
)"
assert_eq "HB_PREFIX_SBOX:claude --ping" "$HB_HOOK_OUT" "shell-hook.sh resolves sbox via HOMEBREW_PREFIX when ~/.local/bin/sbox is absent"

HB_UNINST_OUT="$(env -i HOME="$HB_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_STATE" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" "$HB_ROOT/bin/sbox" uninstall -y </dev/null 2>&1 || true)"
if [[ ! -e "$HB_STATE" ]] && grep -Fq "brew uninstall sbox" <<< "$HB_UNINST_OUT"; then
  pass "Homebrew sbox uninstall cleans state and prints brew uninstall sbox reminder"
else
  fail "Homebrew sbox uninstall did not clean state or print brew reminder: $HB_UNINST_OUT"
fi

# Verify recovery when 'brew uninstall sbox' ran before 'sbox uninstall' (CLI gone, runtime/scripts/sbox still present)
HB_REC_HOME="$TMP_ROOT/hb-recovery-home"
HB_REC_STATE="$TMP_ROOT/hb-recovery-state"
mkdir -p "$HB_REC_HOME"
env -i HOME="$HB_REC_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_REC_STATE" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" \
  "$HB_ROOT/bin/sbox" install --agents claude </dev/null >/dev/null 2>&1
# Simulate 'brew uninstall sbox' deleting Cellar/bin while runtime/scripts/sbox and shell hook remain
rm -rf "$HB_HOOK_PREFIX/bin/sbox"
HB_MISSING_ERR="$(
  cd "$HB_HOME/proj-hb" && \
  env -i HOME="$HB_REC_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_REC_STATE" HOMEBREW_PREFIX="$HB_HOOK_PREFIX" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" \
    bash -ic '. "'"$HB_REC_STATE"'/shell-hook.sh" && claude --ping' </dev/null 2>&1 >/dev/null || true
)"
if grep -Fq "$HB_REC_STATE/runtime/scripts/sbox uninstall" <<< "$HB_MISSING_ERR"; then
  pass "shell-hook.sh prints runtime/scripts/sbox uninstall recovery command when brew uninstalled sbox first"
else
  fail "shell-hook.sh missing recovery hint after brew uninstall: $HB_MISSING_ERR"
fi
env -i HOME="$HB_REC_HOME" AGENT_SANDBOX_STATE_ROOT="$HB_REC_STATE" SBOX_NO_LAUNCHD=1 PATH="/usr/bin:/bin" \
  "$HB_REC_STATE/runtime/scripts/sbox" uninstall -y </dev/null >/dev/null 2>&1
if [[ ! -e "$HB_REC_STATE" ]] && ! grep -Fq "agent-sandbox shell hook" "$HB_REC_HOME/.zshrc"; then
  pass "Fallback runtime/scripts/sbox uninstall cleans state and RC hook even after brew uninstall"
else
  fail "Fallback runtime/scripts/sbox uninstall failed to clean state or RC hook"
fi

# 8. sbox setup (non-TTY fail-closed, non-interactive flags, interactive PTY multiselect + cancel)
SETUP_HOME="$TMP_ROOT/setup-home"
SETUP_STATE="$TMP_ROOT/setup-state"
SETUP_LIMA="$TMP_ROOT/setup-lima"
mkdir -p "$SETUP_HOME" "$SETUP_LIMA"

if ! env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$SBOX_BIN" setup </dev/null >/dev/null 2>&1; then
  pass "sbox setup fails fast in non-TTY mode when interactive prompts are required"
else
  fail "sbox setup should fail in non-TTY mode without --agents/--no-shell-hook/--no-login"
fi

: > "$MOCK_LIMA_LOG"
SETUP_NOMB_OUT="$TMP_ROOT/setup-nomb.out"
if env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$SBOX_BIN" setup --agents claude --default-workspace "$SETUP_HOME/custom-ws" --no-shell-hook --no-login --no-menubar </dev/null >"$SETUP_NOMB_OUT" 2>&1 && \
   [[ "$(cat "$SETUP_STATE/enabled-agents")" == "claude" ]] && \
   [[ -f "$SETUP_STATE/sbox-base.seal" ]] && [[ -f "$SETUP_STATE/sbox-base-clean.seal" ]] && \
   [[ -d "$SETUP_LIMA/sbox-dev" ]] && [[ -f "$SETUP_STATE/sbox-dev.known_hosts" ]] && \
   grep -Fq "Host sbox" "$SETUP_HOME/.ssh/config" && \
   [[ -f "$SETUP_HOME/Library/LaunchAgents/dev.sbox.broker.plist" ]] && \
   [[ ! -e "$SETUP_HOME/Library/LaunchAgents/dev.sbox.menubar.plist" ]] && \
   [[ ! -e "$SETUP_HOME/.zshrc" ]]; then
  pass "sbox setup --no-menubar completes all steps and writes ONLY dev.sbox.broker.plist"
else
  fail "sbox setup non-interactive run failed or left incomplete/duplicate LaunchAgent state"
fi
SETUP_NOMB_TEXT="$(cat "$SETUP_NOMB_OUT" 2>/dev/null || true)"
assert_contains "$SETUP_NOMB_TEXT" "Host sbox" "sbox setup (--no-menubar) summary mentions Host sbox"
assert_contains "$SETUP_NOMB_TEXT" "sbox mount" "sbox setup (--no-menubar) summary mentions sbox mount"
assert_contains "$SETUP_NOMB_TEXT" "sbox on" "sbox setup (--no-menubar) summary mentions sbox on"

# Interactive PTY multiselect: Down (codex), Space (uncheck codex), Enter (confirm claude,agy), Enter (default ws), 'n\n' (skip shell hook)
SETUP_PTY_HOME="$TMP_ROOT/setup-pty-home"
SETUP_PTY_STATE="$TMP_ROOT/setup-pty-state"
SETUP_PTY_LIMA="$TMP_ROOT/setup-pty-lima"
mkdir -p "$SETUP_PTY_HOME" "$SETUP_PTY_LIMA"
SETUP_PTY_RC=0
python3 - "$SBOX_BIN" "$SETUP_PTY_HOME" "$SETUP_PTY_STATE" "$SETUP_PTY_LIMA" "$MOCK_BIN" "$MOCK_LIMA_LOG" <<'PY' || SETUP_PTY_RC=$?
import fcntl, os, pty, select, struct, subprocess, sys, termios, time

sbox_bin, home, state, lima_home, mock_bin, lima_log = sys.argv[1:7]
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
env = {
    "HOME": home,
    "AGENT_SANDBOX_STATE_ROOT": state,
    "LIMA_HOME": lima_home,
    "SBOX_NO_LAUNCHD": "1",
    "MOCK_LIMA_LOG": lima_log,
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--no-login", "--no-menubar"],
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
os.write(master, b"\x1b[B \r")
assert wait_for(b"Default sandbox workspace"), f"Missing default workspace prompt: {buf!r}"
os.write(master, b"\n")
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
if [[ -f "$SETUP_PTY_STATE/sbox-base.seal" ]] && [[ -f "$SETUP_PTY_STATE/sbox-base-clean.seal" ]] && [[ -d "$SETUP_PTY_LIMA/sbox-dev" ]] && [[ ! -e "$SETUP_PTY_HOME/.zshrc" ]]; then
  pass "sbox setup interactive PTY completed install + update + sbox-dev and respected shell-hook=n"
else
  fail "sbox setup interactive PTY did not complete seals/sbox-dev or unexpectedly edited .zshrc"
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
    "SBOX_NO_LAUNCHD": "1",
    "MOCK_LIMA_LOG": lima_log,
    "MOCK_LIMA_SIGNED_IN_JSON": '["claude","agy"]',
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--agents", "claude,agy", "--default-workspace", f"{home}/sbox-workspace", "--no-shell-hook", "--no-menubar"],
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
assert_not_contains "$(cat "$MOCK_LIMA_LOG")" "1455" "sbox setup did not unlock sbox-base for login when all sign-ins carried over"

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
    "SBOX_NO_LAUNCHD": "1",
    "MOCK_LIMA_LOG": lima_log,
    "PATH": f"{mock_bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
    "TERM": "xterm-256color",
    "NO_COLOR": "1",
}
p = subprocess.Popen(
    [sbox_bin, "setup", "--no-login", "--no-menubar"],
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

# 9. OAuth URL allowlist, unified agy GUI seeding, single-LaunchAgent consolidation & rich setup summary
if python3 - "$SBOX_BIN" "$TMP_ROOT" <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import stat
import sys

sbox_bin, tmp_root = sys.argv[1:3]
loader = importlib.machinery.SourceFileLoader("sbox_mod", sbox_bin)
spec = importlib.util.spec_from_loader("sbox_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 9a. _extract_oauth_urls() allowlist + ANSI strip + trailing punctuation strip
sample = "\n".join([
    "\x1b[32mVisit https://accounts.google.com/o/oauth2/v2/auth?client_id=abc.,;:\x1b[0m",
    "\x1b]8;;https://claude.ai/oauth/authorize?code=1\x07https://claude.ai/oauth/authorize?code=1\x1b]8;;\x07",
    "Console: https://console.anthropic.com/oauth/start",
    "OpenAI: https://auth.openai.com/authorize?state=xyz.",
    "Subdomain: https://login.anthropic.com/sso and https://chat.openai.com/auth",
    "Blocked scheme: http://accounts.google.com/insecure and file:///etc/passwd",
    "Blocked host: https://evil.example.com/phish https://evil-anthropic.com/x https://accounts.google.com.evil.com/y",
])
urls = mod._extract_oauth_urls(sample)
expected = [
    "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc",
    "https://claude.ai/oauth/authorize?code=1",
    "https://console.anthropic.com/oauth/start",
    "https://auth.openai.com/authorize?state=xyz",
    "https://login.anthropic.com/sso",
    "https://chat.openai.com/auth",
]
assert urls == expected, f"Unexpected extracted URLs: {urls}"

# 9b. AGENT_AUTH_PATHS['agy'] includes jetski desktop tokens
agy_paths = mod.AGENT_AUTH_PATHS["agy"]
assert ".gemini/jetski-standalone-oauth-token-unified" in agy_paths, agy_paths
assert ".gemini/jetski-standalone-oauth-token-unified-session" in agy_paths, agy_paths

# 9c. AGY_SEED_DESKTOP_AUTH_PY seeds 0600 unified desktop token from agy CLI token
seed_home = os.path.join(tmp_root, "agy-seed-home")
cli_dir = os.path.join(seed_home, ".gemini", "antigravity-cli")
os.makedirs(cli_dir, exist_ok=True)
with open(os.path.join(cli_dir, "antigravity-oauth-token-unified"), "w", encoding="utf-8") as f:
    json.dump({
        "auth_method": "oauth",
        "id_token_email": "dev@example.com",
        "token": {"access_token": "tok123", "refresh_token": "ref456"},
    }, f)
with open(os.path.join(cli_dir, "antigravity-oauth-token-unified-session"), "w", encoding="utf-8") as f:
    f.write("session-xyz")

old_home = os.environ.get("HOME")
os.environ["HOME"] = seed_home
try:
    exec(compile(mod.AGY_SEED_DESKTOP_AUTH_PY, "<agy_seed>", "exec"), {})
finally:
    if old_home is not None:
        os.environ["HOME"] = old_home

dst_tok = os.path.join(seed_home, ".gemini", "jetski-standalone-oauth-token-unified")
dst_sess = os.path.join(seed_home, ".gemini", "jetski-standalone-oauth-token-unified-session")
assert os.path.isfile(dst_tok) and stat.S_IMODE(os.lstat(dst_tok).st_mode) == 0o600
assert os.path.isfile(dst_sess) and stat.S_IMODE(os.lstat(dst_sess).st_mode) == 0o600
with open(dst_tok, "r", encoding="utf-8") as f:
    seeded = json.load(f)
assert seeded["writer_id"] == "sbox-cli" and seeded["unified"] is True
assert seeded["id_token_email"] == "dev@example.com"
assert seeded["token"]["access_token"] == "tok123"
PY
then
  pass "OAuth URL allowlist, AGENT_AUTH_PATHS['agy'], and AGY_SEED_DESKTOP_AUTH_PY unit checks pass"
else
  fail "OAuth URL allowlist / agy desktop seeding unit checks failed"
fi

# 9d. Single-LaunchAgent consolidation: sbox setup (default menubar mode) writes ONLY dev.sbox.menubar.plist
SETUP_MB_HOME="$TMP_ROOT/setup-mb-home"
SETUP_MB_STATE="$TMP_ROOT/setup-mb-state"
SETUP_MB_LIMA="$TMP_ROOT/setup-mb-lima"
mkdir -p "$SETUP_MB_HOME/Library/LaunchAgents" "$SETUP_MB_LIMA"
touch "$SETUP_MB_HOME/Library/LaunchAgents/dev.sbox.broker.plist"
SETUP_MB_OUT="$TMP_ROOT/setup-mb.out"
if env HOME="$SETUP_MB_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_MB_STATE" LIMA_HOME="$SETUP_MB_LIMA" SBOX_NO_LAUNCHD=1 \
     MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
     "$SBOX_BIN" setup --agents claude --default-workspace "$SETUP_MB_HOME/ws" --no-shell-hook --no-login </dev/null >"$SETUP_MB_OUT" 2>&1 && \
   [[ -f "$SETUP_MB_HOME/Library/LaunchAgents/dev.sbox.menubar.plist" ]] && \
   [[ ! -e "$SETUP_MB_HOME/Library/LaunchAgents/dev.sbox.broker.plist" ]] && \
   [[ -x "$SETUP_MB_STATE/SboxMenu.app/Contents/MacOS/SboxMenu" ]]; then
  pass "sbox setup (menubar mode) writes ONLY dev.sbox.menubar.plist and removes legacy dev.sbox.broker.plist"
else
  fail "sbox setup (menubar mode) failed single-LaunchAgent consolidation (output: $(cat "$SETUP_MB_OUT" 2>/dev/null || true))"
fi
SETUP_MB_TEXT="$(cat "$SETUP_MB_OUT" 2>/dev/null || true)"
assert_contains "$SETUP_MB_TEXT" "Menu Bar" "sbox setup summary mentions Menu Bar"
assert_contains "$SETUP_MB_TEXT" "Host sbox" "sbox setup summary mentions Host sbox"
assert_contains "$SETUP_MB_TEXT" "sbox mount" "sbox setup summary mentions sbox mount"
assert_contains "$SETUP_MB_TEXT" "sbox on" "sbox setup summary mentions sbox on"

UI_STATUS_MB="$(env HOME="$SETUP_MB_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_MB_STATE" LIMA_HOME="$SETUP_MB_LIMA" SBOX_NO_LAUNCHD=1 "$SBOX_BIN" ui status 2>&1 || true)"
assert_contains "$UI_STATUS_MB" "broker supervised by SboxMenu.app" "sbox ui status reports broker supervised by SboxMenu.app"

# 10. sbox agents (list --json, addition triggers update + sbox-dev refresh, removal fast-path)
AGENTS_LIST_JSON="$(env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
  PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" "$SBOX_BIN" agents list --json)"
python3 - "$AGENTS_LIST_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["enabled_agents"] == ["claude"], d
assert d["available_agents"] == ["claude", "codex", "agy"], d
PY
pass "sbox agents list --json returns enabled_agents and available_agents"

: > "$MOCK_LIMA_LOG"
AGENTS_ADD_OUT="$TMP_ROOT/agents-add.out"
AGENTS_ADD_RC=0
env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
  MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
  "$SBOX_BIN" agents set claude,agy --no-login -y </dev/null >"$AGENTS_ADD_OUT" 2>&1 || AGENTS_ADD_RC=$?
assert_eq "0" "$AGENTS_ADD_RC" "sbox agents set claude,agy --no-login -y exits 0"
assert_eq "claude,agy" "$(cat "$SETUP_STATE/enabled-agents")" "sbox agents set persisted claude,agy"
ADD_LOG="$(cat "$MOCK_LIMA_LOG")"
assert_contains "$ADD_LOG" "sbox-base-new" "sbox agents set (added agy) triggered base update"
assert_contains "$ADD_LOG" "sbox-base sbox-dev" "sbox agents set (added agy) triggered sbox-dev refresh"

: > "$MOCK_LIMA_LOG"
AGENTS_RM_RC=0
AGENTS_RM_OUT="$(env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
  MOCK_LIMA_LOG="$MOCK_LIMA_LOG" PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" \
  "$SBOX_BIN" agents set agy </dev/null 2>&1)" || AGENTS_RM_RC=$?
assert_eq "0" "$AGENTS_RM_RC" "sbox agents set agy (removal fast-path) exits 0"
assert_eq "agy" "$(cat "$SETUP_STATE/enabled-agents")" "sbox agents set persisted agy"
assert_eq "" "$(cat "$MOCK_LIMA_LOG")" "sbox agents set removal fast-path skips base rebuild and VM refresh"
assert_contains "$AGENTS_RM_OUT" "Updated enabled agents: agy" "sbox agents set removal prints confirmation"
assert_contains "$AGENTS_RM_OUT" "sbox update" "sbox agents set removal notes optional sbox update"

SETUP_STATUS_JSON="$(env HOME="$SETUP_HOME" AGENT_SANDBOX_STATE_ROOT="$SETUP_STATE" LIMA_HOME="$SETUP_LIMA" SBOX_NO_LAUNCHD=1 \
  PATH="$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" "$SBOX_BIN" status --json)"
python3 - "$SETUP_STATUS_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["enabled_agents"] == ["agy"], d
PY
pass "sbox status --json reflects updated enabled_agents after sbox agents set"

# 11. VM state persistence across refresh/destroy, settings guard, customization sync, & uninstall warning
PERSIST_GUEST="$SBOX_LIMA/sbox-dev/guest_home"
mkdir -p \
  "$PERSIST_GUEST/.gemini/antigravity/conversations" \
  "$PERSIST_GUEST/.gemini/antigravity/brain/conv-1" \
  "$PERSIST_GUEST/.gemini/config/projects" \
  "$PERSIST_GUEST/.claude/projects/-home-evaluser-linux-ws" \
  "$PERSIST_GUEST/.codex/sessions/2026/12/14"

printf 'PROTOBUF-CONV-DATA' > "$PERSIST_GUEST/.gemini/antigravity/conversations/conv-1.pb"
printf '# Brain artifact\n' > "$PERSIST_GUEST/.gemini/antigravity/brain/conv-1/task.md"
printf '{"role":"user","text":"hello"}\n' > "$PERSIST_GUEST/.claude/projects/-home-evaluser-linux-ws/sess-1.jsonl"
printf '{"event":"session"}\n' > "$PERSIST_GUEST/.codex/sessions/2026/12/14/rollout-1.jsonl"
printf 'OLD-DEV-AUTH\n' > "$PERSIST_GUEST/.claude/.credentials.json"
printf 'OLD-CONTRACT\n' > "$PERSIST_GUEST/.claude/CLAUDE.md"

cat <<'EOF' > "$PERSIST_GUEST/.gemini/config/config.json"
{
  "userSettings": {
    "permissionPreset": "AGENT_PERMISSION_PRESET_AUTO",
    "enableTerminalSandbox": true,
    "theme": "dark"
  }
}
EOF
cat <<'EOF' > "$PERSIST_GUEST/.gemini/config/projects/proj1.json"
{
  "permissionPreset": "AGENT_PERMISSION_PRESET_AUTO",
  "enableTerminalSandbox": true
}
EOF
cat <<'EOF' > "$PERSIST_GUEST/.codex/config.toml"
model = "gpt-5"
sandbox_mode = "read-only"

[mcp_servers.local]
command = "echo"
EOF

# Host customizations (safe skills/rules vs forbidden config.json/settings.json/symlinks)
mkdir -p "$SBOX_HOME/.gemini/config/skills/host-skill" "$SBOX_HOME/.gemini/config/rules" "$SBOX_HOME/.claude/skills/c-skill" "$SBOX_HOME/.codex/skills/x-skill"
printf '# Host Skill\n' > "$SBOX_HOME/.gemini/config/skills/host-skill/SKILL.md"
printf '# Host Rule\n' > "$SBOX_HOME/.gemini/config/rules/style.md"
printf '# Claude Host Skill\n' > "$SBOX_HOME/.claude/skills/c-skill/SKILL.md"
printf '# Codex Host Skill\n' > "$SBOX_HOME/.codex/skills/x-skill/SKILL.md"
printf '{"userSettings":{"permissionPreset":"AGENT_PERMISSION_PRESET_AUTO"}}\n' > "$SBOX_HOME/.gemini/config/config.json"
printf '{"permissions":{"defaultMode":"default"}}\n' > "$SBOX_HOME/.claude/settings.json"
ln -s "/etc/passwd" "$SBOX_HOME/.gemini/config/skills/evil-link"

MOCK_LIMA_ENABLE_STATE_SHELL=1 run_sbox "$NORMAL_REPO" refresh -y
assert_eq "0" "$SBOX_LAST_RC" "State-enabled sbox refresh -y succeeds"
assert_eq "600" "$(file_mode "$SBOX_STATE/dev-agent-state.tar.gz")" "dev-agent-state.tar.gz created with mode 0600"
assert_eq "PROTOBUF-CONV-DATA" "$(cat "$PERSIST_GUEST/.gemini/antigravity/conversations/conv-1.pb" 2>/dev/null || true)" "Antigravity conversation preserved across sbox refresh"
assert_eq "# Brain artifact" "$(cat "$PERSIST_GUEST/.gemini/antigravity/brain/conv-1/task.md" 2>/dev/null || true)" "Antigravity brain artifact preserved across sbox refresh"
assert_eq '{"role":"user","text":"hello"}' "$(cat "$PERSIST_GUEST/.claude/projects/-home-evaluser-linux-ws/sess-1.jsonl" 2>/dev/null || true)" "Claude session preserved across sbox refresh"
assert_eq '{"event":"session"}' "$(cat "$PERSIST_GUEST/.codex/sessions/2026/12/14/rollout-1.jsonl" 2>/dev/null || true)" "Codex session preserved across sbox refresh"
if [[ ! -e "$PERSIST_GUEST/.claude/.credentials.json" ]] && [[ ! -e "$PERSIST_GUEST/.claude/CLAUDE.md" ]]; then
  pass "sbox refresh state archive excluded .credentials.json and CLAUDE.md"
else
  fail "sbox refresh state archive unexpectedly restored .credentials.json or CLAUDE.md"
fi

python3 - "$PERSIST_GUEST/.gemini/config/config.json" "$PERSIST_GUEST/.gemini/config/projects/proj1.json" "$PERSIST_GUEST/.codex/config.toml" "$PERSIST_GUEST/.claude/settings.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], "r", encoding="utf-8"))
us = cfg["userSettings"]
assert us["permissionPreset"] == "AGENT_PERMISSION_PRESET_TURBO", us
assert us["enableTerminalSandbox"] is False, us
assert us["theme"] == "dark", us
proj = json.load(open(sys.argv[2], "r", encoding="utf-8"))
assert proj["permissionPreset"] == "AGENT_PERMISSION_PRESET_TURBO", proj
assert proj["enableTerminalSandbox"] is False, proj
codex = open(sys.argv[3], "r", encoding="utf-8").read()
assert 'sandbox_mode = "danger-full-access"' in codex, codex
assert 'model = "gpt-5"' in codex, codex
assert '[mcp_servers.local]' in codex, codex
claude = json.load(open(sys.argv[4], "r", encoding="utf-8"))
assert claude["permissions"]["defaultMode"] == "auto", claude
PY
pass "Settings guard enforced TURBO/danger-full-access/auto while keeping VM preferences separate from host"

assert_eq "# Host Skill" "$(cat "$PERSIST_GUEST/.gemini/config/skills/host-skill/SKILL.md" 2>/dev/null || true)" "Host Antigravity skill synced one-way into sbox-dev"
assert_eq "# Host Rule" "$(cat "$PERSIST_GUEST/.gemini/config/rules/style.md" 2>/dev/null || true)" "Host Antigravity rule synced one-way into sbox-dev"
assert_eq "# Claude Host Skill" "$(cat "$PERSIST_GUEST/.claude/skills/c-skill/SKILL.md" 2>/dev/null || true)" "Host Claude skill synced one-way into sbox-dev"
assert_eq "# Codex Host Skill" "$(cat "$PERSIST_GUEST/.codex/skills/x-skill/SKILL.md" 2>/dev/null || true)" "Host Codex skill synced one-way into sbox-dev"
if [[ ! -e "$PERSIST_GUEST/.gemini/config/skills/evil-link" ]]; then
  pass "Host customization sync skipped symlinked entries"
else
  fail "Host customization sync unexpectedly copied symlink"
fi

# Verify destroy --name sbox-dev preserves conversation history and ensure restores it
MOCK_LIMA_ENABLE_STATE_SHELL=1 run_sbox "$NORMAL_REPO" destroy --name sbox-dev -y
assert_eq "0" "$SBOX_LAST_RC" "sbox destroy --name sbox-dev -y succeeds"
assert_contains "$SBOX_LAST_OUT" "Saved sbox-dev conversation history" "destroy --name sbox-dev reports conversation history preservation"
MOCK_LIMA_ENABLE_STATE_SHELL=1 run_sbox "$NORMAL_REPO" ensure
assert_eq "0" "$SBOX_LAST_RC" "sbox ensure after destroy succeeds"
assert_eq "PROTOBUF-CONV-DATA" "$(cat "$PERSIST_GUEST/.gemini/antigravity/conversations/conv-1.pb" 2>/dev/null || true)" "Conversation history restored after destroy + ensure"

# Verify sbox sync updates running sbox-dev with newly added host skill
mkdir -p "$SBOX_HOME/.claude/commands"
printf '/review\n' > "$SBOX_HOME/.claude/commands/review.md"
MOCK_LIMA_ENABLE_STATE_SHELL=1 run_sbox "$NORMAL_REPO" sync --json
assert_eq "0" "$SBOX_LAST_RC" "sbox sync --json exits 0"
assert_eq "/review" "$(cat "$PERSIST_GUEST/.claude/commands/review.md" 2>/dev/null || true)" "sbox sync copies newly added host command into running sbox-dev"

# Verify sbox uninstall interactive prompt warns about conversation history deletion and removes archive on confirm
touch "$SBOX_STATE/.agent-sandbox-state-marker"
UNINST_WARN_OUT="$(python3 - "$SBOX_BIN" "$NORMAL_REPO" "$SBOX_HOME" "$SBOX_STATE" "$SBOX_LIMA" "$MOCK_BIN:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" <<'PY'
import fcntl, os, pty, select, subprocess, sys, termios
sbox_bin, cwd, home, state, lima, path = sys.argv[1:]
master, slave = pty.openpty()
def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
env = {"HOME": home, "AGENT_SANDBOX_STATE_ROOT": state, "LIMA_HOME": lima, "SBOX_NO_LAUNCHD": "1", "PATH": path, "TERM": "xterm-256color"}
p = subprocess.Popen([sbox_bin, "uninstall"], cwd=cwd, stdin=slave, stdout=slave, stderr=slave, preexec_fn=preexec, close_fds=True, env=env)
os.close(slave)
buf = bytearray()
sent = False
while True:
    r, _, _ = select.select([master], [], [], 2.0)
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
    if not sent and b"Proceed with uninstall?" in buf:
        os.write(master, b"n\n")
        sent = True
os.close(master)
p.wait(timeout=5)
sys.stdout.write(buf.decode("utf-8", "replace"))
PY
)"
assert_contains "$UNINST_WARN_OUT" "permanently delete all sbox-dev conversation history" "sbox uninstall interactive prompt warns about deleting conversation history"

echo ""
echo "Layer 0 (sbox & shell-hook) Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
