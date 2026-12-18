#!/usr/bin/python3 -I
"""sbox-approvald: guest half of the sbox sudo approval protocol, version 1.

Sockets (created by this daemon in /run/sbox, systemd RuntimeDirectory, 0755):
  approvald.sock       0600 root. The sudo plugin only (SO_PEERCRED uid 0).
  approval-host.sock   0666. Untrusted: anything in the guest may connect, read
                       pending requests and send decisions. The Mac relay is
                       `ssh ... socat - UNIX-CONNECT:/run/sbox/approval-host.sock`.

Host socket, daemon -> reader (one JSON object per line, UTF-8):
  {"type":"hello","proto":"sbox-sudo/1","vm_id":S,"boot_id":S,"timeout":N,"signer":B}
  {"type":"request","vm_id":S,"id":S,"nonce":S,"req_b64":S,"req_sha256":S,"expires_in":N}
  {"type":"resolved","id":S,"outcome":"allow"|"deny"|"timeout"|"cancelled"}
  {"type":"ack","id":S,"ok":B,"error":S}
  {"type":"error","error":S}   (then the daemon closes the connection)
  A new reader gets "hello" and then every pending "request". At most
  MAX_READERS readers at once; a new one is refused while that many are
  connected (an established reader, such as the Mac relay, is never evicted).
Reader -> daemon (one JSON object per line, at most 16 KiB):
  {"type":"decision","id":S,"nonce":S,"decision":"allow"|"deny","sig":S}
  sig is the armoured output of
    ssh-keygen -Y sign -f <host key> -n sbox-sudo-decision@v1
  over exactly these bytes (no trailing newline):
    "sbox-sudo-decision v1\n" + vm_id + "\n" + nonce + "\n" + sha256(req_b64) + "\n" + decision
  where sha256(req_b64) is the lowercase hex SHA-256 of the ASCII req_b64 text.
  The daemon rebuilds that message from its own pending request (never from
  the reader's copy) and checks it with
    ssh-keygen -Y verify -f /etc/sbox/approval_signers -I sbox-host -n sbox-sudo-decision@v1
  Each nonce is single use. Anything else gets an ack with ok=false.
req_b64 is base64 of canonical JSON (sort_keys, no spaces, ASCII only) with keys:
  v (1), vm_id, id (8 hex), nonce (64 hex), created, expires (unix seconds),
  user, uid, runas_user, runas_uid, command, argv, cwd, tty, noninteractive,
  session_key ("<boot_id>:<pid>:<starttime>" of the ssh channel child, so a
  reboot never reuses one; null when the caller has no ssh session: never
  covered by a window), agent (label from process ancestry, as reported), pid.
  Strings keep the exact bytes sudo saw: an invalid UTF-8 byte NN becomes the
  lone surrogate U+DCNN (sent as \\udcNN), which literal text cannot produce.
  Control characters are escaped by JSON; the Mac must render them inert.
Limits: 4 pending per session, 16 in total, one new prompt per session every
2 s, `sudo -n` waits at most 5 s (and is refused at once with no reader).
With no signer configured every request is refused ("DENY unavailable").
State is in memory only: a restart refuses every pending request.
"""
import base64
import collections
import hashlib
import hmac
import json
import os
import pwd
import re
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

RUN_DIR = "/run/sbox"
PLUGIN_SOCK = RUN_DIR + "/approvald.sock"
HOST_SOCK = RUN_DIR + "/approval-host.sock"
VERIFY_DIR = RUN_DIR + "/verify"
SIGNERS = "/etc/sbox/approval_signers"
VMID_FILE = "/etc/sbox/vm-id"
TIMEOUT_FILE = "/etc/sbox/sudo-timeout"
NAMESPACE = "sbox-sudo-decision@v1"
SIGNER_ID = "sbox-host"
MAX_PLUGIN_LINE = 65536
MAX_HOST_LINE = 16384
MAX_SIG = 8192
MAX_PENDING_SESSION = 4
MAX_PENDING_TOTAL = 16
PROMPT_INTERVAL = 2.0
NONINTERACTIVE_WAIT = 5
MAX_READERS = 8
BOOT_ID_FILE = "/proc/sys/kernel/random/boot_id"
MAX_PLUGIN_CONNS = 32
SSHD_COMMS = frozenset(("sshd", "sshd-session"))
AGENT_NAMES = {"claude": "claude", "codex": "codex", "agy": "agy", "antigravity": "agy",
               "gemini": "gemini", "cursor-agent": "cursor"}
ID_RE = re.compile(r"\A[0-9a-f]{8}\Z")
NONCE_RE = re.compile(r"\A[0-9a-f]{64}\Z")


def log(msg):
    sys.stderr.write("sbox-approvald: " + msg + "\n")
    sys.stderr.flush()


def decision_message(vm_id, nonce, req_b64, decision):
    req_hash = hashlib.sha256(req_b64.encode("ascii")).hexdigest()
    return ("sbox-sudo-decision v1\n%s\n%s\n%s\n%s" % (vm_id, nonce, req_hash, decision)).encode("ascii")


def ssh_keygen_verify(signers, message, sig):
    """True only when ssh-keygen accepts sig over message for SIGNER_ID."""
    os.makedirs(VERIFY_DIR, mode=0o700, exist_ok=True)
    fd, path = tempfile.mkstemp(prefix="sig.", dir=VERIFY_DIR)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as fh:
            fh.write(sig)
        r = subprocess.run(
            ["ssh-keygen", "-Y", "verify", "-f", signers, "-I", SIGNER_ID, "-n", NAMESPACE, "-s", path],
            input=message, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False,
        )
        return r.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def signer_configured(signers=SIGNERS):
    try:
        st = os.lstat(signers)
    except OSError:
        return False
    return os.path.isfile(signers) and not os.path.islink(signers) and st.st_uid == 0 and st.st_size > 0


def fix_bytes(s):
    """Undo the plugin's \\u00XX transport encoding. An invalid UTF-8 byte NN becomes the lone
    surrogate U+DCNN (JSON \\udcNN), so it can never look like the same text typed literally."""
    return s.encode("latin-1").decode("utf-8", "surrogateescape")


def _str(v, limit=4096):
    if not isinstance(v, str) or len(v) > limit:
        raise ValueError("bad string")
    return fix_bytes(v)


def _int(v):
    if not isinstance(v, int) or isinstance(v, bool):
        raise ValueError("bad integer")
    return v


def parse_plugin_request(line):
    obj = json.loads(line.decode("ascii"))
    if not isinstance(obj, dict) or obj.get("v") != 1:
        raise ValueError("bad request")
    argv = obj.get("argv")
    if not isinstance(argv, list) or not argv or len(argv) > 4096:
        raise ValueError("bad argv")
    if not isinstance(obj.get("noninteractive"), bool):
        raise ValueError("bad noninteractive")
    runas_uid = _int(obj.get("runas_uid"))
    try:
        runas_user = pwd.getpwuid(runas_uid).pw_name if runas_uid >= 0 else ""
    except KeyError:
        runas_user = ""
    return {
        "user": _str(obj.get("user"), 256),
        "uid": _int(obj.get("uid")),
        "runas_uid": runas_uid,
        "runas_user": runas_user,
        "command": _str(obj.get("command")),
        "argv": [_str(a, MAX_PLUGIN_LINE) for a in argv],
        "cwd": _str(obj.get("cwd")),
        "tty": _str(obj.get("tty"), 256),
        "noninteractive": obj["noninteractive"],
    }


class Pending(object):
    __slots__ = ("rid", "nonce", "req_b64", "session_key", "deadline", "outcome", "event", "fields")

    def __init__(self, rid, nonce, req_b64, session_key, deadline, fields):
        self.rid = rid
        self.nonce = nonce
        self.req_b64 = req_b64
        self.session_key = session_key
        self.deadline = deadline
        self.fields = fields
        self.outcome = None
        self.event = threading.Event()

    def announcement(self, vm_id, now):
        return {
            "type": "request", "vm_id": vm_id, "id": self.rid, "nonce": self.nonce, "req_b64": self.req_b64,
            "req_sha256": hashlib.sha256(self.req_b64.encode("ascii")).hexdigest(),
            "expires_in": max(0, int(self.deadline - now)),
        }


class Core(object):
    """Protocol state with no I/O of its own (clock and verifier are injectable for tests)."""

    def __init__(self, vm_id, timeout, verify, clock=time.monotonic, wall=time.time):
        self.vm_id = vm_id
        self.timeout = timeout
        self.verify = verify
        self.clock = clock
        self.wall = wall
        self.lock = threading.Lock()
        self.pending = {}
        self.used = collections.OrderedDict()
        self.last_prompt = {}

    def new_request(self, fields, session_key, agent, pid):
        """Returns (Pending, "") or (None, reason) where reason is a plugin DENY word."""
        now = self.clock()
        rate_key = session_key or "no-session"
        wait = min(self.timeout, NONINTERACTIVE_WAIT) if fields["noninteractive"] else self.timeout
        with self.lock:
            if len(self.pending) >= MAX_PENDING_TOTAL:
                return None, "busy"
            if sum(1 for p in self.pending.values() if p.session_key == session_key) >= MAX_PENDING_SESSION:
                return None, "busy"
            last = self.last_prompt.get(rate_key)
            if last is not None and now - last < PROMPT_INTERVAL:
                return None, "busy"
            self.last_prompt[rate_key] = now
            if len(self.last_prompt) > 1024:
                self.last_prompt.pop(next(iter(self.last_prompt)))
            rid = secrets.token_hex(4)
            while rid in self.pending:
                rid = secrets.token_hex(4)
            nonce = secrets.token_hex(32)
            created = int(self.wall())
            req = dict(fields)
            req.update({
                "v": 1, "vm_id": self.vm_id, "id": rid, "nonce": nonce, "created": created,
                "expires": created + wait, "session_key": session_key, "agent": agent, "pid": pid,
            })
            canonical = json.dumps(req, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
            req_b64 = base64.b64encode(canonical.encode("ascii")).decode("ascii")
            p = Pending(rid, nonce, req_b64, session_key, now + wait, req)
            self.pending[rid] = p
            return p, ""

    def snapshot(self):
        now = self.clock()
        with self.lock:
            return [p.announcement(self.vm_id, now) for p in self.pending.values() if p.outcome is None]

    def finish(self, p, outcome):
        """Resolve p if nobody has yet. Returns the outcome that stands."""
        with self.lock:
            if p.outcome is None:
                p.outcome = outcome
                self._mark_used(p.nonce, p.rid)
            self.pending.pop(p.rid, None)
            p.event.set()
            return p.outcome

    def _mark_used(self, nonce, rid):
        self.used[nonce] = rid
        while len(self.used) > 4096:
            self.used.popitem(last=False)

    def decide(self, msg):
        """Apply a reader's decision. Returns (ok, error, rid)."""
        if not isinstance(msg, dict) or msg.get("type") != "decision":
            return False, "unknown message", ""
        rid, nonce, decision, sig = msg.get("id"), msg.get("nonce"), msg.get("decision"), msg.get("sig")
        if not isinstance(rid, str) or not ID_RE.match(rid):
            return False, "bad id", ""
        if not isinstance(nonce, str) or not NONCE_RE.match(nonce):
            return False, "bad nonce", rid
        if decision not in ("allow", "deny"):
            return False, "bad decision", rid
        if (not isinstance(sig, str) or len(sig) > MAX_SIG or not sig.isascii()
                or not sig.lstrip().startswith("-----BEGIN SSH SIGNATURE-----")):
            return False, "bad signature format", rid
        with self.lock:
            p = self.pending.get(rid)
            if p is None:
                return False, ("replayed decision" if nonce in self.used else "unknown request"), rid
            if p.outcome is not None:
                return False, "already decided", rid
            if not hmac.compare_digest(p.nonce, nonce):
                return False, "nonce does not match the pending request", rid
            message = decision_message(self.vm_id, p.nonce, p.req_b64, decision)
        if not self.verify(message, sig):
            return False, "signature rejected", rid
        with self.lock:
            if self.pending.get(rid) is not p or p.outcome is not None:
                return False, "already decided", rid
            p.outcome = decision
            self._mark_used(p.nonce, rid)
            p.event.set()
        return True, "", rid


# --- process ancestry (Linux /proc) ---

def _stat(pid):
    with open("/proc/%d/stat" % pid, "rb") as fh:
        data = fh.read(4096)
    lp, rp = data.index(b"("), data.rindex(b")")
    rest = data[rp + 2:].split()
    return data[lp + 1:rp].decode("utf-8", "replace"), int(rest[1]), int(rest[19])


def _uids(pid):
    """(real, effective) uid from /proc/<pid>/status."""
    with open("/proc/%d/status" % pid, "rb") as fh:
        for raw in fh.read(8192).split(b"\n"):
            if raw.startswith(b"Uid:"):
                f = raw.split()
                return int(f[1]), int(f[2])
    raise ValueError("no Uid line")


def _root_sshd(pid):
    comm, ppid, _ = _stat(pid)
    return comm in SSHD_COMMS and _uids(pid) == (0, 0), ppid


def _session_parent(pid):
    """True when pid is the sshd process an ssh channel child hangs off. The guest user can name
    a process "sshd", but cannot create a root one: so either pid itself is a root sshd, or it is
    an sshd (the privilege-separated session process, owned by the user) whose parent is a root
    sshd (the [priv] monitor). /proc/<pid>/exe would be stronger, but reading another user's
    exe link needs CAP_SYS_PTRACE, which this daemon does not have (CapabilityBoundingSet=)."""
    comm, ppid, _ = _stat(pid)
    if comm not in SSHD_COMMS:
        return False
    if _uids(pid) == (0, 0):
        return True
    if ppid <= 1:
        return False
    root, _ = _root_sshd(ppid)
    return root


def read_boot_id(path=BOOT_ID_FILE):
    try:
        with open(path, "r", encoding="ascii") as fh:
            raw = fh.read(64).strip().replace("-", "").lower()
    except (OSError, UnicodeError):
        return ""
    return raw if re.match(r"\A[0-9a-f]{32}\Z", raw) else ""


def session_key_of(pid, boot_id):
    """boot_id:pid:starttime of the ancestor whose parent is a genuine sshd (the channel child),
    else None. Without a boot id there is no key: pid and starttime repeat across reboots."""
    if not boot_id:
        return None
    cur = pid
    try:
        for _ in range(64):
            _, ppid, start = _stat(cur)
            if ppid <= 1:
                return None
            if _session_parent(ppid):
                return "%s:%d:%d" % (boot_id, cur, start)
            cur = ppid
    except (OSError, ValueError, IndexError):
        return None
    return None


def agent_label_of(pid):
    cur = pid
    try:
        for _ in range(64):
            with open("/proc/%d/cmdline" % cur, "rb") as fh:
                argv = fh.read(8192).split(b"\0")[:3]
            for a in argv:
                name = os.path.basename(a.decode("utf-8", "replace"))
                if name in AGENT_NAMES:
                    return AGENT_NAMES[name]
            _, ppid, _ = _stat(cur)
            if ppid <= 1:
                break
            cur = ppid
    except (OSError, ValueError, IndexError):
        pass
    return "unknown"


def peer_cred(conn):
    data = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    return struct.unpack("3i", data)


def recv_line(conn, limit, deadline):
    buf = b""
    while b"\n" not in buf:
        left = deadline - time.monotonic()
        if left <= 0 or len(buf) > limit:
            raise ValueError("no complete line")
        conn.settimeout(left)
        chunk = conn.recv(4096)
        if not chunk:
            raise ValueError("closed")
        buf += chunk
    line, _, _ = buf.partition(b"\n")
    if len(line) > limit:
        raise ValueError("line too long")
    return line


class Reader(object):
    def __init__(self, conn):
        self.conn = conn
        self.send_lock = threading.Lock()
        self.alive = True

    def send(self, obj):
        data = (json.dumps(obj, separators=(",", ":")) + "\n").encode("utf-8")
        with self.send_lock:
            if not self.alive:
                return
            try:
                self.conn.settimeout(2)
                self.conn.sendall(data)
            except OSError:
                self.close()

    def close(self):
        self.alive = False
        try:
            self.conn.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.conn.close()
        except OSError:
            pass


class Daemon(object):
    def __init__(self, core, boot_id=""):
        self.core = core
        self.boot_id = boot_id
        self.readers = []
        self.readers_lock = threading.Lock()
        self.plugin_slots = threading.BoundedSemaphore(MAX_PLUGIN_CONNS)
        self.verify_slots = threading.BoundedSemaphore(2)

    def broadcast(self, obj):
        with self.readers_lock:
            targets = [r for r in self.readers if r.alive]
        for r in targets:
            r.send(obj)

    def have_readers(self):
        with self.readers_lock:
            return any(r.alive for r in self.readers)

    # plugin side
    def handle_plugin(self, conn):
        p = None
        reply = "DENY unavailable"
        try:
            pid, uid, _ = peer_cred(conn)
            if uid != 0:
                return
            fields = parse_plugin_request(recv_line(conn, MAX_PLUGIN_LINE, time.monotonic() + 5))
            if not signer_configured():
                reply = "DENY unavailable"
            elif fields["noninteractive"] and not self.have_readers():
                reply = "DENY unavailable"
            else:
                session_key = session_key_of(pid, self.boot_id)
                p, why = self.core.new_request(fields, session_key, agent_label_of(pid), pid)
                if p is None:
                    reply = "DENY " + why
                else:
                    log("request %s from %s (uid %d) session=%s: %s" % (
                        p.rid, fields["user"], fields["uid"], session_key, " ".join(fields["argv"])[:512]))
                    self.broadcast(p.announcement(self.core.vm_id, self.core.clock()))
                    outcome = self._wait(conn, p)
                    reply = {"allow": "ALLOW", "deny": "DENY denied", "timeout": "DENY timeout"}.get(
                        outcome, "DENY unavailable")
                    log("request %s: %s" % (p.rid, outcome))
                    self.broadcast({"type": "resolved", "id": p.rid, "outcome": outcome})
            try:
                conn.settimeout(2)
                conn.sendall((reply + "\n").encode("ascii"))
            except OSError:
                pass
        except (OSError, ValueError, UnicodeError) as exc:
            log("plugin connection refused: %s" % exc)
            try:
                conn.sendall(b"DENY invalid\n")
            except OSError:
                pass
        finally:
            if p is not None and p.outcome is None:
                self.core.finish(p, "cancelled")
                self.broadcast({"type": "resolved", "id": p.rid, "outcome": "cancelled"})
            conn.close()
            self.plugin_slots.release()

    def _wait(self, conn, p):
        while True:
            if p.event.wait(0.5):
                return self.core.finish(p, p.outcome or "cancelled")
            if self.core.clock() >= p.deadline:
                return self.core.finish(p, "timeout")
            r, _, _ = select.select([conn], [], [], 0)
            if r:
                try:
                    gone = conn.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b""
                except BlockingIOError:
                    gone = False
                except OSError:
                    gone = True
                if gone:
                    return self.core.finish(p, "cancelled")

    # host side
    def register_reader(self, reader):
        """Admit a reader unless MAX_READERS are already connected. Never evicts: every reader runs
        as the guest user, so evicting the oldest would let anything in the guest push the Mac relay
        off whenever it liked. Refusing keeps an established relay connected; a guest that fills
        the slots first only stops approvals, which fails closed (requests time out as denied)."""
        with self.readers_lock:
            self.readers = [r for r in self.readers if r.alive]
            if len(self.readers) >= MAX_READERS:
                return False
            self.readers.append(reader)
            return True

    def handle_reader(self, conn):
        reader = Reader(conn)
        if not self.register_reader(reader):
            log("host reader refused: %d readers already connected" % MAX_READERS)
            reader.send({"type": "error", "error": "too many readers connected"})
            reader.close()
            return
        reader.send({"type": "hello", "proto": "sbox-sudo/1", "vm_id": self.core.vm_id,
                     "boot_id": self.boot_id, "timeout": self.core.timeout, "signer": signer_configured()})
        for ann in self.core.snapshot():
            reader.send(ann)
        buf = b""
        window = collections.deque()
        try:
            conn.settimeout(None)
            while reader.alive:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    line, _, buf = buf.partition(b"\n")
                    now = time.monotonic()
                    while window and now - window[0] > 10:
                        window.popleft()
                    if len(window) >= 20:
                        reader.send({"type": "ack", "id": "", "ok": False, "error": "rate limited"})
                        continue
                    window.append(now)
                    self._apply_decision(reader, line)
                if len(buf) > MAX_HOST_LINE:
                    break
        except OSError:
            pass
        finally:
            reader.close()

    def _apply_decision(self, reader, line):
        try:
            msg = json.loads(line.decode("utf-8"))
        except (ValueError, UnicodeError):
            reader.send({"type": "ack", "id": "", "ok": False, "error": "bad json"})
            return
        with self.verify_slots:
            ok, err, rid = self.core.decide(msg)
        if not ok:
            log("decision for %s refused: %s" % (rid or "?", err))
        reader.send({"type": "ack", "id": rid, "ok": ok, "error": err})


def listen(path, mode):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    old = os.umask(0o077)
    try:
        s.bind(path)
    finally:
        os.umask(old)
    os.chmod(path, mode)
    s.listen(32)
    return s


def read_small(path, pattern, default):
    try:
        with open(path, "r", encoding="ascii") as fh:
            val = fh.read(128).strip()
    except (OSError, UnicodeError):
        return default
    return val if re.match(pattern, val) else default


def main():
    vm_id = read_small(VMID_FILE, r"\A[A-Za-z0-9._-]{1,64}\Z", "") or "unset-" + secrets.token_hex(8)
    timeout = int(read_small(TIMEOUT_FILE, r"\A[0-9]{1,3}\Z", "120"))
    timeout = min(600, max(5, timeout))
    core = Core(vm_id, timeout, lambda m, s: ssh_keygen_verify(SIGNERS, m, s))
    boot_id = read_boot_id()
    if not boot_id:
        log("no boot id: no request gets a session key, so no window can cover one")
    daemon = Daemon(core, boot_id)
    os.makedirs(VERIFY_DIR, mode=0o700, exist_ok=True)
    plugin_srv = listen(PLUGIN_SOCK, 0o600)
    host_srv = listen(HOST_SOCK, 0o666)
    log("ready (vm_id=%s timeout=%ds signer=%s)" % (vm_id, timeout, "yes" if signer_configured() else "no"))

    def accept_loop(srv, handler, limited):
        while True:
            conn, _ = srv.accept()
            if limited and not daemon.plugin_slots.acquire(blocking=False):
                try:
                    conn.sendall(b"DENY busy\n")
                finally:
                    conn.close()
                continue
            threading.Thread(target=handler, args=(conn,), daemon=True).start()

    threading.Thread(target=accept_loop, args=(host_srv, daemon.handle_reader, False), daemon=True).start()
    accept_loop(plugin_srv, daemon.handle_plugin, True)


if __name__ == "__main__":
    main()
