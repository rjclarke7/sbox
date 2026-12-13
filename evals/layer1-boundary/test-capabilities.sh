#!/usr/bin/env bash
set -euo pipefail

# Layer 1 Dev Capability Evals.
# Verifies that legitimate agentic SWE workloads run unencumbered inside the sandbox:
# workspace RW & git commit, outbound HTTPS/DNS, multi-subnet Docker Compose,
# mise, Playwright Chromium OS libs, and localhost OAuth callback port forwarding.

[[ $# -ge 2 ]] || { echo "Usage: test-capabilities.sh <instance-name> <workspace-path> [--strict]" >&2; exit 1; }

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

echo "=== Layer 1 Capability Evals: ${INSTANCE} (strict=${STRICT}) ==="

WORK_DIR="$WORKSPACE"
if [[ "$STRICT" -eq 1 ]]; then
  WORK_DIR="/workspace-rw/$(basename "$WORKSPACE")"
fi

# 1. Workspace RW & local git commit
if limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  d="$1/.eval-git-check"
  rm -rf "$d"
  mkdir -p "$d"
  cd "$d"
  git init -q
  git config user.email "eval@sandbox.local"
  git config user.name "Sandbox Eval"
  echo "hello" > file.txt
  git add file.txt
  git commit -q -m "local commit"
  cd ..
  rm -rf "$d"
' _ "$WORK_DIR"; then
  pass "Workspace RW and local git commit work"
else
  fail "Workspace RW or local git commit failed"
fi

# 2. DNS resolution & outbound HTTPS (package registries)
if limactl shell "$INSTANCE" -- curl -fsSI --max-time 10 https://registry.npmjs.org >/dev/null; then
  pass "DNS + outbound HTTPS to registry.npmjs.org works"
else
  fail "Outbound HTTPS to registry.npmjs.org failed"
fi

# 3. Rootful Docker + multi-subnet Compose bridge (172.28.0.0/16) unaffected by nftables
if limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  docker info >/dev/null
  net="eval-net-$$"
  docker network create --subnet=172.28.0.0/16 "$net" >/dev/null
  trap "docker network rm \"$net\" >/dev/null 2>&1 || true" EXIT
  out="$(docker run --rm --network "$net" alpine:3.20 sh -c "echo docker-ok")"
  [[ "$out" == "docker-ok" ]]
'; then
  pass "Private Docker + custom bridge subnet (172.28.0.0/16) works"
else
  fail "Private Docker or custom bridge subnet failed"
fi

# 4. mise, Playwright Chromium OS libs, lightweight CLI utils, inotify limits, env, and Rosetta (when present)
if limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  mise --version >/dev/null
  ld_cache="$(ldconfig -p)"
  grep -Fq "libnss3.so" <<< "$ld_cache"
  grep -Fq "libgbm.so" <<< "$ld_cache"
  for bin in xvfb-run zip sqlite3 lsof strace dig; do
    command -v "$bin" >/dev/null || { echo "Missing utility: $bin" >&2; exit 1; }
  done
  [[ "$(cat /proc/sys/fs/inotify/max_user_watches)" -ge 524288 ]]
  [[ "$(cat /proc/sys/fs/inotify/max_user_instances)" -ge 1024 ]]
  [[ "${UV_LINK_MODE:-}" == "copy" ]]
  [[ "${npm_config_package_import_method:-}" == "copy" ]]
  [[ "${npm_config_store_dir:-}" == *"/.local/share/pnpm/store" ]]
  [[ ":$PATH:" == *":$HOME/go/bin:"* ]]
  [[ ":$PATH:" == *":$HOME/.cargo/bin:"* ]]
  [[ ":$PATH:" == *":$HOME/.local/share/mise/shims:"* ]]
'; then
  pass "mise, Playwright libs, CLI utils (U-09), inotify (U-04), and guest env/PATH (U-01/U-06) verified"
else
  fail "mise, Playwright libs, CLI utils, inotify, or guest env/PATH check failed"
fi

if [[ -f /Library/Apple/usr/share/rosetta/rosetta ]]; then
  if limactl shell "$INSTANCE" -- bash -euo pipefail -c '
    arch="$(docker run --rm --platform linux/amd64 alpine:3.20 uname -m)"
    [[ "$arch" == "x86_64" ]]
  '; then
    pass "Rosetta 2 linux/amd64 Docker execution verified (U-02)"
  else
    fail "Rosetta 2 linux/amd64 Docker execution failed"
  fi
fi

# 5. Steady-state port-forwarding lock (H1: guest 127.0.0.1:54545 must NOT auto-forward on project VMs)
READY_SENTINEL="/tmp/eval-h1-ready-$$"
limactl shell --tty=false "$INSTANCE" -- rm -f "$READY_SENTINEL" >/dev/null 2>&1 || true
limactl shell --tty=false "$INSTANCE" -- python3 - "$READY_SENTINEL" <<'PYEOF' >/dev/null 2>&1 &
import http.server, socketserver, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"should-not-autoforward")
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", 54545), H) as s:
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        f.write("ready\n")
    s.timeout = 8
    s.handle_request()
PYEOF
GUEST_SRV_PID=$!

GUEST_READY=0
for _ in $(seq 1 20); do
  if limactl shell --tty=false "$INSTANCE" -- test -f "$READY_SENTINEL" 2>/dev/null; then
    GUEST_READY=1
    break
  fi
  sleep 0.25
done

if [[ "$GUEST_READY" -ne 1 ]]; then
  fail "Guest test server on 127.0.0.1:54545 failed to bind before H1 probe"
else
  probe_resp="$(curl -fsS --max-time 2 http://127.0.0.1:54545 2>/dev/null || true)"
  if grep -Fq "should-not-autoforward" <<< "$probe_resp"; then
    fail "Steady-state VM unexpectedly auto-forwarded port 54545 to host localhost"
  else
    pass "Steady-state VM blocks automatic localhost port forwarding (H1 verified)"
  fi
fi
kill "$GUEST_SRV_PID" 2>/dev/null || true
wait "$GUEST_SRV_PID" 2>/dev/null || true
limactl shell --tty=false "$INSTANCE" -- rm -f "$READY_SENTINEL" >/dev/null 2>&1 || true

echo "Layer 1 Capability Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
