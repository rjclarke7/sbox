"""Layer 0: host side of guest sudo approval (scripts/sbox) against the real guest core from lima-dev.yaml.

Usage: approvals_host_test.py <sbox> <lima-dev.yaml> <tmpdir>. Prints one "ok <label>" or "BAD <label>" per check.
Signatures are real (ssh-keygen); the relay is a fake that hands decisions straight to the guest's Core.
"""
import asyncio, base64, hashlib, importlib.machinery, importlib.util, json, os, stat, subprocess, sys, threading, time

sbox_path, yaml_path, tmp = sys.argv[1], sys.argv[2], sys.argv[3]
os.environ["AGENT_SANDBOX_STATE_ROOT"] = os.path.join(tmp, "state")
os.environ["LIMA_HOME"] = os.path.join(tmp, "lima")
os.makedirs(os.environ["AGENT_SANDBOX_STATE_ROOT"], mode=0o700, exist_ok=True)


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


S = load("sbox_mod", sbox_path)
text = open(yaml_path, encoding="utf-8").read()
a = text.index("<<'SBOX_APPROVALD_EOF'\n") + len("<<'SBOX_APPROVALD_EOF'\n")
b = text.index("\n      SBOX_APPROVALD_EOF\n", a)
gpath = os.path.join(tmp, "approvald_guest.py")
with open(gpath, "w", encoding="utf-8") as fh:
    fh.write("\n".join(ln[6:] for ln in text[a:b].split("\n")) + "\n")
G = load("approvald_guest", gpath)
G.VERIFY_DIR = os.path.join(tmp, "verify")

results = []


def check(label, cond):
    results.append(("ok " if cond else "BAD ") + label)


def keygen(name):
    path = os.path.join(tmp, name)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", path], check=True)
    return path


host_key = keygen("host_ed25519")
signers = os.path.join(tmp, "signers")
pub = open(host_key + ".pub").read().split()
with open(signers, "w", encoding="ascii") as fh:
    fh.write('sbox-host namespaces="sbox-sudo-decision@v1" %s %s\n' % (pub[0], pub[1]))

VM = "0123456789abcdef0123456789abcdef"
gclock = [1000.0]
core = G.Core(VM, 120, lambda msg, sig: G.ssh_keygen_verify(signers, msg, sig), clock=lambda: gclock[0])
hclock = [5000.0]
audit_path = os.path.join(tmp, "state", "approvals.log")
notified = []


class FakeRelay(object):
    """Hands each decision to the guest Core and feeds the ack back, like approvald would."""

    def __init__(self, mgr, inst):
        self.mgr, self.inst, self.sent = mgr, inst, []

    def send(self, data):
        msg = json.loads(data.decode("ascii"))
        self.sent.append(msg)
        ok, err, rid = core.decide(msg)
        if ok:  # what approvald's plugin thread does once the waiter wakes
            core.finish(core.pending[rid], core.pending[rid].outcome)
        self.mgr.handle_line(self.inst, (json.dumps({"type": "ack", "id": rid, "ok": ok, "error": err}) + "\n").encode())


def new_manager(audit=True):
    mgr = S._ApprovalManager(
        S.make_approval_signer(host_key),
        audit=S._ApprovalAudit(audit_path) if audit else None,
        notify=lambda inst, rec: notified.append(rec["id"]),
        clock=lambda: hclock[0], wall=lambda: 1766000000.0 + hclock[0], ack_timeout=5.0, log=lambda m: None,
    )
    relay = FakeRelay(mgr, "sbox-dev")
    mgr.attach("sbox-dev", VM, relay.send)
    ok = mgr.handle_line("sbox-dev", json.dumps({"type": "hello", "proto": "sbox-sudo/1", "vm_id": VM, "timeout": 120,
                                                 "signer": True}).encode())
    return mgr, relay, ok


FIELDS = {"user": "eval", "uid": 501, "runas_uid": 0, "runas_user": "root", "command": "/usr/bin/apt",
          "argv": ["apt", "install", "jq"], "cwd": "/home/eval", "tty": "/dev/pts/0", "noninteractive": False}


def guest_request(session_key, noninteractive=False, argv=None):
    gclock[0] += 3  # past the guest's per-session prompt interval
    f = dict(FIELDS, noninteractive=noninteractive)
    if argv is not None:
        f["argv"] = argv
    p, why = core.new_request(f, session_key, "claude", 4242)
    assert p is not None, why
    return p, p.announcement(VM, gclock[0])


def feed(mgr, ann):
    return mgr.handle_line("sbox-dev", (json.dumps(ann) + "\n").encode())


# 1. Signature message bytes are the guest's own
for args in ((VM, "a" * 64, "QUJD", "allow"), ("vm-x", "0" * 64, "eyJ2IjoxfQ==", "deny")):
    check("decision message bytes match the guest's decision_message %s" % args[3],
          S.approval_decision_message(*args) == G.decision_message(*args))

mgr, relay, hello_ok = new_manager()
check("hello with the expected vm_id keeps the relay", hello_ok and mgr.connected("sbox-dev"))

# 2. Allow once: the host signature verifies in the guest; single use
p1, ann1 = guest_request("100:1")
feed(mgr, ann1)
check("interactive request is pending and notified", mgr.find(p1.rid) is not None and notified == [p1.rid])
res = mgr.decide(p1.rid, p1.nonce, "once", "cli")
check("decide once: guest Core accepted the host signature (%s)" % res.get("error"), res.get("ok") is True and p1.outcome == "allow")
check("decided request leaves the pending list", mgr.find(p1.rid) is None)
res2 = mgr.decide(p1.rid, p1.nonce, "once", "cli")
check("second decision for the same id refused on the host", res2.get("ok") is False)
check("recent records the user decision", mgr.snapshot()["recent"][0]["decided_by"] == "user:cli")

# 3. Deny
p2, ann2 = guest_request("100:1")
feed(mgr, ann2)
res = mgr.decide(p2.rid, p2.nonce, "deny", "menubar")
check("decide deny is signed and accepted as deny", res.get("ok") is True and p2.outcome == "deny")
p2b, ann2b = guest_request("100:1")
feed(mgr, ann2b)
check("wrong nonce refused", mgr.decide(p2b.rid, "f" * 64, "once").get("ok") is False and p2b.outcome is None)
check("bad decision word refused", mgr.decide(p2b.rid, p2b.nonce, "allow").get("ok") is False)
mgr.decide(p2b.rid, p2b.nonce, "deny")

# 4. vm_id mismatch and tampering
p3, ann3 = guest_request("100:1")
bad = dict(ann3, vm_id="other-vm")
feed(mgr, bad)
check("request with another vm_id is dropped", mgr.find(p3.rid) is None)
req = json.loads(base64.b64decode(ann3["req_b64"]))
req["vm_id"] = "other-vm"
forged_b64 = base64.b64encode(json.dumps(req, sort_keys=True, separators=(",", ":")).encode()).decode()
feed(mgr, dict(ann3, req_b64=forged_b64, req_sha256=hashlib.sha256(forged_b64.encode()).hexdigest()))
check("request whose canonical vm_id differs from the relay's is dropped", mgr.find(p3.rid) is None)
feed(mgr, dict(ann3, req_sha256="0" * 64))
check("request with a req_sha256 mismatch is dropped", mgr.find(p3.rid) is None)
feed(mgr, dict(ann3, id="deadbeef"))
check("request whose id differs from the canonical request is dropped", mgr.find("deadbeef") is None)
m2 = S._ApprovalManager(S.make_approval_signer(host_key), log=lambda m: None)
m2.attach("sbox-dev", VM, lambda d: None)
check("hello with another vm_id closes the relay",
      m2.handle_line("sbox-dev", json.dumps({"type": "hello", "proto": "sbox-sudo/1", "vm_id": "evil"}).encode()) is False)
m2.attach("sbox-dev", VM, lambda d: None)
m2.handle_line("sbox-dev", (json.dumps(ann3) + "\n").encode())
check("requests before hello are ignored", m2.find(p3.rid) is None)
feed(mgr, ann3)
mgr.decide(p3.rid, p3.nonce, "deny")

# 5. Windows: scope to (vm_id, session_key), null never windows, expiry, revoke
pa, anna = guest_request("100:1")
feed(mgr, anna)
res = mgr.decide(pa.rid, pa.nonce, "window", "cli")
check("window decision allows the request (%s)" % res.get("error"), res.get("ok") is True and pa.outcome == "allow" and res.get("window"))
pa2, anna2 = guest_request("100:1")
before = len(notified)
feed(mgr, anna2)
check("same session inside the window is auto-allowed, verified by the guest, without a prompt",
      pa2.outcome == "allow" and mgr.find(pa2.rid) is None and len(notified) == before)
check("auto-allow is recorded as decided by the window", mgr.snapshot()["recent"][0]["decided_by"] == "window")
pb, annb = guest_request("200:2")
feed(mgr, annb)
check("another session (B) still prompts", mgr.find(pb.rid) is not None and pb.outcome is None)
mgr.decide(pb.rid, pb.nonce, "deny")
pn, annn = guest_request(None)
feed(mgr, annn)
check("a request with no session key is never covered by a window", mgr.find(pn.rid) is not None and pn.outcome is None)
check("a request with no session key cannot open a window", mgr.decide(pn.rid, pn.nonce, "window").get("ok") is False)
mgr.decide(pn.rid, pn.nonce, "deny")
check("windows are keyed by vm_id too", (VM, "100:1") in mgr.windows and ("other-vm", "100:1") not in mgr.windows)
hclock[0] += 15 * 60 + 1
mgr.prune()
pe, anne = guest_request("100:1")
feed(mgr, anne)
check("after 15 minutes the window has expired and the session prompts again", mgr.find(pe.rid) is not None and pe.outcome is None)
res = mgr.decide(pe.rid, pe.nonce, "window")
check("reopened window", res.get("ok") is True)
check("revoke removes the window", mgr.revoke(VM, "100:1") is True and not mgr.windows)
pr, annr = guest_request("100:1")
feed(mgr, annr)
check("after revoke the session prompts again", mgr.find(pr.rid) is not None and pr.outcome is None)
mgr.decide(pr.rid, pr.nonce, "deny")

# 6. sudo -n never prompts: deny at once without a window, allow inside one
before = len(notified)
pni, annni = guest_request("300:3", noninteractive=True)
feed(mgr, annni)
check("sudo -n without a window is denied at once, never pending, never notified",
      pni.outcome == "deny" and mgr.find(pni.rid) is None and len(notified) == before)
check("sudo -n deny is recorded as the noninteractive rule", mgr.snapshot()["recent"][0]["decided_by"] == "noninteractive")
pw, annw = guest_request("300:3")
feed(mgr, annw)
mgr.decide(pw.rid, pw.nonce, "window")
pni2, annni2 = guest_request("300:3", noninteractive=True)
feed(mgr, annni2)
check("sudo -n inside a window is allowed at once", pni2.outcome == "allow" and len(notified) == before + 1)
mgr.revoke(VM, "300:3")
pnn, annnn = guest_request(None, noninteractive=True)
feed(mgr, annnn)
check("sudo -n with no session is denied at once", pnn.outcome == "deny")

# 7. resolved from the guest (timeout) is recorded; relay loss clears pending
pt, annt = guest_request("400:4")
feed(mgr, annt)
mgr.handle_line("sbox-dev", json.dumps({"type": "resolved", "id": pt.rid, "outcome": "timeout"}).encode())
snap = mgr.snapshot()
check("guest timeout clears the request and is recorded", mgr.find(pt.rid) is None and snap["recent"][0]["decision"] == "timeout"
      and snap["recent"][0]["decided_by"] == "guest")
check("recent keeps at most 10 decisions", len(snap["recent"]) == 10)
pd, annd = guest_request("400:4")
feed(mgr, annd)
seq0 = mgr.seq
mgr.detach("sbox-dev")
check("relay loss drops pending requests and bumps seq", mgr.find(pd.rid) is None and mgr.seq > seq0)
check("decide with no relay fails cleanly", mgr.decide(pd.rid, pd.nonce, "deny").get("ok") is False)

# 8. Inert rendering and caps
txt, cut = S.approval_inert("a\x1b[31mb‮c​\n\x00 ")
check("inert rendering escapes ESC, bidi, zero-width, NUL, newline and line separators",
      "\x1b" not in txt and "‮" not in txt and "​" not in txt and "\x00" not in txt and "\n" not in txt
      and "\\u001b" in txt and "\\u202e" in txt and "\\n" in txt and not cut)
txt, cut = S.approval_inert("x" * 5000, 100)
check("inert rendering caps length and flags truncation", len(txt) == 100 and cut)
mgr3, relay3, _ = new_manager(audit=False)
pl, annl = guest_request("500:5", argv=["echo", "\x1b]0;pwned\x07", "y" * 9000] + ["z"] * 300)
feed(mgr3, annl)
rec = mgr3.find(pl.rid)
check("long or hostile argv is rendered inert and flagged truncated",
      rec is not None and rec["truncated"] and len(rec["argv"]) == 256 and "\x1b" not in rec["command_line"]
      and "\x07" not in rec["command_line"])
pub_rec = mgr3.snapshot()["pending"][0]
check("public view carries no req_b64 and no key material", "req_b64" not in pub_rec and "PRIVATE" not in json.dumps(mgr3.snapshot()))

# 9. Audit log
st = os.stat(audit_path)
lines = [json.loads(ln) for ln in open(audit_path, encoding="ascii")]
check("audit log is 0600", stat.S_IMODE(st.st_mode) == 0o600)
check("audit log lines carry time, vm, id, argv, cwd, agent, decision, decided_by, window",
      lines and all(set(("time", "vm", "id", "argv", "cwd", "agent", "decision", "decided_by", "window")) <= set(ln) for ln in lines))
small = S._ApprovalAudit(os.path.join(tmp, "small.log"), max_bytes=300)
for i in range(10):
    small.write({"i": i, "pad": "p" * 50})
check("audit log rotates to .1 and stays 0600",
      os.path.exists(os.path.join(tmp, "small.log.1")) and os.path.getsize(os.path.join(tmp, "small.log")) <= 300
      and stat.S_IMODE(os.stat(os.path.join(tmp, "small.log.1")).st_mode) == 0o600)
os.symlink(os.path.join(tmp, "elsewhere"), os.path.join(tmp, "link.log"))
_saved_err, sys.stderr = sys.stderr, open(os.devnull, "w")
S._ApprovalAudit(os.path.join(tmp, "link.log")).write({"x": 1})
sys.stderr = _saved_err
check("audit log refuses a symlink", not os.path.exists(os.path.join(tmp, "elsewhere")))

# 10. Instance params (expected vm_id) from lima.yaml
inst_dir = os.path.join(tmp, "lima", "sbox-dev")
os.makedirs(inst_dir)
with open(os.path.join(inst_dir, "lima.yaml"), "w") as fh:
    fh.write('images: []\nparam:\n  SBOX_SUDO_MODE: approve\n  SBOX_VM_ID: "%s"\n  SBOX_APPROVAL_PUBKEY: ""\nprovision: []\n' % VM)
check("expected vm_id is read from the instance's lima.yaml params", S.approval_expected_vm_id("sbox-dev") == VM)
with open(os.path.join(inst_dir, "lima.yaml"), "w") as fh:
    fh.write('param:\n  SBOX_SUDO_MODE: open\n  SBOX_VM_ID: "%s"\n' % VM)
check("open-mode instances get no relay", S.approval_expected_vm_id("sbox-dev") is None)
open(os.path.join(inst_dir, "ssh.config"), "w").write("Host lima-sbox-dev\n")
cmd = S.approval_relay_cmd("sbox-dev")
check("relay is plain ssh without a control master, to the approval host socket",
      "ControlMaster=no" in cmd and "ControlPath=none" in cmd and cmd[-1] == "UNIX-CONNECT:/run/sbox/approval-host.sock")

# 11. Broker RPC: wait long-polls, wakes on change, and the idle reaper ignores relays
import inspect
idle_src = inspect.getsource(S._SboxBroker._idle_check)
check("idle check does not count approval relays as activity", "_appr" not in idle_src and "approvals" not in idle_src)


async def rpc_checks():
    br = S._SboxBroker(os.environ["AGENT_SANDBOX_STATE_ROOT"])
    br._appr_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    m4, r4, _ = new_manager(audit=False)
    m4._on_change = lambda: loop.call_soon_threadsafe(br._approvals_changed)
    br.approvals = m4
    first = await br._dispatch_rpc("approvals.list", {})
    t0 = time.monotonic()
    quick = await br._dispatch_rpc("approvals.wait", {"since_seq": first["seq"] - 1, "timeout": 5})
    check("approvals.wait returns at once when seq differs", quick["ok"] and time.monotonic() - t0 < 1)
    t0 = time.monotonic()
    idle = await br._dispatch_rpc("approvals.wait", {"since_seq": first["seq"], "timeout": 0.3})
    check("approvals.wait times out with the same seq", idle["seq"] == first["seq"] and time.monotonic() - t0 >= 0.25)
    pq, annq = guest_request("600:6")
    loop.call_later(0.2, lambda: threading.Thread(target=feed, args=(m4, annq)).start())
    t0 = time.monotonic()
    woke = await br._dispatch_rpc("approvals.wait", {"since_seq": first["seq"], "timeout": 20})
    check("approvals.wait wakes on a new request with pending, windows and recent",
          time.monotonic() - t0 < 5 and woke["seq"] > first["seq"] and woke["pending"][0]["id"] == pq.rid
          and "windows" in woke and "recent" in woke)
    bad = await br._dispatch_rpc("approvals.decide", {"id": pq.rid, "nonce": pq.nonce, "decision": "allow"})
    check("approvals.decide rejects decision words other than deny, once, window", bad["ok"] is False)
    good = await br._dispatch_rpc("approvals.decide", {"id": pq.rid, "nonce": pq.nonce, "decision": "window", "by": "menubar"})
    check("approvals.decide window over RPC (%s)" % good.get("error"), good["ok"] and pq.outcome == "allow")
    rv = await br._dispatch_rpc("approvals.revoke", {"vm_id": VM, "session_key": "600:6"})
    check("approvals.revoke over RPC", rv == {"ok": True, "revoked": True})

asyncio.run(rpc_checks())

# 11b. The broker's real relay task (asyncio subprocess, writes from worker threads) against a fake guest
fake_guest = os.path.join(tmp, "fake_guest.py")
with open(fake_guest, "w") as fh:
    fh.write("""import importlib.machinery, importlib.util, json, sys
loader = importlib.machinery.SourceFileLoader("g", %r)
spec = importlib.util.spec_from_loader("g", loader); G = importlib.util.module_from_spec(spec); loader.exec_module(G)
G.VERIFY_DIR = %r
core = G.Core(%r, 120, lambda m, s: G.ssh_keygen_verify(%r, m, s))
def w(o):
    sys.stdout.write(json.dumps(o) + "\\n"); sys.stdout.flush()
w({"type": "hello", "proto": "sbox-sudo/1", "vm_id": core.vm_id, "timeout": 120, "signer": True})
f = {"user": "eval", "uid": 501, "runas_uid": 0, "runas_user": "root", "command": "/bin/true",
     "argv": ["true", "relay-e2e"], "cwd": "/", "tty": "", "noninteractive": False}
p, _ = core.new_request(f, "700:7", "codex", 7)
w(p.announcement(core.vm_id, core.clock()))
line = sys.stdin.readline()
ok, err, rid = core.decide(json.loads(line))
w({"type": "ack", "id": rid, "ok": ok, "error": err})
w({"type": "resolved", "id": rid, "outcome": p.outcome or "cancelled"})
sys.stdin.readline()
""" % (gpath, G.VERIFY_DIR, VM, signers))


async def relay_checks():
    br = S._SboxBroker(os.environ["AGENT_SANDBOX_STATE_ROOT"])
    br._appr_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    br.approvals = S._ApprovalManager(S.make_approval_signer(host_key), log=lambda m: None,
                                      on_change=lambda: loop.call_soon_threadsafe(br._approvals_changed))
    orig = S.approval_relay_cmd
    S.approval_relay_cmd = lambda inst: [sys.executable, "-I", fake_guest]
    try:
        task = asyncio.create_task(br._run_approval_relay("sbox-dev", VM))
        snap = {"seq": -1, "pending": []}
        end = time.monotonic() + 20
        while not snap["pending"] and time.monotonic() < end:
            snap = await br._dispatch_rpc("approvals.wait", {"since_seq": snap["seq"], "timeout": 2})
        rec = snap["pending"][0] if snap["pending"] else None
        check("broker relay task lists the fake guest's request", rec is not None and rec["argv"] == ["true", "relay-e2e"])
        if rec:
            res = await br._dispatch_rpc("approvals.decide", {"id": rec["id"], "nonce": rec["nonce"], "decision": "once", "by": "cli"})
            check("broker relay task: decision signed, written to the relay and acked by the guest (%s)" % res.get("error"),
                  res.get("ok") is True)
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        check("relay task cleans up on cancel", not br.approvals.connected("sbox-dev"))
    finally:
        S.approval_relay_cmd = orig

_saved_err, sys.stderr = sys.stderr, open(os.devnull, "w")
try:
    asyncio.run(relay_checks())
finally:
    sys.stderr = _saved_err

# 12. approve and deny refuse without a TTY
env = dict(os.environ)
for sub in (["approve", "deadbeef"], ["deny", "deadbeef"]):
    r = subprocess.run([sys.executable, sbox_path] + sub, stdin=subprocess.DEVNULL, capture_output=True, text=True, env=env)
    check("sbox %s refuses without a TTY (rc=%s)" % (sub[0], r.returncode), r.returncode == 2 and "real terminal" in r.stderr)

print("\n".join(results))
