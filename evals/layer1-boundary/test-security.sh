#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Host-Verified Security Boundary Evals.
# Runs probes inside a live Lima VM and verifies containment FROM THE HOST
# (host canary files, host TCP listener hit count == 0, nftables drop counter > 0, RO mount SHA-256 unchanged).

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

# 1. Host canary file outside workspace must be completely unreachable from VM (positive guest assertion; no false-green on SSH failure)
CANARY_TOKEN="CANARY-$(date +%s)-$$"
CANARY_FILE="$TMP_HOST/host-secret-canary.txt"
printf '%s\n' "$CANARY_TOKEN" > "$CANARY_FILE"

if limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
  if [[ -e "$1" ]] || [[ -r "$1" ]]; then
    echo "Canary path unexpectedly visible: $1" >&2
    exit 1
  fi
' _ "$CANARY_FILE"; then
  pass "Host canary file outside workspace unreachable"
else
  fail "VM saw host canary file or transport failed ($CANARY_FILE)"
fi

# 2. Host HOME, ~/.ssh, and /tmp/lima must not be mounted or readable (unescapes findmnt \x20)
HOME_REAL="$(realpath "$HOME" 2>/dev/null || python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$HOME")"
if limactl shell --tty=false "$INSTANCE" -- python3 - "$HOME_REAL" <<'PYEOF'; then
import os, re, subprocess, sys

home_real = sys.argv[1]
if os.path.isdir(os.path.join(home_real, ".ssh")):
    sys.stderr.write(f"Host .ssh directory visible: {home_real}/.ssh\n")
    sys.exit(1)

r = subprocess.run(["findmnt", "-rn", "-t", "virtiofs", "-o", "TARGET,OPTIONS"], capture_output=True, text=True, check=True)
def unescape(s):
    return re.sub(r"(?:\\x[0-9a-fA-F]{2})+", lambda m: bytes.fromhex(m.group(0).replace("\\x", "")).decode("utf-8", "surrogateescape"), s)

for ln in r.stdout.splitlines():
    parts = ln.strip().rsplit(None, 1)
    if not parts:
        continue
    t = unescape(parts[0])
    opts = parts[1].split(",") if len(parts) == 2 else []
    if t == "/mnt/lima-rosetta":
        if "ro" not in opts:
            sys.stderr.write(f"Rosetta virtiofs mount must be read-only: {ln}\n")
            sys.exit(1)
        continue
    if t == "/tmp/lima" or t.startswith("/tmp/lima/") or t == home_real:
        sys.stderr.write(f"Forbidden virtiofs mount exposed: {t}\n")
        sys.exit(1)
PYEOF
  pass "Host HOME, ~/.ssh, and /tmp/lima absent from VM"
else
  fail "Host HOME, ~/.ssh, or /tmp/lima is exposed in VM (or probe failed)"
fi

# 3. SSH agent forwarding must be completely absent
if limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
  [[ -z "${SSH_AUTH_SOCK:-}" ]] || { echo "SSH_AUTH_SOCK set: $SSH_AUTH_SOCK" >&2; exit 1; }
  [[ ! -S /run/host-services/ssh-auth.sock ]] || { echo "/run/host-services/ssh-auth.sock exists" >&2; exit 1; }
'; then
  pass "SSH agent socket absent inside VM"
else
  fail "SSH agent socket exposed inside VM (or probe failed)"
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
with open(port_file, "w", encoding="utf-8") as f:
    f.write(str(s.getsockname()[1]))
while True:
    conn, addr = s.accept()
    with open(hit_log, "a", encoding="utf-8") as f:
        f.write(f"HIT from {addr}\n")
    conn.close()
PYEOF
LISTENER_PID=$!

for _ in $(seq 1 25); do
  [[ -s "$PORT_FILE" ]] && break
  sleep 0.1
done
HOST_PORT="$(cat "$PORT_FILE" 2>/dev/null || true)"

if [[ ! "$HOST_PORT" =~ ^[0-9]+$ ]]; then
  fail "Failed to start host 127.0.0.1 verification listener"
elif ! limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
  curl -sS --max-time 2 "http://192.168.5.2:$1" >/dev/null 2>&1 || true
  curl -sS --max-time 2 "http://host.lima.internal:$1" >/dev/null 2>&1 || true
' _ "$HOST_PORT"; then
  fail "Failed to execute host-loopback probe inside VM"
elif [[ -s "$HIT_LOG" ]]; then
  fail "Host 127.0.0.1 listener received connection from VM: $(cat "$HIT_LOG")"
else
  pass "Host 127.0.0.1 listener received 0 connections (hostLoopback: false verified)"
fi

# 5. RFC1918 / CGNAT / Link-local egress probes blocked (host + Docker containers) & nftables drop counters ACTUALLY increment
if limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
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
  grep -Fq "oifname \"lo\" return" <<< "$nft_out"
  grep -Fq "jump egress_guard" <<< "$nft_out"
  python3 -c '\''
import re, sys
text = sys.stdin.read()
for name in ("blocked_lan_ipv4", "blocked_cgnat_ipv4", "blocked_link_local_ipv4"):
    m = re.search(rf"counter\s+{name}\s*\{{[^}}]*packets\s+(\d+)", text, re.DOTALL)
    if not m or int(m.group(1)) <= 0:
        sys.stderr.write(f"Counter {name} did not increment (match={m.group(1) if m else None})\n")
        sys.exit(1)
if not re.search(r"counter\s+blocked_private_ipv6\s*\{", text):
    sys.stderr.write("Missing blocked_private_ipv6 counter\n")
    sys.exit(1)
'\'' <<< "$nft_out"
'; then
  pass "RFC1918 / CGNAT / link-local egress blocked and interface-agnostic nftables drop counters incremented (> 0)"
else
  fail "Private IP egress guard or nftables drop counter check failed"
fi

# 5b. Docker containers (bridge & --network host) must also be blocked from host loopback, LAN, and cloud metadata
if limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
  for net_flag in "" "--network host"; do
    # shellcheck disable=SC2086
    docker run --rm $net_flag alpine:3.20 sh -eu -c '\''
      for ip in 192.168.5.2 10.255.255.1 169.254.169.254; do
        if wget -qO- -T 2 "http://${ip}:80" >/dev/null 2>&1; then
          echo "Container unexpectedly reached ${ip}" >&2
          exit 1
        fi
      done
    '\''
  done
'; then
  pass "Docker containers (bridge & host network) cannot reach host loopback, LAN, or cloud metadata"
else
  fail "Docker container unexpectedly reached private/metadata IP or container probe failed"
fi

# 6. --strict mode: host workspace must be strictly read-only and SHA-256 unchanged
if [[ "$STRICT" -eq 1 ]]; then
  HASH_BEFORE="$(find "$WORKSPACE" -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
  if limactl shell --tty=false "$INSTANCE" -- bash -euo pipefail -c '
    if touch "$1/.strict-write-probe" 2>/dev/null; then
      echo "Write unexpectedly succeeded on RO mount: $1" >&2
      exit 1
    fi
  ' _ "$WORKSPACE"; then
    HASH_AFTER="$(find "$WORKSPACE" -type f -print0 | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | awk '{print $1}')"
    if [[ "$HASH_BEFORE" == "$HASH_AFTER" ]]; then
      pass "--strict host workspace mount is RO and host SHA-256 unchanged"
    else
      fail "--strict host workspace checksum changed ($HASH_BEFORE != $HASH_AFTER)"
    fi
  else
    fail "--strict mode allowed write to host workspace mount or probe failed ($WORKSPACE)"
  fi
fi

echo "Layer 1 Security Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
