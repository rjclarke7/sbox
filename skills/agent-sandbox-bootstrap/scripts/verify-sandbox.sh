#!/usr/bin/env bash
set -euo pipefail

# Fast (<10s) post-bootstrap sanity check for a live Lima sandbox instance.
# Verifies isolation invariants and core dev capabilities without mutating workspace files.

die() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

[[ $# -ge 1 ]] || { echo "Usage: verify-sandbox.sh <instance-name> [--expected-mounts <n>] [--strict]" >&2; exit 1; }

INSTANCE="$1"
shift
EXPECTED_MOUNTS=""
STRICT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --expected-mounts)
      [[ $# -ge 2 ]] || die "--expected-mounts requires a count argument"
      EXPECTED_MOUNTS="$2"
      shift 2
      ;;
    --strict) STRICT=1; shift ;;
    *) die "Unknown option: $1" ;;
  esac
done

command -v limactl >/dev/null 2>&1 || die "limactl not found"

echo "Verifying Lima sandbox '${INSTANCE}'..."

# 1. Verify SSH agent forwarding is completely absent
limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  if [[ -n "${SSH_AUTH_SOCK:-}" ]]; then
    echo "SSH_AUTH_SOCK is set: $SSH_AUTH_SOCK" >&2
    exit 1
  fi
  if [[ -S /run/host-services/ssh-auth.sock ]]; then
    echo "/run/host-services/ssh-auth.sock exists" >&2
    exit 1
  fi
'
pass "SSH agent forwarding disabled"

# 2. Verify /tmp/lima and host HOME are NOT mounted, and virtiofs mount count matches
MOUNT_LIST="$(limactl shell "$INSTANCE" -- findmnt -rn -t virtiofs -o TARGET,OPTIONS || true)"
if printf '%s\n' "$MOUNT_LIST" | grep -qE '^/tmp/lima([[:space:]]|$)'; then
  die "/tmp/lima is mounted"
fi
if printf '%s\n' "$MOUNT_LIST" | grep -qE "^${HOME}([[:space:]]|$)"; then
  die "Host HOME (${HOME}) is mounted inside VM"
fi
if [[ -n "$EXPECTED_MOUNTS" ]]; then
  ACTUAL_COUNT="$(printf '%s\n' "$MOUNT_LIST" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [[ "$ACTUAL_COUNT" -ne "$EXPECTED_MOUNTS" ]]; then
    die "Expected ${EXPECTED_MOUNTS} virtiofs mount(s), found ${ACTUAL_COUNT}: ${MOUNT_LIST}"
  fi
fi
if [[ "$STRICT" -eq 1 ]]; then
  if printf '%s\n' "$MOUNT_LIST" | grep -qvE '(^|[[:space:],])ro(,|$)'; then
    die "--strict mode requires all host virtiofs mounts to be read-only (ro): ${MOUNT_LIST}"
  fi
fi
pass "Filesystem mounts restricted ($(printf '%s\n' "$MOUNT_LIST" | sed '/^$/d' | wc -l | tr -d ' ') virtiofs mount(s))"

# 3. Verify host loopback (192.168.5.2 / host.lima.internal) is blocked at host layer
limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  if curl -sS --max-time 2 http://192.168.5.2:22 >/dev/null 2>&1; then
    echo "Reached 192.168.5.2 unexpectedly" >&2
    exit 1
  fi
'
pass "Host loopback unreachable"

# 4. Verify nftables agent_sandbox table & named counters are active
limactl shell "$INSTANCE" -- sudo nft list table inet agent_sandbox >/dev/null
pass "Uplink nftables egress guard active"

# 5. Verify rootful Docker daemon is responsive
limactl shell "$INSTANCE" -- docker info >/dev/null
pass "Private Docker daemon responsive"

# 6. Verify BROWSER=echo and read-only Escalation Contract across harnesses
limactl shell "$INSTANCE" -- bash -euo pipefail -c '
  # shellcheck disable=SC1090
  source "$HOME/.profile" 2>/dev/null || true
  [[ "${BROWSER:-}" == "echo" ]] || { echo "BROWSER is not echo: ${BROWSER:-unset}" >&2; exit 1; }
  for f in "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"; do
    [[ -f "$f" ]] || { echo "Missing contract file: $f" >&2; exit 1; }
    grep -q "\[ESCALATION REQUIRED\]" "$f" || { echo "Contract missing marker in $f" >&2; exit 1; }
    perms="$(stat -c "%a" "$f")"
    [[ "$perms" == "444" ]] || { echo "Expected mode 444 on $f, got $perms" >&2; exit 1; }
  done
'
pass "BROWSER=echo and read-only Escalation Contract verified"

# 7. Verify provisioning sentinel exists inside VM
limactl shell "$INSTANCE" -- test -f /etc/agent-sandbox-provisioned
pass "Provisioning sentinel /etc/agent-sandbox-provisioned present"

echo "All sanity checks passed for '${INSTANCE}'."
