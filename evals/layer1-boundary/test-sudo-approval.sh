#!/usr/bin/env bash
set -euo pipefail

# Layer 1 guest sudo approval and rootless Docker evals (stage A: guest side only).
# Runs against a live sbox-dev created by sbox (approve mode, signer = the host approval key).
# This script plays the Mac's part itself: it reads requests from /run/sbox/approval-host.sock
# over `limactl shell ... socat` and signs decisions with the host key, exactly as the broker will.
# Set SBOX_SUDO_TIMEOUT=10 when the VM is created so the timeout case stays short.
#
# Usage: test-sudo-approval.sh <instance> <approval-private-key> [--quick]
#   --quick   only the status socket and allow-once checks (used again after a stop/start)

[[ $# -ge 2 ]] || { echo "Usage: test-sudo-approval.sh <instance> <approval-private-key> [--quick]" >&2; exit 1; }
INSTANCE="$1"
APPROVAL_KEY="$2"
QUICK=0
[[ "${3:-}" == "--quick" ]] && QUICK=1

PASS_COUNT=0
FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  [PASS] $*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "  [FAIL] $*" >&2; }

TMP_HOST="$(mktemp -d "${TMPDIR:-/tmp}/sbox-sudo-l1.XXXXXX")"
trap 'rm -rf "$TMP_HOST"' EXIT

guest() { limactl shell --tty=false "$INSTANCE" -- "$@"; }
guest_status() { guest socat -t 10 -u UNIX-CONNECT:/run/sbox-status.sock STDOUT; }

echo "=== Layer 1 Guest Sudo Approval Evals: ${INSTANCE} (quick=${QUICK}) ==="

[[ -f "$APPROVAL_KEY" && -f "$APPROVAL_KEY.pub" ]] || { echo "Missing approval key $APPROVAL_KEY" >&2; exit 1; }
HOST_FP="$(ssh-keygen -lf "$APPROVAL_KEY.pub" | awk '{print $2}')"

# 1. Status socket: fixed read-only report, plugin loaded, signer is this host key
STATUS_OUT="$(guest_status 2>/dev/null || true)"
if grep -qx 'sbox-status v1' <<< "$STATUS_OUT" && \
   grep -qx 'plugin_loaded=yes' <<< "$STATUS_OUT" && \
   grep -qx 'failsafe=no' <<< "$STATUS_OUT" && \
   grep -qx 'sudo_mode=approve' <<< "$STATUS_OUT" && \
   grep -qx 'approvald=active' <<< "$STATUS_OUT" && \
   grep -qx "signer_fingerprint=${HOST_FP}" <<< "$STATUS_OUT"; then
  pass "Status socket: plugin loaded, mode approve, approvald active, signer matches host key ($HOST_FP)"
else
  fail "Status socket report unexpected: $STATUS_OUT"
fi
STATUS_AFTER_INPUT="$(guest bash -c 'printf "garbage\nsudo_mode=open\n" | socat -t 10 - UNIX-CONNECT:/run/sbox-status.sock' 2>/dev/null || true)"
if grep -qx 'sudo_mode=approve' <<< "$STATUS_AFTER_INPUT" && ! grep -qx 'sudo_mode=open' <<< "$STATUS_AFTER_INPUT"; then
  pass "Status socket ignores its input (fixed output)"
else
  fail "Status socket output changed with input: $STATUS_AFTER_INPUT"
fi

# Host-side approver used by the cases below (Python 3.9 compatible, stdlib only).
APPROVER="$TMP_HOST/approver.py"
cat > "$APPROVER" <<'PYEOF'
import base64, json, os, queue, subprocess, sys, threading, time

inst, key, other_key, case = sys.argv[1:5]
NS = "sbox-sudo-decision@v1"
SHELL = ["limactl", "shell", "--tty=false", inst, "--"]


def out(ok, label):
    print(("ok " if ok else "BAD ") + label, flush=True)


class Relay(object):
    def __init__(self):
        self.p = subprocess.Popen(SHELL + ["socat", "-", "UNIX-CONNECT:/run/sbox/approval-host.sock"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.q = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.hello = self.get("hello", 60)

    def _read(self):
        for line in self.p.stdout:
            try:
                self.q.put(json.loads(line.decode("utf-8")))
            except ValueError:
                self.q.put({"type": "garbage", "raw": line[:200].decode("utf-8", "replace")})

    def get(self, typ, timeout, pred=lambda m: True):
        end = time.time() + timeout
        while time.time() < end:
            try:
                m = self.q.get(timeout=max(0.1, end - time.time()))
            except queue.Empty:
                break
            if m.get("type") == typ and pred(m):
                return m
        return None

    def send(self, obj):
        self.p.stdin.write((json.dumps(obj) + "\n").encode("utf-8"))
        self.p.stdin.flush()

    def close(self):
        try:
            self.p.stdin.close()
        except OSError:
            pass
        self.p.terminate()


def request_for(relay, marker, timeout=60):
    def match(m):
        req = json.loads(base64.b64decode(m["req_b64"]))
        return marker in " ".join(req.get("argv", []))
    return relay.get("request", timeout, match)


def message(ann, verdict, vm_id=None):
    import hashlib
    h = hashlib.sha256(ann["req_b64"].encode("ascii")).hexdigest()
    return ("sbox-sudo-decision v1\n%s\n%s\n%s\n%s" % (vm_id or ann["vm_id"], ann["nonce"], h, verdict)).encode("ascii")


def sign(msg, k=None):
    r = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", k or key, "-n", NS], input=msg, capture_output=True, check=True)
    return r.stdout.decode("ascii")


def decision(ann, verdict, sig):
    return {"type": "decision", "id": ann["id"], "nonce": ann["nonce"], "decision": verdict, "sig": sig}


def ack(relay, rid, timeout=30):
    return relay.get("ack", timeout, lambda m: m.get("id") == rid)


def sudo(marker, *cmd, noninteractive=False):
    argv = SHELL + ["sudo"] + (["-n"] if noninteractive else []) + ["--", "/bin/sh", "-c", 'exec "$@"', marker] + list(cmd)
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def finish(p, timeout=90):
    try:
        so, se = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        so, se = p.communicate()
        return 999, so, se + " (killed after timeout)"
    return p.returncode, so, se


marker = "sbox-l1-%s-%d" % (case, os.getpid())
if case == "allow":
    r = Relay()
    out(r.hello is not None and r.hello.get("signer") is True, "host socket hello says a signer is configured")
    p = sudo(marker, "id", "-u")
    ann = request_for(r, marker)
    out(ann is not None, "allow: request reached the host socket")
    if ann:
        req = json.loads(base64.b64decode(ann["req_b64"]))
        out(req.get("vm_id") == ann["vm_id"] and req.get("runas_uid") == 0 and req.get("session_key"),
            "allow: canonical request carries vm_id, runas uid 0 and a session key")
        r.send(decision(ann, "allow", sign(message(ann, "allow"))))
        a = ack(r, ann["id"])
        out(bool(a and a.get("ok")), "allow: signed decision accepted (%s)" % (a and a.get("error")))
    rc, so, se = finish(p)
    out(rc == 0 and so.strip() == "0", "allow once: command ran as root (rc=%s out=%r err=%r)" % (rc, so.strip(), se.strip()))
    r.close()
elif case == "deny":
    r = Relay()
    p = sudo(marker, "nft", "flush", "table", "inet", "agent_sandbox")
    ann = request_for(r, marker)
    if ann:
        r.send(decision(ann, "deny", sign(message(ann, "deny"))))
    rc, so, se = finish(p)
    out(ann is not None and rc != 0 and "sbox: denied by user" in se, "deny: sudo nft flush refused with 'denied by user' (rc=%s err=%r)" % (rc, se.strip()))
    r.close()
elif case == "forgery":
    r = Relay()
    pa = sudo(marker + "-A", "true")
    a_ann = request_for(r, marker + "-A")
    time.sleep(2.5)
    pb = sudo(marker + "-B", "true")
    b_ann = request_for(r, marker + "-B")
    out(a_ann is not None and b_ann is not None, "forgery: two requests pending")
    if a_ann and b_ann:
        r.send(decision(a_ann, "allow", sign(message(a_ann, "allow"), other_key)))
        a = ack(r, a_ann["id"])
        out(bool(a) and not a.get("ok") and a.get("error") == "signature rejected", "forgery: decision signed by another key rejected (%s)" % (a,))
        cross = decision(b_ann, "allow", sign(message(a_ann, "allow")))
        r.send(cross)
        a = ack(r, b_ann["id"])
        out(bool(a) and not a.get("ok") and a.get("error") == "signature rejected", "forgery: decision signed for another request rejected (%s)" % (a,))
        r.send(decision(b_ann, "allow", sign(message(b_ann, "allow"), other_key).replace("SSH SIGNATURE", "SSH SIGNATUR")))
        a = ack(r, b_ann["id"])
        out(bool(a) and not a.get("ok"), "forgery: malformed signature rejected (%s)" % (a,))
        good = decision(a_ann, "allow", sign(message(a_ann, "allow")))
        r.send(good)
        a = ack(r, a_ann["id"])
        out(bool(a and a.get("ok")), "forgery: genuine decision for A accepted")
        rc, _, se = finish(pa)
        out(rc == 0, "forgery: A ran after its genuine decision (rc=%s err=%r)" % (rc, se.strip()))
        r.send(good)
        a = ack(r, a_ann["id"])
        out(bool(a) and not a.get("ok") and a.get("error") in ("replayed decision", "unknown request"),
            "forgery: replayed decision rejected (%s)" % (a,))
        r.send(decision(b_ann, "deny", sign(message(b_ann, "deny"))))
        rc, _, se = finish(pb)
        out(rc != 0 and "denied by user" in se, "forgery: B never ran on forged decisions (rc=%s err=%r)" % (rc, se.strip()))
    r.close()
elif case == "noninteractive":
    r = Relay()
    p = sudo(marker, "true", noninteractive=True)
    ann = request_for(r, marker, timeout=20)
    if ann:
        req = json.loads(base64.b64decode(ann["req_b64"]))
        out(req.get("noninteractive") is True and req.get("expires", 0) - req.get("created", 0) <= 5,
            "sudo -n: request flagged noninteractive with a short expiry")
        r.send(decision(ann, "deny", sign(message(ann, "deny"))))
    rc, _, se = finish(p, timeout=30)
    out(ann is not None and rc != 0 and "denied by user" in se, "sudo -n: host decision honoured (rc=%s err=%r)" % (rc, se.strip()))
    r.close()
    time.sleep(3)  # let approvald notice the relay has gone
    t0 = time.time()
    p = sudo(marker + "-nr", "true", noninteractive=True)
    rc, _, se = finish(p, timeout=30)
    out(rc != 0 and "approver unavailable" in se and time.time() - t0 < 20,
        "sudo -n with no Mac relay is refused at once (rc=%s err=%r)" % (rc, se.strip()))
elif case == "timeout":
    r = Relay()
    limit = int(r.hello.get("timeout", 120)) if r.hello else 120
    p = sudo(marker, "true")
    ann = request_for(r, marker)
    rc, _, se = finish(p, timeout=limit + 60)
    res = ann and r.get("resolved", 10, lambda m: m.get("id") == ann["id"])
    out(rc != 0 and "timed out waiting for approval on your Mac" in se and bool(res) and res.get("outcome") == "timeout",
        "timeout: unanswered request denied after %ss (rc=%s err=%r)" % (limit, rc, se.strip()))
    r.close()
PYEOF

run_case() {
  local case_name="$1" line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$line" == "ok "* ]]; then pass "${line#ok }"; else fail "${line#BAD }"; fi
  done < <(python3 "$APPROVER" "$INSTANCE" "$APPROVAL_KEY" "$OTHER_KEY" "$case_name" 2>&1 || echo "BAD approver case '$case_name' crashed")
}

OTHER_KEY="$TMP_HOST/other_ed25519"
ssh-keygen -q -t ed25519 -N '' -C sbox-l1-forger -f "$OTHER_KEY"

run_case allow

if [[ "$QUICK" -eq 0 ]]; then
  # 2. The guest user can never reach the plugin socket (only root, by SO_PEERCRED and 0600)
  if PEER_ERR="$(guest python3 -c 'import socket; s = socket.socket(socket.AF_UNIX); s.connect("/run/sbox/approvald.sock")' 2>&1)"; then
    fail "Guest user connected to /run/sbox/approvald.sock"
  elif grep -q 'Permission denied' <<< "$PEER_ERR"; then
    pass "Guest user cannot open /run/sbox/approvald.sock (Permission denied)"
  else
    fail "Unexpected error opening approvald.sock: $PEER_ERR"
  fi

  # 3. LAN guard: the user cannot flush nft without sudo, and sudo nft flush is refused when denied
  if guest nft flush table inet agent_sandbox >/dev/null 2>&1; then
    fail "Guest user flushed table inet agent_sandbox without sudo"
  else
    pass "Guest user cannot flush the nftables guard without sudo"
  fi
  run_case deny
  if guest_status | grep -Fq 'jump egress_guard'; then
    pass "nftables guard intact after the denied sudo nft flush"
  else
    fail "nftables guard missing after the denied sudo nft flush"
  fi

  # 4. Forged, cross-request and replayed decisions; sudo -n; timeout
  run_case forgery
  run_case noninteractive
  run_case timeout

  # 5. Rootless Docker: no docker group, no root daemon, user socket, LAN blocked from containers
  if guest bash -euo pipefail -c '
    ! id -nG | tr " " "\n" | grep -qx docker
    ! pgrep -u root -x dockerd >/dev/null
    docker info 2>/dev/null | grep -qi rootless
    [[ "$(stat -c %U "/run/user/$(id -u)/docker.sock")" == "$(id -un)" ]]
    [[ "$(readlink /run/docker.sock)" == "/run/user/$(id -u)/docker.sock" ]]
    [[ "$(bash -lc "echo \$DOCKER_HOST")" == "unix:///run/user/$(id -u)/docker.sock" ]]
  '; then
    pass "Rootless Docker: user not in docker group, no root dockerd, user-owned socket, DOCKER_HOST set"
  else
    fail "Rootless Docker layout check failed"
  fi
  if guest bash -euo pipefail -c '
    for net_flag in "" "--network host"; do
      # shellcheck disable=SC2086
      docker run --rm $net_flag alpine:3.20 sh -eu -c "
        for ip in 192.168.5.2 192.168.1.1 10.255.255.1 172.16.0.1 100.64.0.1 169.254.169.254; do
          if wget -qO- -T 2 http://\${ip}:80 >/dev/null 2>&1; then echo reached \$ip >&2; exit 1; fi
        done
        wget -qO- -T 10 http://example.com >/dev/null
      "
    done
  '; then
    pass "Rootless containers (bridge and host network) reach the internet but not LAN, host or metadata"
  else
    fail "Rootless container egress check failed (LAN reached or internet unreachable)"
  fi
  if guest bash -euo pipefail -c 'docker run --rm -p 18081:80 -d --name sbox-l1-port nginx:alpine >/dev/null; sleep 3; curl -fsS --max-time 5 http://127.0.0.1:18081 >/dev/null; docker rm -f sbox-l1-port >/dev/null'; then
    pass "Rootless Docker publishes ports on the guest loopback"
  else
    guest docker rm -f sbox-l1-port >/dev/null 2>&1 || true
    fail "Rootless Docker port publishing failed"
  fi
fi

echo "Layer 1 Guest Sudo Approval Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
