#!/usr/bin/env python3
"""Mirror host-home virtiofs mounts inside the Lima guest home via mount --bind."""
import json
import os
import pwd
import subprocess
import sys
import tempfile

HOST_HOME_FILE = "/etc/sbox/host-home"
STATE_DIR = "/var/lib/sbox"
STATE_FILE = "/var/lib/sbox/managed-mirrors.json"
EXCLUDED_TOP_DIRS = frozenset(("go", "bin", "workspaces"))


def unescape_findmnt(val):
    out = bytearray()
    i = 0
    n = len(val)
    while i < n:
        if val[i] == "\\" and i + 3 < n and val[i + 1] == "x":
            try:
                out.append(int(val[i + 2 : i + 4], 16))
                i += 4
                continue
            except ValueError:
                pass
        out.extend(val[i].encode("utf-8"))
        i += 1
    return out.decode("utf-8", errors="surrogateescape")


def find_guest_user():
    for entry in sorted(pwd.getpwall(), key=lambda e: e.pw_uid):
        if 500 <= entry.pw_uid < 65000 and entry.pw_name != "nobody":
            return entry
    return None


def get_live_host_mounts(guest_home):
    res = subprocess.run(
        ["findmnt", "-rn", "-t", "virtiofs", "-o", "TARGET,SOURCE,FSROOT"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode not in (0, 1):
        raise RuntimeError(f"findmnt failed ({res.returncode}): {res.stderr.strip()}")
    targets = []
    for line in res.stdout.splitlines():
        parts = line.split()
        if len(parts) < 3:
            continue
        target = unescape_findmnt(parts[0]).rstrip("/") or "/"
        fsroot = unescape_findmnt(parts[2])
        if fsroot != "/":
            continue
        if target == "/mnt/lima-rosetta" or target.startswith("/mnt/lima-rosetta/"):
            continue
        if target == guest_home or target.startswith(guest_home + "/"):
            continue
        targets.append(target)
    return targets


def compute_desired_mirrors(live_targets, host_home, guest_home):
    desired = {}
    prefix = host_home + "/"
    for src in live_targets:
        if not src.startswith(prefix):
            continue
        rel = src[len(prefix) :]
        rel_parts = rel.split("/")
        if not rel or any(part in ("", ".", "..") for part in rel_parts):
            continue
        top = rel_parts[0]
        if top.startswith(".") or top.lower() in EXCLUDED_TOP_DIRS:
            continue
        dst = guest_home + "/" + rel
        desired[dst] = src
    return desired


def load_managed_mirrors(guest_home):
    if not os.path.exists(STATE_FILE):
        return []
    if os.path.islink(STATE_FILE):
        print(f"WARNING: ignoring symlinked state file {STATE_FILE}", file=sys.stderr)
        return []
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:
        print(f"WARNING: failed to parse {STATE_FILE}: {exc}", file=sys.stderr)
        return []
    if not isinstance(data, list):
        return []
    prefix = guest_home + "/"
    return [p for p in data if isinstance(p, str) and p.startswith(prefix)]


def save_managed_mirrors(paths):
    os.makedirs(STATE_DIR, mode=0o755, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".managed-mirrors.", dir=STATE_DIR)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(sorted(set(paths)), fh, indent=2)
            fh.write("\n")
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, STATE_FILE)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise


def desired_ancestor_dirs(desired, guest_home):
    ancestors = set()
    for dst in desired:
        cur = os.path.dirname(dst)
        while cur != guest_home and cur.startswith(guest_home + "/"):
            ancestors.add(cur)
            cur = os.path.dirname(cur)
    return ancestors


DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def open_dir_nofollow(path):
    try:
        return os.open(path, DIR_FLAGS)
    except OSError:
        return None


def is_mountpoint_fd(fd):
    try:
        here = os.stat(fd)
        parent = os.stat("..", dir_fd=fd, follow_symlinks=False)
    except OSError:
        return False
    return here.st_dev != parent.st_dev or here.st_ino == parent.st_ino


def main():
    if not os.path.exists(HOST_HOME_FILE):
        return 0
    if os.path.islink(HOST_HOME_FILE):
        print(f"ERROR: {HOST_HOME_FILE} must not be a symlink", file=sys.stderr)
        return 1

    with open(HOST_HOME_FILE, "r", encoding="utf-8") as fh:
        host_home = fh.read().strip().rstrip("/")
    if not host_home or not host_home.startswith("/"):
        print(f"ERROR: invalid host home in {HOST_HOME_FILE}", file=sys.stderr)
        return 1

    guest = find_guest_user()
    if guest is None:
        print("ERROR: could not identify Lima guest user", file=sys.stderr)
        return 1
    uid = guest.pw_uid
    gid = guest.pw_gid
    guest_home = guest.pw_dir.rstrip("/")
    if not guest_home.startswith("/") or os.path.islink(guest_home) or not os.path.isdir(guest_home):
        print(f"ERROR: invalid guest home directory {guest_home}", file=sys.stderr)
        return 1

    live_targets = get_live_host_mounts(guest_home)
    desired = compute_desired_mirrors(live_targets, host_home, guest_home)
    prev_managed = load_managed_mirrors(guest_home)
    keep_ancestors = desired_ancestor_dirs(desired, guest_home)

    # Unmount stale managed mirrors deepest-first and prune empty managed dirs safely.
    stale = [p for p in prev_managed if p not in desired]
    stale.sort(key=lambda p: (p.count("/"), len(p)), reverse=True)
    still_mounted = []
    for dst in stale:
        if not dst.startswith(guest_home + "/") or os.path.islink(dst):
            continue
        if os.path.ismount(dst):
            res = subprocess.run(["umount", "--", dst], capture_output=True, text=True, check=False)
            if res.returncode != 0:
                print(f"WARNING: failed to unmount stale mirror {dst}: {res.stderr.strip()}", file=sys.stderr)
                still_mounted.append(dst)
                continue
        cur = dst
        while cur != guest_home and cur.startswith(guest_home + "/"):
            if cur in desired or cur in keep_ancestors:
                break
            if os.path.islink(cur) or os.path.ismount(cur) or not os.path.isdir(cur):
                break
            try:
                os.rmdir(cur)
            except OSError:
                break
            cur = os.path.dirname(cur)

    # Create mirror directories and bind-mount desired host paths without following any
    # symlink: every component is opened with O_NOFOLLOW relative to its parent's fd, new
    # directories are made with mkdir(dir_fd) and the bind targets /proc/self/fd/<fd>, so a
    # symlink swapped in by the guest user can never redirect a mount or chown.
    active_managed = []
    for dst, src in sorted(desired.items(), key=lambda kv: (kv[0].count("/"), kv[0])):
        rel_parts = dst[len(guest_home) + 1 :].split("/")
        fd = open_dir_nofollow(guest_home)
        if fd is None:
            print(f"WARNING: skipping mirror {dst}: guest home is not a plain directory", file=sys.stderr)
            continue
        try:
            ok = True
            for idx, part in enumerate(rel_parts):
                is_last = idx == len(rel_parts) - 1
                created = False
                try:
                    os.mkdir(part, 0o755, dir_fd=fd)
                    created = True
                except FileExistsError:
                    pass
                if created:
                    os.chown(part, uid, gid, dir_fd=fd, follow_symlinks=False)
                try:
                    nfd = os.open(part, DIR_FLAGS, dir_fd=fd)
                except OSError:
                    print(f"WARNING: skipping mirror {dst}: '{part}' is a symlink or not a directory", file=sys.stderr)
                    ok = False
                    break
                os.close(fd)
                fd = nfd
                if is_last and not created:
                    if is_mountpoint_fd(fd):
                        active_managed.append(dst)
                        ok = False
                        break
                    if os.listdir(fd):
                        print(f"WARNING: skipping mirror {dst}: target exists and is not empty", file=sys.stderr)
                        ok = False
                        break
            if not ok:
                continue
            # util-linux 2.41+ (Debian 13) uses open_tree/move_mount by default, which fails with
            # ENOENT when the bind target is /proc/self/fd/<fd>. Force classic mount(2) so the
            # O_NOFOLLOW/dir_fd race protection keeps working.
            mount_env = {"PATH": os.environ.get("PATH", "/usr/sbin:/usr/bin:/sbin:/bin"), "LIBMOUNT_FORCE_MOUNT2": "always"}
            res = subprocess.run(
                ["mount", "--no-canonicalize", "--bind", "--", src, f"/proc/self/fd/{fd}"],
                capture_output=True, text=True, check=False, pass_fds=(fd,), env=mount_env,
            )
            if res.returncode != 0:
                print(f"WARNING: failed to bind-mount {src} -> {dst}: {res.stderr.strip()}", file=sys.stderr)
                continue
            active_managed.append(dst)
        finally:
            os.close(fd)

    save_managed_mirrors(active_managed + still_mounted)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
