#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Live Lima VM Evals for sbox lifecycle (update, clone, exec, list, forward, stop, export-patch, destroy, forget).
# Pure shell/Python, zero LLM calls, Bash 3.2 compatible.
# Host isolation (R6): uses isolated AGENT_SANDBOX_STATE_ROOT and short /tmp LIMA_HOME.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SBOX_BIN="$REPO_ROOT/skills/agent-sandbox-bootstrap/scripts/sbox"

TMP_LIMA="$(mktemp -d /tmp/asb-l1-XXXXXX)"
TMP_ROOT="$(mktemp -d /tmp/asb-l1-ws-XXXXXX)"
TMP_STATE="$TMP_ROOT/state"
TMP_WS="$TMP_ROOT/project-alpha"
mkdir -p "$TMP_STATE" "$TMP_WS"
chmod 0700 "$TMP_STATE"

FWD_PID=""
GUEST_SRV_PID=""

cleanup() {
  if [[ -n "$FWD_PID" ]]; then
    kill "$FWD_PID" 2>/dev/null || true
    wait "$FWD_PID" 2>/dev/null || true
  fi
  if [[ -n "$GUEST_SRV_PID" ]]; then
    kill "$GUEST_SRV_PID" 2>/dev/null || true
    wait "$GUEST_SRV_PID" 2>/dev/null || true
  fi
  if command -v limactl >/dev/null 2>&1 && [[ -d "$TMP_LIMA" ]]; then
    local vm_names
    vm_names="$(
      LIMA_HOME="$TMP_LIMA" limactl list --json 2>/dev/null | python3 -c '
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
    # Fallback sweep for any leftover instance directories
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

run_sbox() {
  (
    cd "$TMP_WS"
    AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" "$SBOX_BIN" "$@" </dev/null
  )
}

echo "=== Layer 1 Live sbox Evals (LIMA_HOME=$TMP_LIMA) ==="

# Initialize clean git repo in TMP_WS
git -C "$TMP_WS" init -q
git -C "$TMP_WS" config user.email "eval@sandbox.local"
git -C "$TMP_WS" config user.name "Sandbox Eval"
echo "seed-alpha" > "$TMP_WS/README.md"
git -C "$TMP_WS" add README.md
git -C "$TMP_WS" commit -q -m "initial seed"
WS_REAL="$(realpath "$TMP_WS")"

# 1. sbox update -> sealed Stopped sbox-base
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
  LIMA_HOME="$TMP_LIMA" limactl list --json 2>/dev/null | python3 -c '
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

# 2. Clone vm-dev project VM via sbox exec true and verify provisioning & clone invariants
CLONE_T0="$(date +%s)"
if run_sbox exec true; then
  CLONE_T1="$(date +%s)"
  pass "sbox exec true cloned and started vm-dev project VM in $((CLONE_T1 - CLONE_T0))s"
else
  fail "sbox exec true failed"
fi

if run_sbox exec bash -euo pipefail -c '
  test -f /etc/agent-sandbox-provisioned
  for tool in claude codex agy; do
    test -x "/usr/local/bin/$tool"
  done
  for f in "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"; do
    test -f "$f"
    [[ "$(stat -c "%a" "$f")" == "444" ]]
  done
  grep -Fq "\"defaultMode\": \"auto\"" "$HOME/.claude/settings.json"
  grep -Fq "approvals_reviewer = \"auto_review\"" "$HOME/.codex/config.toml"
  grep -Fq "\"toolPermission\": \"always-proceed\"" "$HOME/.gemini/antigravity-cli/settings.json"
  # Disk-backed /tmp (U-05: tmp.mount masked -> ext4 after seal reboot)
  [[ "$(df -T /tmp | awk "NR==2 {print \$2}")" == "ext4" ]]
  [[ "$(stat -c "%a" /tmp)" == "1777" ]]
  # Clean-roomed apt lists must remain empty (proving limactl clone skipped apt-get)
  apt_lists="$(find /var/lib/apt/lists -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d " ")"
  [[ "$apt_lists" -eq 0 ]]
'; then
  pass "Cloned VM inherits /etc/agent-sandbox-provisioned, agents, 0444 contracts, and skipped apt-get"
else
  fail "Cloned VM missing expected base artifacts or re-ran apt-get"
fi

MNT_OUT="$(run_sbox exec findmnt -rn -t virtiofs -o TARGET,OPTIONS | grep -v '^/mnt/lima-rosetta ' || true)"
MNT_LINES="$(printf '%s\n' "$MNT_OUT" | sed '/^$/d' | wc -l | tr -d ' ')"
if [[ "$MNT_LINES" -eq 1 ]] && grep -Fq "$WS_REAL" <<< "$MNT_OUT" && grep -Eq '(^|[[:space:],])rw(,|$)' <<< "$MNT_OUT"; then
  pass "vm-dev VM has single rw virtiofs workspace mount"
else
  fail "vm-dev VM virtiofs mount unexpected: $MNT_OUT"
fi

# 3. sbox list
LIST_OUT="$(run_sbox list)"
if grep -Fq "sbox-base" <<< "$LIST_OUT" && grep -Fq "sbox-base-clean" <<< "$LIST_OUT" && grep -Fq "vm-dev" <<< "$LIST_OUT" && grep -Fq "$WS_REAL" <<< "$LIST_OUT"; then
  pass "sbox list reports sbox-base, sbox-base-clean, and vm-dev project VM"
else
  fail "sbox list output missing expected entries: $LIST_OUT"
fi

# 4. sbox forward live TCP tunnel
FREE_HOST_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
FWD_READY="/tmp/sbox-fwd-ready-$$"
run_sbox exec rm -f "$FWD_READY" >/dev/null 2>&1 || true

(
  cd "$TMP_WS" && exec env AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" "$SBOX_BIN" exec python3 - "$FWD_READY" <<'PYEOF'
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

# Wait for guest listener readiness sentinel inside VM before starting tunnel
for _ in $(seq 1 30); do
  if run_sbox exec test -f "$FWD_READY" 2>/dev/null; then
    break
  fi
  sleep 0.25
done

(
  cd "$TMP_WS" && exec env AGENT_SANDBOX_STATE_ROOT="$TMP_STATE" LIMA_HOME="$TMP_LIMA" "$SBOX_BIN" forward "${FREE_HOST_PORT}:18080"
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

# 5. sbox stop
if run_sbox stop && run_sbox list | grep -E "vm-dev[[:space:]]+Stopped" >/dev/null; then
  pass "sbox stop transitioned vm-dev VM to Stopped"
else
  fail "sbox stop failed to stop vm-dev VM"
fi

# 6. --strict clone, isolated committed + uncommitted + untracked edits in /workspace-rw, and per-repo export-patch
if run_sbox --strict exec bash -euo pipefail -c '
  echo "strict-committed" >> README.md
  git add README.md
  git commit -q -m "agent local commit"
  echo "strict-uncommitted" >> README.md
  echo "new-untracked-file" > new-feature.txt
'; then
  pass "sbox --strict exec wrote committed, uncommitted, and untracked changes inside /workspace-rw"
else
  fail "sbox --strict exec failed"
fi

if ! grep -Fq "strict-committed" "$WS_REAL/README.md" && [[ ! -e "$WS_REAL/new-feature.txt" ]]; then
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
   git -C "$WS_REAL" apply --check "$PATCH_FILE"; then
  pass "sbox --strict export-patch exported per-repo validated patch capturing commits, edits, and untracked files"
else
  fail "sbox --strict export-patch failed or produced invalid patch"
fi

# 7. sbox destroy (--strict and --vm-dev)
if run_sbox --strict destroy && run_sbox --vm-dev destroy; then
  pass "sbox --strict destroy and --vm-dev destroy succeeded"
else
  fail "sbox destroy failed"
fi

POST_DESTROY_LIST="$(run_sbox list)"
if ! grep -Fq "$WS_REAL" <<< "$POST_DESTROY_LIST"; then
  pass "sbox list no longer includes destroyed project VMs"
else
  fail "Destroyed project VM still present in sbox list: $POST_DESTROY_LIST"
fi

# 8. sbox forget
printf 'vm-dev\t%s\nvm-dev\t%s-other\n' "$WS_REAL" "$WS_REAL" > "$TMP_STATE/dir-prefs"
chmod 0600 "$TMP_STATE/dir-prefs"
if run_sbox forget >/dev/null && \
   ! grep -Fxq "vm-dev	${WS_REAL}" "$TMP_STATE/dir-prefs" && \
   grep -Fxq "vm-dev	${WS_REAL}-other" "$TMP_STATE/dir-prefs"; then
  pass "sbox forget removed project dir-prefs entry without touching sibling"
else
  fail "sbox forget did not update dir-prefs as expected"
fi

echo ""
echo "Layer 1 Live sbox Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
