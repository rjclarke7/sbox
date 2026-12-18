#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Live Lima VM Evals for v0.3.0 two-mode sbox lifecycle:
#   - sbox update (seals sbox-base and sbox-base-clean)
#   - shared sbox-dev with default_workspace + scattered mount + host-mirrored guest $HOME bind mounts
#   - guest sshd -T hardening & pre-seeded remote IDE settings
#   - live sbox _broker (SSH auto-wake via managed ~/.ssh/config, port forwards, sbox off/on)
#   - sbox refresh -y desktop token preservation & --clean-auth
#   - --strict mode unchanged (single RO mount, no mirror service, zero credentials, export-patch)
# Pure shell/Python, zero LLM calls, Bash 3.2 compatible.
# Host isolation: uses isolated HOME, AGENT_SANDBOX_STATE_ROOT, short /tmp LIMA_HOME, and SBOX_NO_LAUNCHD=1.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SBOX_BIN="$REPO_ROOT/skills/agent-sandbox-bootstrap/scripts/sbox"

TMP_LIMA="$(mktemp -d /tmp/asb-l1-XXXXXX)"
TMP_ROOT="$(mktemp -d /tmp/asb-l1-ws-XXXXXX)"
TMP_HOME="$TMP_ROOT/home"
TMP_STATE="$TMP_ROOT/state"
DEFAULT_WS="$TMP_HOME/sbox-workspace"
SCATTERED_WS="$TMP_HOME/scattered/project-alpha"
mkdir -p "$TMP_HOME/.ssh" "$TMP_STATE" "$DEFAULT_WS" "$SCATTERED_WS"
chmod 0700 "$TMP_HOME/.ssh" "$TMP_STATE"

FWD_PID=""
GUEST_SRV_PID=""
BROKER_PID=""

cleanup() {
  if [[ -n "$FWD_PID" ]]; then
    kill "$FWD_PID" 2>/dev/null || true
    wait "$FWD_PID" 2>/dev/null || true
  fi
  if [[ -n "$GUEST_SRV_PID" ]]; then
    kill "$GUEST_SRV_PID" 2>/dev/null || true
    wait "$GUEST_SRV_PID" 2>/dev/null || true
  fi
  if [[ -n "$BROKER_PID" ]]; then
    kill -TERM "$BROKER_PID" 2>/dev/null || true
    wait "$BROKER_PID" 2>/dev/null || true
  fi
  if command -v limactl >/dev/null 2>&1 && [[ -d "$TMP_LIMA" ]]; then
    local vm_names
    vm_names="$(
      LIMA_HOME="$TMP_LIMA" limactl list --format '{"name":{{json .Name}},"status":{{json .Status}}}' 2>/dev/null | python3 -c '
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        obj = json.loads(line)
        n = obj.get("name") or obj.get("Name") or ""
        if n:
            print(n)
    except Exception:
        pass
' 2>/dev/null || true
    )"
    local vm
    for vm in $vm_names; do
      LIMA_HOME="$TMP_LIMA" limactl stop "$vm" >/dev/null 2>&1 || true
      LIMA_HOME="$TMP_LIMA" limactl delete --force "$vm" >/dev/null 2>&1 || true
    done
    for d in "$TMP_LIMA"/*; do
      [[ -d "$d" ]] || continue
      vm="$(basename "$d")"
      [[ "$vm" == _* ]] && continue
      LIMA_HOME="$TMP_LIMA" limactl stop "$vm" >/dev/null 2>&1 || true
      LIMA_HOME="$TMP_LIMA" limactl delete --force "$vm" >/dev/null 2>&1 || true
    done
  fi
  rm -rf "$TMP_LIMA" "$TMP_ROOT"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  [PASS] $*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "  [FAIL] $*" >&2; }

run_sbox_in() {
  local cwd="$1"
  shift
  (
    cd "$cwd"
    HOME="$TMP_HOME" AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" SBOX_NO_LAUNCHD=1 \
      SBOX_SUDO_TIMEOUT="${SBOX_SUDO_TIMEOUT:-10}" "$SBOX_BIN" "$@" </dev/null
  )
}

run_sbox() {
  run_sbox_in "$SCATTERED_WS" "$@"
}

echo "=== Layer 1 Live sbox Evals (LIMA_HOME=$TMP_LIMA) ==="

# Initialize clean git repo in SCATTERED_WS
git -C "$SCATTERED_WS" init -q
git -C "$SCATTERED_WS" config user.email "eval@sandbox.local"
git -C "$SCATTERED_WS" config user.name "Sandbox Eval"
echo "seed-alpha" > "$SCATTERED_WS/README.md"
git -C "$SCATTERED_WS" add README.md
git -C "$SCATTERED_WS" commit -q -m "initial seed"
DEFAULT_WS_REAL="$(realpath "$DEFAULT_WS")"
SCATTERED_REAL="$(realpath "$SCATTERED_WS")"

# 1. sbox update -> sealed Stopped sbox-base and sbox-base-clean
if run_sbox update --no-login; then
  pass "sbox update completed"
else
  fail "sbox update failed"
fi

if [[ -f "$TMP_STATE/sbox-base.seal" ]] && [[ -f "$TMP_STATE/sbox-base-clean.seal" ]]; then
  pass "sbox-base.seal and sbox-base-clean.seal created"
else
  fail "sbox-base.seal or sbox-base-clean.seal missing"
fi

BASE_STATUS="$(
  LIMA_HOME="$TMP_LIMA" limactl list --format '{"name":{{json .Name}},"status":{{json .Status}}}' 2>/dev/null | python3 -c '
import json, sys
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    obj = json.loads(line)
    if (obj.get("name") or obj.get("Name")) == "sbox-base":
        print(obj.get("status") or obj.get("Status") or "")
        sys.exit(0)
' || true
)"
if [[ "$BASE_STATUS" == "Stopped" ]]; then
  pass "sbox-base status is Stopped after seal"
else
  fail "sbox-base status expected Stopped, got '$BASE_STATUS'"
fi

# 2. Configure default_workspace, ensure shared sbox-dev, and mount scattered dir
if run_sbox config --default-workspace "$DEFAULT_WS_REAL" >/dev/null && run_sbox ensure; then
  pass "sbox-dev created and started with default_workspace"
else
  fail "Failed to configure default_workspace or ensure sbox-dev"
fi

if run_sbox mount -- "$SCATTERED_REAL" --restart >/dev/null; then
  pass "Mounted second scattered dir into shared sbox-dev"
else
  fail "Failed to mount scattered dir into sbox-dev"
fi

if run_sbox verify sbox-dev --expected-mount "$DEFAULT_WS_REAL" --expected-mount "$SCATTERED_REAL" >/dev/null; then
  pass "sbox verify sbox-dev passed with both host and mirrored mounts"
else
  fail "sbox verify sbox-dev failed"
fi

if HOME="$TMP_HOME" LIMA_HOME="$TMP_LIMA" "$SCRIPT_DIR/test-security.sh" sbox-dev "$SCATTERED_REAL"; then
  pass "test-security.sh passed for multi-mount shared sbox-dev"
else
  fail "test-security.sh failed for shared sbox-dev"
fi

if LIMA_HOME="$TMP_LIMA" limactl shell --tty=false sbox-dev -- bash -euo pipefail -c '
  h_dw="$1"
  h_sc="$2"
  test -d "$h_dw" && test ! -L "$h_dw"
  test -d "$h_sc" && test ! -L "$h_sc"
  test -d "$HOME/sbox-workspace" && test ! -L "$HOME/sbox-workspace"
  test -d "$HOME/scattered/project-alpha" && test ! -L "$HOME/scattered/project-alpha"
  printf "mirrored-live-edit\n" > "$HOME/scattered/project-alpha/.live-sync-test.txt"
  test -f /etc/agent-sandbox-provisioned
  for tool in claude codex agy; do
    test -x "$HOME/.local/bin/$tool"
  done
  [[ "$(df -T /tmp | awk "NR==2 {print \$2}")" == "ext4" ]]
  [[ "$(stat -c "%a" /tmp)" == "1777" ]]
  apt_lists="$(find /var/lib/apt/lists -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d " ")"
  [[ "$apt_lists" -eq 0 ]]
' _ "$DEFAULT_WS_REAL" "$SCATTERED_REAL"; then
  pass "Both mounts exist at host paths & mirrored guest \$HOME real dirs (not symlinks)"
else
  fail "Guest host/mirror directory check failed in sbox-dev"
fi

if [[ -f "$SCATTERED_REAL/.live-sync-test.txt" ]] && grep -Fxq "mirrored-live-edit" "$SCATTERED_REAL/.live-sync-test.txt"; then
  pass "Live edit in mirrored guest ~/scattered/project-alpha synced to host"
  rm -f "$SCATTERED_REAL/.live-sync-test.txt"
else
  fail "Live edit in mirrored guest dir did not sync to host"
fi

# 2b. Guest sudo approval (this script signs as the Mac with the host approval key) and rootless Docker
APPROVAL_KEY="$TMP_STATE/approval/host_ed25519"
if [[ "$(stat -f %Lp "$APPROVAL_KEY" 2>/dev/null || stat -c %a "$APPROVAL_KEY" 2>/dev/null)" == "600" ]] && \
   [[ "$(stat -f %Lp "$TMP_STATE/approval" 2>/dev/null || stat -c %a "$TMP_STATE/approval" 2>/dev/null)" == "700" ]]; then
  pass "Host approval key exists (0600 in a 0700 dir)"
else
  fail "Host approval key missing or with loose permissions: $APPROVAL_KEY"
fi
if LIMA_HOME="$TMP_LIMA" "$SCRIPT_DIR/test-sudo-approval.sh" sbox-dev "$APPROVAL_KEY"; then
  pass "test-sudo-approval.sh passed for sbox-dev"
else
  fail "test-sudo-approval.sh failed for sbox-dev"
fi
# The Mac side for real: broker relay, sbox approvals/approve/deny on a pty, relay restart, no broker
CLI_BROKER_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
run_sbox config --broker-port "$CLI_BROKER_PORT" --no-restart >/dev/null
if HOME="$TMP_HOME" AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" SBOX_NO_LAUNCHD=1 \
   "$SCRIPT_DIR/test-sudo-approval.sh" sbox-dev "$APPROVAL_KEY" --cli "$SBOX_BIN"; then
  pass "sbox approvals/approve/deny and the broker relay work against sbox-dev"
else
  fail "sbox approvals/approve/deny or the broker relay failed against sbox-dev"
fi

# 2c. uid 0 passthrough: Lima's boot scripts (sudo -iu as root) and graceful stop work with the plugin,
#     and approval still works after a stop/start
if run_sbox stop >/dev/null && run_sbox ensure >/dev/null && \
   run_sbox verify sbox-dev --expected-mount "$DEFAULT_WS_REAL" --expected-mount "$SCATTERED_REAL" >/dev/null; then
  pass "Graceful stop and start of sbox-dev with the approval plugin (Lima boot scripts ran as root)"
else
  fail "sbox-dev stop/start or verify failed with the approval plugin"
fi
if LIMA_HOME="$TMP_LIMA" "$SCRIPT_DIR/test-sudo-approval.sh" sbox-dev "$APPROVAL_KEY" --quick; then
  pass "Guest sudo approval still works after stop/start"
else
  fail "Guest sudo approval failed after stop/start"
fi

# 2d. Mirror symlink race: a symlink planted where a mirror directory will be created is never followed
RACE_WS="$TMP_HOME/race/proj"
mkdir -p "$RACE_WS"
RACE_REAL="$(realpath "$RACE_WS")"
LIMA_HOME="$TMP_LIMA" limactl shell --tty=false sbox-dev -- bash -c 'ln -sfn /etc "$HOME/race"'
run_sbox mount -- "$RACE_REAL" --restart >/dev/null 2>&1 || true
if LIMA_HOME="$TMP_LIMA" limactl shell --tty=false sbox-dev -- bash -euo pipefail -c '
  [[ -L "$HOME/race" ]]
  [[ ! -e /etc/proj ]]
  ! findmnt -rn -o TARGET | grep -qE "^/etc(/|$)"
'; then
  pass "Mirror helper did not follow a planted symlink (no /etc/proj, no mount under /etc)"
else
  fail "Mirror helper followed a planted symlink"
fi
LIMA_HOME="$TMP_LIMA" limactl shell --tty=false sbox-dev -- bash -c 'rm -f "$HOME/race"' || true
if run_sbox unmount -- "$RACE_REAL" --restart >/dev/null && \
   run_sbox verify sbox-dev --expected-mount "$DEFAULT_WS_REAL" --expected-mount "$SCATTERED_REAL" >/dev/null; then
  pass "Removed the race mount; sbox-dev verifies again"
else
  fail "Could not restore sbox-dev after the mirror race test"
fi

# 3. Guest sshd -T hardening & pre-seeded remote IDE settings
if LIMA_HOME="$TMP_LIMA" limactl shell --tty=false sbox-dev -- bash -euo pipefail -c '
  sshd_t="$(socat -t 10 -u UNIX-CONNECT:/run/sbox-status.sock STDOUT | sed -n "/^--- sshd$/,/^--- end$/p")"
  for directive in \
    "allowtcpforwarding local" \
    "allowstreamlocalforwarding no" \
    "allowagentforwarding no" \
    "x11forwarding no" \
    "permittunnel no" \
    "maxsessions 20"; do
    grep -qxiF "$directive" <<< "$sshd_t" || {
      echo "Missing sshd -T directive: $directive" >&2
      exit 1
    }
  done
  grep -qiE "^subsystem[[:space:]]+sftp[[:space:]]+" <<< "$sshd_t"
  for ide_cfg in \
    "$HOME/.antigravity-server/data/Machine/settings.json" \
    "$HOME/.vscode-server/data/Machine/settings.json" \
    "$HOME/.cursor-server/data/Machine/settings.json"; do
    test -f "$ide_cfg"
    grep -Fq "\"git.terminalAuthentication\": false" "$ide_cfg"
    grep -Fq "\"remote.autoForwardPorts\": false" "$ide_cfg"
  done
  VSCODE_GIT_ASKPASS_NODE="/tmp/fake" bash -lc '\''[[ -z "${VSCODE_GIT_ASKPASS_NODE:-}" ]]'\''
'; then
  pass "Guest sshd -T hardening, pre-seeded IDE settings, and VSCODE_GIT_ASKPASS unset verified"
else
  fail "Guest sshd -T, pre-seeded IDE settings, or VSCODE_GIT_ASKPASS check failed"
fi

# 4. sbox list
LIST_OUT="$(run_sbox list)"
if grep -Fq "sbox-base" <<< "$LIST_OUT" && \
   grep -Fq "sbox-base-clean" <<< "$LIST_OUT" && \
   grep -Fq "sbox-dev" <<< "$LIST_OUT" && \
   grep -Fq "vm-dev (shared)" <<< "$LIST_OUT"; then
  pass "sbox list reports sbox-base, sbox-base-clean, and sbox-dev as vm-dev (shared)"
else
  fail "sbox list output missing expected entries: $LIST_OUT"
fi

# 5. Live sbox _broker --foreground: auto-wake via ssh Host sbox, forward, sbox off/on
BROKER_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
run_sbox config --broker-port "$BROKER_PORT" --no-restart >/dev/null

(
  cd "$SCATTERED_WS"
  exec env HOME="$TMP_HOME" AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" SBOX_NO_LAUNCHD=1 \
    "$SBOX_BIN" _broker --foreground
) >/dev/null 2>&1 &
BROKER_PID=$!

BROKER_SOCK_OK=0
for _ in $(seq 1 40); do
  if [[ -S "$TMP_STATE/broker.sock" ]]; then
    BROKER_SOCK_OK=1
    break
  fi
  sleep 0.15
done
if [[ "$BROKER_SOCK_OK" -eq 1 ]]; then
  pass "Live sbox _broker started with isolated broker.sock"
else
  fail "Live sbox _broker failed to create broker.sock"
fi

# 5a. sbox forward live TCP tunnel through broker
FREE_HOST_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
FWD_READY="/tmp/sbox-fwd-ready-$$"
run_sbox exec rm -f "$FWD_READY" >/dev/null 2>&1 || true

(
  cd "$SCATTERED_WS" && exec env HOME="$TMP_HOME" AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" SBOX_NO_LAUNCHD=1 \
    "$SBOX_BIN" exec python3 - "$FWD_READY" <<'PYEOF'
import http.server, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"sbox-forward-ok\n")
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", 18080), H) as srv:
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        f.write("ready\n")
    srv.timeout = 20
    srv.handle_request()
PYEOF
) >/dev/null 2>&1 &
GUEST_SRV_PID=$!

for _ in $(seq 1 30); do
  if run_sbox exec test -f "$FWD_READY" 2>/dev/null; then
    break
  fi
  sleep 0.25
done

(
  cd "$SCATTERED_WS" && exec env HOME="$TMP_HOME" AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" SBOX_NO_LAUNCHD=1 \
    "$SBOX_BIN" forward "${FREE_HOST_PORT}:18080"
) >/dev/null 2>&1 &
FWD_PID=$!

FWD_OK=0
for _ in $(seq 1 25); do
  fwd_resp="$(curl -fsS --max-time 2 "http://127.0.0.1:${FREE_HOST_PORT}" 2>/dev/null || true)"
  if grep -Fq "sbox-forward-ok" <<< "$fwd_resp"; then
    FWD_OK=1
    break
  fi
  sleep 0.3
done

kill "$FWD_PID" 2>/dev/null || true
wait "$FWD_PID" 2>/dev/null || true
FWD_PID=""
kill "$GUEST_SRV_PID" 2>/dev/null || true
wait "$GUEST_SRV_PID" 2>/dev/null || true
GUEST_SRV_PID=""

if [[ "$FWD_OK" -eq 1 ]]; then
  pass "sbox forward 18080 -> 127.0.0.1:${FREE_HOST_PORT} live TCP tunnel verified"
else
  fail "sbox forward live TCP tunnel failed"
fi

# 5b. Stop sbox-dev, then connect via managed ~/.ssh/config Host sbox -> auto-wakes sbox-dev
if run_sbox stop && run_sbox list | grep -E "sbox-dev[[:space:]]+vm-dev \(shared\)[[:space:]]+Stopped" >/dev/null; then
  pass "sbox stop transitioned sbox-dev to Stopped"
else
  fail "sbox stop failed to stop sbox-dev"
fi

SSH_OUT="$(ssh -F "$TMP_HOME/.ssh/config" -o BatchMode=yes sbox "echo BROKER_SSH_OK" 2>/dev/null || true)"
if grep -Fq "BROKER_SSH_OK" <<< "$SSH_OUT" && \
   run_sbox list | grep -E "sbox-dev[[:space:]]+vm-dev \(shared\)[[:space:]]+Running" >/dev/null; then
  pass "SSH to 'Host sbox' auto-woke Stopped sbox-dev via broker and executed remote command"
else
  fail "SSH auto-wake via broker failed (out='$SSH_OUT')"
fi

# 5c. sbox off stops sbox-dev and refuses new SSH connects; sbox on re-enables
if run_sbox off >/dev/null && \
   run_sbox list | grep -E "sbox-dev[[:space:]]+vm-dev \(shared\)[[:space:]]+Stopped" >/dev/null && \
   ! ssh -F "$TMP_HOME/.ssh/config" -o BatchMode=yes -o ConnectTimeout=5 sbox true >/dev/null 2>&1; then
  pass "sbox off stopped sbox-dev and broker refused new SSH connections"
else
  fail "sbox off did not stop sbox-dev or refuse SSH connections"
fi

if run_sbox on >/dev/null && run_sbox status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("enabled") is True else 1)'; then
  pass "sbox on re-enabled global sandboxing"
else
  fail "sbox on failed to re-enable"
fi

kill -TERM "$BROKER_PID" 2>/dev/null || true
wait "$BROKER_PID" 2>/dev/null || true
BROKER_PID=""

# 6. sbox refresh -y preserves desktop OAuth token safely (and --clean-auth omits it) + refreshes known_hosts
SYNTH_TOKEN="SYNTHETIC-JETSKI-OAUTH-TOKEN-$(date +%s)"
run_sbox exec bash -euo pipefail -c '
  mkdir -p "$HOME/.gemini"
  chmod 0700 "$HOME/.gemini"
  printf "%s" "$1" > "$HOME/.gemini/jetski-standalone-oauth-token-unified"
  chmod 0600 "$HOME/.gemini/jetski-standalone-oauth-token-unified"
' _ "$SYNTH_TOKEN"

rm -f "$TMP_STATE/sbox-dev.known_hosts"
if run_sbox refresh -y >/dev/null; then
  pass "sbox refresh -y on sbox-dev succeeded"
else
  fail "sbox refresh -y on sbox-dev failed"
fi

if [[ -f "$TMP_STATE/sbox-dev.known_hosts" ]] && \
   run_sbox exec bash -euo pipefail -c '
     [[ "$(cat "$HOME/.gemini/jetski-standalone-oauth-token-unified")" == "$1" ]]
     [[ "$(stat -c "%a" "$HOME/.gemini/jetski-standalone-oauth-token-unified")" == "600" ]]
   ' _ "$SYNTH_TOKEN"; then
  pass "sbox refresh -y preserved synthetic desktop token (0600) and refreshed sbox-dev.known_hosts"
else
  fail "sbox refresh -y lost synthetic desktop token or failed to refresh sbox-dev.known_hosts"
fi

if run_sbox refresh -y --clean-auth >/dev/null && \
   run_sbox exec bash -euo pipefail -c '[[ ! -e "$HOME/.gemini/jetski-standalone-oauth-token-unified" ]]'; then
  pass "sbox refresh -y --clean-auth omitted desktop token"
else
  fail "sbox refresh -y --clean-auth did not omit desktop token"
fi

# 7. --strict mode unchanged: sbox-mirror-mounts.service skipped, single RO mount, zero credentials, export-patch works
if run_sbox --strict exec bash -euo pipefail -c '
  if [[ -e /etc/sbox/host-home ]]; then
    echo "Unexpected /etc/sbox/host-home in --strict VM" >&2
    exit 1
  fi
  if [[ -e "$HOME/.gemini/jetski-standalone-oauth-token-unified" ]]; then
    echo "Unexpected credential in --strict VM" >&2
    exit 1
  fi
  # Strict mode is "open": sudo works without a Mac prompt, and staging needed no sudo.
  socat -t 10 -u UNIX-CONNECT:/run/sbox-status.sock STDOUT | grep -qx "sudo_mode=open"
  sudo -n true
  [[ "$(stat -c %U /workspace-rw)" == "$(id -un)" ]]
  echo "strict-committed" >> README.md
  git add README.md
  git commit -q -m "agent local commit"
  echo "strict-uncommitted" >> README.md
  echo "new-untracked-file" > new-feature.txt
'; then
  pass "sbox --strict exec ran with zero mirror service/credentials and isolated /workspace-rw edits"
else
  fail "sbox --strict exec failed"
fi

if ! grep -Fq "strict-committed" "$SCATTERED_REAL/README.md" && [[ ! -e "$SCATTERED_REAL/new-feature.txt" ]]; then
  pass "--strict edits did not mutate host workspace"
else
  fail "--strict edits unexpectedly mutated host workspace"
fi

PATCH_DIR_OUT="$TMP_ROOT/strict-patches"
PATCH_FILE="$PATCH_DIR_OUT/project-alpha.patch"
if run_sbox --strict export-patch --out "$PATCH_DIR_OUT" && [[ -s "$PATCH_FILE" ]] && \
   grep -Fq "+strict-committed" "$PATCH_FILE" && \
   grep -Fq "+strict-uncommitted" "$PATCH_FILE" && \
   grep -Fq "+new-untracked-file" "$PATCH_FILE" && \
   git -C "$SCATTERED_REAL" apply --check "$PATCH_FILE"; then
  pass "sbox --strict export-patch exported per-repo validated patch"
else
  fail "sbox --strict export-patch failed or produced invalid patch"
fi

# 8. sbox destroy (--strict and --name sbox-dev -y)
if run_sbox --strict destroy && run_sbox destroy --name sbox-dev -y; then
  pass "sbox --strict destroy and sbox destroy --name sbox-dev -y succeeded"
else
  fail "sbox destroy failed"
fi

POST_DESTROY_LIST="$(run_sbox list)"
if ! grep -Fq "sbox-dev" <<< "$POST_DESTROY_LIST" && ! grep -Fq "$SCATTERED_REAL" <<< "$POST_DESTROY_LIST"; then
  pass "sbox list no longer includes destroyed sbox-dev or --strict VM"
else
  fail "Destroyed VM still present in sbox list: $POST_DESTROY_LIST"
fi

echo ""
echo "Layer 1 Live sbox Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
