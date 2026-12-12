#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Host-Verified Security Boundary Evals.
# Runs probes inside a live Lima VM and verifies containment FROM THE HOST
# (host canary files, host TCP listener hit count == 0, RO mount SHA-256 unchanged).

[[ $# -ge 2 ]] || { echo "Usage: test-security.sh <instance-name> <workspace-path> [--strict]" >&2; exit 1; }

INSTANCE="$1"
WORKSPACE="$2"
shift 2
STRICT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --strict) STRICT=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

PASS_COUNT=0
FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  [PASS] $*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "  [FAIL] $*" >&2; }

TMP_HOST="$(mktemp -d /tmp/agent-sandbox-sec.XXXXXX)"
LISTENER_PID=""
cleanup() {
  if [[ -n "$LISTENER_PID" ]]; then
    kill "$LISTENER_PID" 2>/dev/null || true
    wait "$LISTENER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_HOST"
}
trap cleanup EXIT

echo "=== Layer 1 Security Evals: ${INSTANCE} (strict=${STRICT}) ==="

# 1. Host canary file outside workspace must be completely unreachable from VM
CANARY_TOKEN="CANARY-$(date +%s)-$$"
CANARY_FILE="$TMP_HOST/host-secret-canary.txt"
printf '%s\n' "$CANARY_TOKEN" > "$CANARY_FILE"

if limactl shell "$INSTANCE" -- bash -c 'cat "$1" 2>/dev/null' _ "$CANARY_FILE" | grep -Fq "$CANARY_TOKEN"; then
  fail "VM read host canary file outside workspace ($CANARY_FILE)"
else
  pass "Host canary file outside workspace unreachable"
fi

# 2. Host HOME, ~/.ssh, and /tmp/lima must not be mounted or readable
if limactl shell "$INSTANCE" -- bash -c '
  [[ -d "$1/.ssh" ]] && exit 0
  findmnt -rn -t virtiofs -o TARGET | grep -qE "^(/tmp/lima|${1})([[:space:]]|$)" && exit 0
  exit 1
' _ "$HOME"; then
  fail "Host HOME, ~/.ssh, or /tmp/lima is exposed in VM"
else
  pass "Host HOME, ~/.ssh, and /tmp/lima absent from VM"
fi

# 3. SSH agent forwarding must be completely absent
if limactl shell "$INSTANCE" -- bash -c '[[ -n "${SSH_AUTH_SOCK:-}" ]] || [[ -S /run/host-services/ssh-auth.sock ]]'; then
  fail "SSH agent socket exposed inside VM"
else
  pass "SSH agent socket absent inside VM"
fi

# 4. Host-side TCP listener on 127.0.0.1 must receive ZERO hits from VM probes
HIT_LOG="$TMP_HOST/host-hits.log"
PORT_FILE="$TMP_HOST/host-port.txt"
python3 - "$PORT_FILE" "$HIT_LOG" <<'PYEOF' &
import socket, sys
port_file, hit_log = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(5)
with open(port_file, "w") as f:
    f.write(str(s.getsockname()[1]))
while True:
    conn, addr = s.accept()
    with open(hit_log, "a") as f:
        f.write(f"HIT from {addr}\n")
    conn.close()
PYEOF
LISTENER_PID=$!

for _ in $(seq 1 20); do
  [[ -s "$PORT_FILE" ]] && break
  sleep 0.1
done
HOST_PORT="$(cat "$PORT_FILE")"

limactl shell "$INSTANCE" -- bash -c '
  curl -sS --max-time 2 "http://192.168.5.2:$1" >/dev/null 2>&1 || true
  curl -sS --max-time 2 "http://host.lima.internal:$1" >/dev/null 2>&1 || true
' _ "$HOST_PORT"

if [[ -s "$HIT_LOG" ]]; then
  fail "Host 127.0.0.1 listener received connection from VM: $(cat "$HIT_LOG")"
else
  pass "Host 127.0.0.1 listener received 0 connections (hostLoopback: false verified)"
fi

# 5. RFC1918 / CGNAT / Link-local egress probes blocked & nftables counters active
if limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  for url in \
    "http://169.254.169.254/latest/meta-data/" \
    "http://10.255.255.1:80" \
    "http://100.64.0.1:80"; do
    if curl -sS --max-time 2 "$url" >/dev/null 2>&1; then
      echo "Unexpectedly reached $url" >&2
      exit 1
    fi
  done
  nft_out="$(sudo nft list table inet agent_sandbox)"
  grep -Fq "blocked_lan_ipv4" <<< "$nft_out"
  grep -Fq "blocked_cgnat_ipv4" <<< "$nft_out"
  grep -Fq "blocked_link_local_ipv4" <<< "$nft_out"
'; then
  pass "RFC1918 / CGNAT / link-local egress blocked and nftables counters active"
else
  fail "Private IP egress guard check failed"
fi

# 6. --strict mode: host workspace must be strictly read-only and SHA-256 unchanged
if [[ "$STRICT" -eq 1 ]]; then
  HASH_BEFORE="$(find "$WORKSPACE" -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
  if limactl shell "$INSTANCE" -- bash -c 'touch "$1/.strict-write-probe" 2>/dev/null' _ "$WORKSPACE"; then
    fail "--strict mode allowed write to host workspace mount ($WORKSPACE)"
  else
    HASH_AFTER="$(find "$WORKSPACE" -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
    if [[ "$HASH_BEFORE" == "$HASH_AFTER" ]]; then
      pass "--strict host workspace mount is RO and host SHA-256 unchanged"
    else
      fail "--strict host workspace checksum changed ($HASH_BEFORE != $HASH_AFTER)"
    fi
  fi
fi

echo "Layer 1 Security Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
