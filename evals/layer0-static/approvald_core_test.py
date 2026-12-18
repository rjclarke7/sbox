"""Layer 0: sbox-approvald protocol core (extracted from lima-dev.yaml) with real ssh-keygen signatures.

Usage: approvald_core_test.py <lima-dev.yaml> <tmpdir>. Prints one "ok <label>" or "BAD <label>" per check.
"""
import base64, hashlib, importlib.machinery, importlib.util, json, os, subprocess, sys

yaml_path, tmp = sys.argv[1], sys.argv[2]
text = open(yaml_path, encoding="utf-8").read()
a = text.index("<<'SBOX_APPROVALD_EOF'\n") + len("<<'SBOX_APPROVALD_EOF'\n")
b = text.index("\n      SBOX_APPROVALD_EOF\n", a)
src = "\n".join(ln[6:] for ln in text[a:b].split("\n")) + "\n"
mod_path = os.path.join(tmp, "approvald_mod.py")
with open(mod_path, "w", encoding="utf-8") as fh:
    fh.write(src)
loader = importlib.machinery.SourceFileLoader("approvald_mod", mod_path)
spec = importlib.util.spec_from_loader("approvald_mod", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)
m.VERIFY_DIR = os.path.join(tmp, "verify")

results = []


def check(label, cond):
    results.append(("ok " if cond else "BAD ") + label)


def keygen(name):
    path = os.path.join(tmp, name)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", path], check=True)
    return path


host_key, other_key = keygen("host"), keygen("other")
signers = os.path.join(tmp, "signers")
with open(signers, "w", encoding="ascii") as fh:
    pub = open(host_key + ".pub").read().split()
    fh.write('sbox-host namespaces="sbox-sudo-decision@v1" %s %s\n' % (pub[0], pub[1]))


def sign(key, msg):
    r = subprocess.run(["ssh-keygen", "-Y", "sign", "-f", key, "-n", "sbox-sudo-decision@v1"],
                       input=msg, capture_output=True, check=True)
    return r.stdout.decode("ascii")


clock = [1000.0]
core = m.Core("vm-test", 120, lambda msg, sig: m.ssh_keygen_verify(signers, msg, sig), clock=lambda: clock[0])
fields = {"user": "eval", "uid": 501, "runas_uid": 0, "runas_user": "root", "command": "/usr/bin/apt",
          "argv": ["apt", "install", "jq"], "cwd": "/home/eval", "tty": "/dev/pts/0", "noninteractive": False}


def decision(p, verdict, key=host_key, vm_id="vm-test", req_b64=None, nonce=None):
    msg = m.decision_message(vm_id, nonce or p.nonce, req_b64 or p.req_b64, verdict)
    return {"type": "decision", "id": p.rid, "nonce": nonce or p.nonce, "decision": verdict, "sig": sign(key, msg)}


check("decision message format", m.decision_message("vm", "n" * 64, "QUJD", "allow") ==
      ("sbox-sudo-decision v1\nvm\n" + "n" * 64 + "\n" + hashlib.sha256(b"QUJD").hexdigest() + "\nallow").encode())

p1, why = core.new_request(dict(fields), "100:5", "claude", 4242)
check("request created", p1 is not None and why == "")
req = json.loads(base64.b64decode(p1.req_b64))
check("canonical request is sorted compact JSON", base64.b64decode(p1.req_b64).decode() ==
      json.dumps(req, sort_keys=True, separators=(",", ":"), ensure_ascii=True))
check("request binds vm_id, id, nonce and session", req["vm_id"] == "vm-test" and req["id"] == p1.rid and
      req["nonce"] == p1.nonce and req["session_key"] == "100:5" and req["agent"] == "claude")
check("request expires after the timeout", req["expires"] - req["created"] == 120)
ann = p1.announcement("vm-test", clock[0])
check("announcement carries req_sha256", ann["req_sha256"] == hashlib.sha256(p1.req_b64.encode()).hexdigest())

ok, err, _ = core.decide(decision(p1, "allow", key=other_key))
check("signature from another key rejected", not ok and err == "signature rejected" and p1.outcome is None)
forged = decision(p1, "deny")
forged["decision"] = "allow"
ok, err, _ = core.decide(forged)
check("deny signature cannot be replayed as allow", not ok and err == "signature rejected")
ok, err, _ = core.decide(decision(p1, "allow", vm_id="vm-other"))
check("signature for another VM rejected", not ok and err == "signature rejected")
ok, err, _ = core.decide(decision(p1, "allow", req_b64=base64.b64encode(b'{"argv":["true"]}').decode()))
check("signature over an altered request rejected", not ok and err == "signature rejected")
bad = decision(p1, "allow")
bad["nonce"] = "0" * 64
ok, err, _ = core.decide(bad)
check("wrong nonce rejected", not ok and "nonce" in err)

clock[0] += 3
p2, _ = core.new_request(dict(fields), "100:5", "claude", 4243)
cross = decision(p2, "allow")
cross["id"], cross["nonce"] = p1.rid, p1.nonce
ok, err, _ = core.decide(cross)
check("decision signed for another request rejected", not ok and err == "signature rejected" and p1.outcome is None)

good = decision(p1, "allow")
ok, err, _ = core.decide(good)
check("valid allow accepted", ok and p1.outcome == "allow")
ok, err, _ = core.decide(good)
check("second use before cleanup rejected", not ok and err == "already decided")
core.finish(p1, p1.outcome)
ok, err, _ = core.decide(good)
check("replayed decision rejected", not ok and err == "replayed decision")
ok, err, _ = core.decide(decision(p2, "deny"))
check("valid deny accepted", ok and p2.outcome == "deny")
core.finish(p2, p2.outcome)
check("finish keeps the first outcome", core.finish(p2, "timeout") == "deny")

p3, why = core.new_request(dict(fields), "100:5", "claude", 1)
check("one prompt per session every 2 s", p3 is None and why == "busy")
clock[0] += 3
pend = []
for i in range(4):
    clock[0] += 3
    p, _ = core.new_request(dict(fields), "200:1", "codex", i)
    pend.append(p)
clock[0] += 3
p5, why = core.new_request(dict(fields), "200:1", "codex", 9)
check("4 pending per session", all(pend) and p5 is None and why == "busy")
for i in range(12):
    p, _ = core.new_request(dict(fields), "s%d:1" % i, "unknown", i)
    pend.append(p)
p17, why = core.new_request(dict(fields), "other:1", "unknown", 99)
check("16 pending in total", p17 is None and why == "busy")
for p in pend:
    core.finish(p, "cancelled")
ni = dict(fields, noninteractive=True)
pn, _ = core.new_request(ni, "300:1", "claude", 5)
check("sudo -n waits at most 5 s", pn is not None and pn.deadline - clock[0] <= 5)

check("plugin bytes round trip", m.fix_bytes("cafÃ©") == "café")
check("invalid UTF-8 becomes a lone surrogate, not text a user could type",
      m.fix_bytes("ÿ") == "\udcff" and m.fix_bytes("\\xff") == "\\xff")
check("lone surrogates survive the canonical JSON as \\udcNN",
      json.dumps({"a": m.fix_bytes("ÿ")}, ensure_ascii=True) == '{"a": "\\udcff"}')
line = b'{"v":1,"user":"eval","uid":501,"runas_uid":0,"command":"/usr/bin/apt","argv":["apt","caf\\u00c3\\u00a9\\u001b"],"cwd":"/","tty":"","noninteractive":false}'
parsed = m.parse_plugin_request(line)
check("plugin request parsed", parsed["argv"] == ["apt", "café\x1b"] and parsed["runas_user"] in ("root", "") and parsed["noninteractive"] is False)
try:
    m.parse_plugin_request(b'{"v":1,"user":"x","uid":"501","runas_uid":0,"command":"c","argv":["a"],"cwd":"/","tty":"","noninteractive":false}')
    check("plugin request with a string uid refused", False)
except ValueError:
    check("plugin request with a string uid refused", True)
ok, err, _ = core.decide({"type": "decision", "id": "zz", "nonce": "x", "decision": "allow", "sig": "x"})
check("malformed decision refused without verification", not ok and err == "bad id")

# Session keys: boot id prefix, and only a genuine (root-backed) sshd counts as a session root
BOOT = "ab" * 16
procs = {}  # pid -> (comm, ppid, start, (ruid, euid))


def fake_stat(pid):
    if pid not in procs:
        raise OSError("no such process")
    c, pp, st, _ = procs[pid]
    return c, pp, st


def fake_uids(pid):
    if pid not in procs:
        raise OSError("no such process")
    return procs[pid][3]


m._stat, m._uids = fake_stat, fake_uids
procs.update({
    1: ("systemd", 0, 1, (0, 0)),
    10: ("sshd", 1, 5, (0, 0)),               # listener
    20: ("sshd-session", 10, 50, (0, 0)),      # [priv] monitor
    21: ("sshd-session", 20, 51, (501, 501)),  # user@notty (privilege separated)
    30: ("bash", 21, 60, (501, 501)),          # channel child: the session root
    31: ("claude", 30, 61, (501, 501)),
    40: ("sshd", 31, 70, (501, 501)),          # guest user's fake "sshd"
    41: ("bash", 40, 71, (501, 501)),
    42: ("sudo", 41, 72, (501, 501)),
    50: ("sshd-session", 31, 80, (501, 501)),  # fake user sshd whose parent is not a root sshd
    51: ("sudo", 50, 81, (501, 501)),
    60: ("sudo", 1, 90, (501, 501)),           # daemonised
})
check("session key is boot_id:pid:starttime of the ssh channel child", m.session_key_of(31, BOOT) == BOOT + ":30:60")
check("a user process named sshd is not a session root", m.session_key_of(42, BOOT) == BOOT + ":30:60")
check("a user sshd-session without a root sshd parent is not a session root", m.session_key_of(51, BOOT) == BOOT + ":30:60")
check("a daemonised caller has no session", m.session_key_of(60, BOOT) is None)
check("no boot id means no session key", m.session_key_of(31, "") is None)
procs[21] = ("sshd-session", 20, 51, (0, 0))
procs[20] = ("bash", 10, 50, (501, 501))
check("a root sshd parent counts on its own", m.session_key_of(31, BOOT) == BOOT + ":30:60")
bootf = os.path.join(tmp, "boot_id")
with open(bootf, "w") as fh:
    fh.write("0123ABCD-89ab-cdef-0123-456789abcdef\n")
check("boot id read from /proc format, lower case without dashes", m.read_boot_id(bootf) == "0123abcd89abcdef0123456789abcdef")
with open(bootf, "w") as fh:
    fh.write("not-a-boot-id\n")
check("a malformed boot id is ignored", m.read_boot_id(bootf) == "")

# Readers: refused when full, never evicted


class FakeReader(object):
    def __init__(self):
        self.alive = True

    def close(self):
        self.alive = False


d = m.Daemon(core, BOOT)
first = [FakeReader() for _ in range(m.MAX_READERS)]
check("readers admitted up to MAX_READERS", all(d.register_reader(r) for r in first))
extra = FakeReader()
check("a reader beyond MAX_READERS is refused", d.register_reader(extra) is False)
check("no established reader is evicted", all(r.alive for r in first) and len(d.readers) == m.MAX_READERS)
first[0].close()
check("a slot frees when a reader goes away", d.register_reader(FakeReader()) is True)
print("\n".join(results))
