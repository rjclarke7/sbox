#!/usr/bin/env bash
set -euo pipefail

# Layer 1 guest sudo approval and rootless Docker evals (stage A: guest side only).
# Runs against a live sbox-dev created by sbox (approve mode, signer = the host approval key).
# This script plays the Mac's part itself: it reads requests from /run/sbox/approval-host.sock
# over `limactl shell ... socat` and signs decisions with the host key, exactly as the broker will.
# Set SBOX_SUDO_TIMEOUT=10 when the VM is created so the timeout case stays short.
#
# Usage: test-sudo-approval.sh <instance> <approval-private-key> [--quick] [--cli <sbox>]
#   --quick       only the status socket and allow-once checks (used again after a stop/start)
#   --cli <sbox>  instead, the Mac side for real: `sbox _broker` relays and `sbox approve`/`deny` driven
#                 through a pty. Needs HOME, AGENT_SANDBOX_STATE_ROOT, LIMA_HOME and SBOX_NO_LAUNCHD=1
#                 exported for the isolated sbox install, a free broker_port in its config, and no other
#                 broker running for that state root.

[[ $# -ge 2 ]] || { echo "Usage: test-sudo-approval.sh <instance> <approval-private-key> [--quick] [--cli <sbox>]" >&2; exit 1; }
INSTANCE="$1"
APPROVAL_KEY="$2"
shift 2
QUICK=0
SBOX_CLI=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quick) QUICK=1; shift ;;
    --cli) SBOX_CLI="${2:?--cli needs the sbox path}"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

PASS_COUNT=0
FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  [PASS] $*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "  [FAIL] $*" >&2; }

TMP_HOST="$(mktemp -d "${TMPDIR:-/tmp}/sbox-sudo-l1.XXXXXX")"
trap 'rm -rf "$TMP_HOST"' EXIT

guest() { limactl shell --tty=false "$INSTANCE" -- "$@"; }
guest_status() { guest socat -t 10 -u UNIX-CONNECT:/run/sbox-status.sock STDOUT; }

echo "=== Layer 1 Guest Sudo Approval Evals: ${INSTANCE} (quick=${QUICK} cli=${SBOX_CLI:+yes}) ==="

if [[ -n "$SBOX_CLI" ]]; then
  CLI_DRIVER="$TMP_HOST/cli_driver.py"
  cat > "$CLI_DRIVER" <<'PYEOF'
import json, os, select, signal, socket, subprocess, sys, time

inst, sbox = sys.argv[1:3]
SHELL = ["limactl", "shell", "--tty=false", inst, "--"]
STATE = os.environ["AGENT_SANDBOX_STATE_ROOT"]
broker = None


def out(ok, label):
    print(("ok " if ok else "BAD ") + label, flush=True)


def run_sbox(*args, timeout=60):
    return subprocess.run([sbox] + list(args), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)


def snapshot():
    r = run_sbox("approvals", "--json")
    try:
        return json.loads(r.stdout.splitlines()[0])
    except (ValueError, IndexError):
        return {}


def wait_pending(marker, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        for rec in snapshot().get("pending", []):
            if marker in rec.get("command_line", ""):
                return rec
        time.sleep(1)
    return None


def recent_for(marker):
    for d in snapshot().get("recent", []):
        if marker in (d.get("command_line") or ""):
            return d
    return None


def pty_run(args, answer=None, wait_for="Type the request id", timeout=90):
    """Run the real CLI on a pty (stdin and stdout are a TTY); type `answer` once `wait_for` shows."""
    m, s = os.openpty()
    p = subprocess.Popen([sbox] + list(args), stdin=s, stdout=s, stderr=s, close_fds=True, start_new_session=True)
    os.close(s)
    buf, sent, end = b"", False, time.time() + timeout
    while time.time() < end:
        r, _, _ = select.select([m], [], [], 0.2)
        if r:
            try:
                chunk = os.read(m, 4096)
            except OSError:
                chunk = b""
            if not chunk:
                break
            buf += chunk
        if answer is not None and not sent and wait_for.encode() in buf:
            os.write(m, (answer + "\n").encode())
            sent = True
        if not r and p.poll() is not None:
            break
    try:
        p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
    os.close(m)
    return p.returncode, buf.decode("utf-8", "replace")


def sudo(marker, *cmd, noninteractive=False):
    argv = SHELL + ["sudo"] + (["-n"] if noninteractive else []) + ["--", "/bin/sh", "-c", 'exec "$@"', marker] + list(cmd)
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def session(script, *args):
    """One ssh session (one session key) running several sudo calls."""
    return subprocess.Popen(SHELL + ["bash", "-c", script, "_"] + list(args), stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def finish(p, timeout=120):
    try:
        so, se = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.kill()
        so, se = p.communicate()
        return 999, so, se + " (killed after timeout)"
    return p.returncode, so, se


def rpc(method, params):
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(30)
    s.connect(os.path.join(STATE, "broker.sock"))
    s.sendall((json.dumps({"method": method, "params": params}) + "\n").encode())
    data = b""
    while not data.endswith(b"\n"):
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    return json.loads(data or b"{}")


def start_broker():
    global broker
    broker = subprocess.Popen([sbox, "_broker", "--foreground"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=open(os.path.join(STATE, "l1-broker.log"), "ab"))
    end = time.time() + 60
    while time.time() < end:
        snap = snapshot()
        if snap.get("source") == "broker" and any(r.get("instance") == inst and r.get("connected") for r in snap.get("relays", [])):
            return True
        time.sleep(1)
    return False


def stop_broker():
    global broker
    if broker is not None:
        broker.send_signal(signal.SIGTERM)
        try:
            broker.wait(timeout=20)
        except subprocess.TimeoutExpired:
            broker.kill()
            broker.wait()
        broker = None


tag = "sbox-l1cli-%d" % os.getpid()
try:
    out(start_broker(), "broker relay connected to %s (no ssh session or forward counted)" % inst)
    st = rpc("status", {})
    out(st.get("active_ssh_connections") == 0 and st.get("active_cli_sessions") == 0,
        "the approval relay is not counted as a session (%s)" % {k: st.get(k) for k in ("active_ssh_connections", "active_cli_sessions")})

    r = subprocess.run([sbox, "approve", "deadbeef"], stdin=subprocess.DEVNULL, capture_output=True, text=True)
    out(r.returncode == 2 and "real terminal" in r.stderr, "sbox approve refuses without a TTY")

    # allow once, then the same session is asked again
    m1, m2 = tag + "-once1", tag + "-once2"
    p = session('sudo -- /bin/sh -c \'exec "$@"\' "$1" id -u; sleep 3; sudo -- /bin/sh -c \'exec "$@"\' "$2" id -u; echo "second=$?"', m1, m2)
    rec = wait_pending(m1)
    out(rec is not None, "allow once: request listed by 'sbox approvals'")
    if rec:
        rc, txt = pty_run(["approve", rec["id"]], answer=rec["id"])
        out(rc == 0 and "Approved %s once" % rec["id"] in txt, "sbox approve <id> with the id retyped on a pty (rc=%s)" % rc)
    rec2 = wait_pending(m2)
    out(rec2 is not None, "allow once does not cover the next sudo in the same session (asked again)")
    if rec2:
        rc, txt = pty_run(["approve", rec2["id"]], answer="wrong")
        out(rc == 1 and "Not approved" in txt and wait_pending(m2, 5) is not None, "a mistyped id approves nothing")
        rc, txt = pty_run(["deny", rec2["id"]])
        out(rc == 0 and "Denied" in txt, "sbox deny <id> on a pty (rc=%s)" % rc)
    rc, so, se = finish(p)
    out(so.splitlines()[:1] == ["0"] and "second=1" in so and "denied by user" in se,
        "first sudo ran as root, second was denied (out=%r err=%r)" % (so, se.strip()[-200:]))

    # timeout: nobody answers
    mt = tag + "-timeout"
    p = sudo(mt, "true")
    out(wait_pending(mt) is not None, "timeout: request listed")
    rc, so, se = finish(p, timeout=200)
    d = recent_for(mt)
    out(rc != 0 and "timed out waiting for approval on your Mac" in se and d is not None and d.get("decision") == "timeout",
        "timeout: unanswered request refused and recorded (%s)" % (d,))

    # sudo -n with the broker up: denied at once by the host, never listed
    mn = tag + "-n"
    t0 = time.time()
    rc, so, se = finish(sudo(mn, "true", noninteractive=True), timeout=60)
    d = recent_for(mn)
    out(rc != 0 and "denied by user" in se and time.time() - t0 < 15 and d and d.get("decided_by") == "noninteractive",
        "sudo -n without a window is denied at once by the host (%.1fs, %s)" % (time.time() - t0, d))

    # window: session A covered, session B not, revoke ends it
    wa1, wa2, wa3, wb = tag + "-wa1", tag + "-wa2", tag + "-wa3", tag + "-wb"
    pa = session('s() { m="$1"; shift; sudo "$@" -- /bin/sh -c \'exec "$@"\' "$m" true; }; '
                 's "$1"; echo "a1=$?"; sleep 3; s "$2"; echo "a2=$?"; sleep 3; s "$4" -n; echo "an=$?"; '
                 'sleep 30; s "$3"; echo "a3=$?"', wa1, wa2, wa3, tag + "-wan")
    rec = wait_pending(wa1)
    if rec:
        rc, txt = pty_run(["approve", rec["id"], "--window"], answer=rec["id"])
        out(rc == 0 and "15 minutes" in txt, "sbox approve --window (rc=%s)" % rc)
    time.sleep(8)
    d2 = recent_for(wa2)
    out(d2 is not None and d2.get("decided_by") == "window", "the same session inside the window is allowed without asking (%s)" % (d2,))
    pb = sudo(wb, "true")
    recb = wait_pending(wb)
    out(recb is not None, "another session (B) is still asked while A has a window")
    if recb:
        pty_run(["deny", recb["id"]])
    finish(pb)
    snap = snapshot()
    wins = [w for w in snap.get("windows", []) if w.get("instance") == inst]
    rv = rpc("approvals.revoke", {"vm_id": wins[0]["vm_id"], "session_key": wins[0]["session_key"]}) if wins else {}
    out(rv.get("revoked") is True, "approvals.revoke ends the window")
    rec3 = wait_pending(wa3, 60)
    out(rec3 is not None, "after revoke the same session is asked again")
    if rec3:
        pty_run(["deny", rec3["id"]])
    rc, so, se = finish(pa)
    out("a1=0" in so and "a2=0" in so and "an=0" in so and "a3=1" in so,
        "window session results: allowed, allowed, sudo -n allowed inside the window, denied after revoke (%r)" % so)

    # relay killed: the broker reconnects and the request can still be denied
    kill = subprocess.run(["pkill", "-TERM", "-P", str(broker.pid), "-f", "approval-host.sock"])
    out(kill.returncode == 0, "killed the broker's relay")
    mk = tag + "-relay"
    p = sudo(mk, "true")
    reck = wait_pending(mk, 90)
    out(reck is not None, "relay reconnected and re-listed the pending request")
    if reck:
        pty_run(["deny", reck["id"]])
    rc, so, se = finish(p)
    out(rc != 0 and "denied by user" in se, "deny after relay reconnect (rc=%s err=%r)" % (rc, se.strip()[-200:]))

    # broker stopped: the CLI opens its own relay and signs directly
    stop_broker()
    out(not os.path.exists(os.path.join(STATE, "broker.sock")), "broker stopped")
    md = tag + "-direct"
    p = sudo(md, "id", "-u")
    recd = None
    end = time.time() + 60
    while recd is None and time.time() < end:
        snap = snapshot()
        recd = next((r for r in snap.get("pending", []) if md in r.get("command_line", "")), None)
        time.sleep(1)
    out(recd is not None and snap.get("source") == "direct", "without the broker 'sbox approvals' reads the VM directly")
    if recd:
        rc, txt = pty_run(["approve", recd["id"], "--window"], answer=recd["id"])
        out(rc != 0 and "needs the sbox broker" in txt, "--window is refused without the broker")
        rc, txt = pty_run(["approve", recd["id"]], answer=recd["id"])
        out(rc == 0 and "Approved" in txt, "sbox approve works without the broker (rc=%s)" % rc)
    rc, so, se = finish(p)
    out(rc == 0 and so.strip() == "0", "direct approval ran the command as root (rc=%s out=%r)" % (rc, so.strip()))
    log = os.path.join(STATE, "approvals.log")
    out(os.path.exists(log) and oct(os.stat(log).st_mode & 0o777) == "0o600", "approvals.log exists and is 0600")
finally:
    stop_broker()
PYEOF
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$line" == "ok "* ]]; then pass "${line#ok }"; else fail "${line#BAD }"; fi
  done < <(python3 "$CLI_DRIVER" "$INSTANCE" "$SBOX_CLI" 2>&1 || echo "BAD CLI driver crashed")
  echo "Layer 1 Guest Sudo Approval (CLI) Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
  [[ "$FAIL_COUNT" -eq 0 ]]
  exit $?
fi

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
        boot = subprocess.run(SHELL + ["cat", "/proc/sys/kernel/random/boot_id"], capture_output=True, text=True).stdout
        boot = boot.strip().replace("-", "").lower()
        sk = str(req.get("session_key") or "")
        out(len(boot) == 32 and sk.startswith(boot + ":") and sk.count(":") == 2,
            "allow: session key is boot_id:pid:starttime (%r)" % sk)
        out(r.hello.get("boot_id") == boot, "allow: hello carries the guest boot id")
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
elif case == "envset":
    # Environment variables and -g never reach the Mac: refused by sudoers (NOSETENV) or the plugin.
    r = Relay()
    tries = [
        ("-E", ["sudo", "-E"]),
        ("--preserve-env", ["sudo", "--preserve-env"]),
        ("--preserve-env=LIST", ["env", "LD_PRELOAD=/nonexistent.so", "sudo", "--preserve-env=LD_PRELOAD"]),
        ("VAR=value", ["sudo", "LD_PRELOAD=/nonexistent.so"]),
        ("-g", ["sudo", "-g", "root"]),
    ]
    for label, pre in tries:
        m = "%s-%s" % (marker, label.strip("-=").replace("=", "").lower())
        p = subprocess.Popen(SHELL + pre + ["--", "/bin/sh", "-c", 'exec "$@"', m, "true"], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        rc, _, se = finish(p, timeout=30)
        ann = request_for(r, m, timeout=3)
        out(rc != 0 and ann is None and "not allowed" in se,
            "sudo %s refused before any prompt (rc=%s err=%r)" % (label, rc, se.strip()[:200]))
        if ann:
            r.send(decision(ann, "deny", sign(message(ann, "deny"))))
        time.sleep(2.5)
    # Exported variables are stripped by env_reset, so ordinary use still prompts.
    m = marker + "-exported"
    p = subprocess.Popen(SHELL + ["env", "SBOX_L1_JUNK=1", "LC_ALL=C.UTF-8", "DISPLAY=:9", "sudo", "--", "/bin/sh", "-c",
                                  'exec "$@"', m, "true"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True)
    ann = request_for(r, m, timeout=30)
    if ann:
        r.send(decision(ann, "deny", sign(message(ann, "deny"))))
    rc, _, se = finish(p)
    out(ann is not None and "denied by user" in se, "exported variables (stripped by env_reset) still reach the Mac (err=%r)" % se.strip()[:200])
    lst = subprocess.run(SHELL + ["sudo", "-n", "-l"], capture_output=True, text=True)
    out("NOSETENV" in lst.stdout, "sudo -l shows the NOSETENV rule from 99-sbox")
    r.close()
elif case == "fakesshd":
    # A process the guest user names "sshd" is not a session root: both requests share one session key.
    r = Relay()
    script = ('m="$1"; d="$(mktemp -d)"; cp /bin/bash "$d/sshd"; '
              'sudo -- /bin/sh -c \'exec "$@"\' "$m-outer" true & sleep 3; '
              '"$d/sshd" -c \'sudo -- /bin/sh -c "exec \\"\\$@\\"" "$1" true\' _ "$m-inner"; wait; rm -rf "$d"')
    p = subprocess.Popen(SHELL + ["bash", "-c", script, "_", marker], stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    outer = request_for(r, marker + "-outer")
    inner = request_for(r, marker + "-inner")
    keys = []
    for ann in (outer, inner):
        if ann:
            keys.append(json.loads(base64.b64decode(ann["req_b64"])).get("session_key"))
            r.send(decision(ann, "deny", sign(message(ann, "deny"))))
    finish(p)
    out(len(keys) == 2 and keys[0] and keys[0] == keys[1],
        "a process named sshd by the guest user does not start a new session (%r)" % (keys,))
    r.close()
elif case == "readers":
    # Readers beyond the limit are refused; established readers (the Mac relay) are never evicted.
    r = Relay()
    extra, refused = [], None
    for _ in range(12):
        x = subprocess.Popen(SHELL + ["socat", "-", "UNIX-CONNECT:/run/sbox/approval-host.sock"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        first = x.stdout.readline()
        try:
            msg = json.loads(first.decode("utf-8")) if first else {}
        except ValueError:
            msg = {}
        if msg.get("type") == "error":
            refused = msg
            x.terminate()
            break
        extra.append(x)
    out(refused is not None and "too many readers" in refused.get("error", ""),
        "a reader beyond the limit is refused (%r after %d extra readers)" % (refused, len(extra)))
    p = sudo(marker, "true")
    ann = request_for(r, marker)
    out(ann is not None, "the first reader (as the Mac relay) still receives requests when the slots are full")
    if ann:
        r.send(decision(ann, "deny", sign(message(ann, "deny"))))
    finish(p)
    for x in extra:
        x.terminate()
    r.close()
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

  # 4b. Review fixes: environment variables and -g, fake sshd session roots, reader limit
  run_case envset
  run_case fakesshd
  run_case readers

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
