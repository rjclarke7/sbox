# Work in progress: guest sudo approval (branch `feat/sudo-approval`)

Status at 18/12/2026, 15:00 GMT. This branch is a **draft**. Delete this file before merging.

Stacked on `feat/menubar-launchers`, which is stacked on `fix/review-2026-12`. Both of those are complete.

## What this branch does

Agents in sbox-dev keep `sudo`, but every escalation needs approval on the Mac:

- a C sudo approval plugin;
- `sbox-approvald` in the guest;
- an Ed25519-signed decision relayed by the broker;
- the menu bar panel, or `sbox approve`, to approve.

Docker is rootless. The design is in `REVIEW.md` (V1) and in the commit messages of stages A to C.

## Done and verified

- Stages A (guest), B (host and CLI) and C (menu bar panel).
- An independent security review. All 10 findings are fixed in `41e50ad`:
  - environment variables through sudo;
  - content swapped behind an armed panel;
  - display ambiguity;
  - focus stealing;
  - reader eviction;
  - session keys;
  - fail-safe ordering.
- Lima 2.3.1's `limactl list --json` breaks once an instance config passes 64 KiB. sbox now lists with `--format` (`6328cba`).
- Layer 0 static: 508 passed, 0 failed (with `SUDO_PLUGIN_H` set).
- Layer 1, run on a real Mac **before** the refactor below, was all green, including the full sudo approval suite. The exception was two export-script failures, fixed in `9f6aaf6`.

## Open: Layer 1 fails after the guest-files refactor (`9f6aaf6`)

`9f6aaf6` moved the guest programs out of `lima-dev.yaml` into `skills/agent-sandbox-bootstrap/assets/guest/`.

- **Delivery:** `sbox update` mounts a staged copy read-only at `/mnt/sbox-guest-src`, on the temporary base VM only. First boot installs it after checking the sha256 hashes. The mount is removed (`limactl edit --mount-none`) before sealing.

After the refactor, base build and sealing pass. Creating sbox-dev then fails verification:

```
FAIL: Mount target mismatch (including mirrors): expected ['/home/lima.guest/sbox-workspace', '<host HOME>/sbox-workspace'], got ['<host HOME>/sbox-workspace']
```

- **Ruled out:**
  - `/etc/sbox/host-home` is written correctly (`_ensure_dev_guest_mirrors` passes).
  - The sudo plugin loads.
  - `assets/guest/sbox-apply-mounts.py` is byte-identical to the old embedded helper.
  - The per-boot script's host-home step is unchanged.
- **Leading theory (unconfirmed):** the base image now boots once with a virtiofs mount, which earlier bases never had. It may carry a stale `/etc/fstab` entry or `.mount` unit for `/mnt/sbox-guest-src` (tag `mount0`) into every clone. That could leave the mirror helper running before the real workspace mounts exist, or let it see the wrong mounts.
- **Likely fix:** before the base is stopped, unmount the build folder and remove its fstab entry. Doing that in first-boot provisioning, after the copy, is the obvious place. Alternatively, deliver the files without a mount.

### Next step: collect evidence

`617a970` adds `SBOX_DEBUG_KEEP_FAILED=1`, which keeps a failed sbox-dev for inspection. From the repo:

```
export LIMA_HOME=$(mktemp -d /tmp/asb-dbg-XXXXXX) AGENT_SANDBOX_STATE_ROOT=$(mktemp -d /tmp/asb-dbg-state-XXXXXX)
S=./skills/agent-sandbox-bootstrap/scripts/sbox
$S update --no-login
$S config -- --default-workspace "$HOME/sbox-workspace"
SBOX_DEBUG_KEEP_FAILED=1 $S shell
limactl shell sbox-dev -- sh -c 'echo == findmnt; findmnt -t virtiofs; echo == fstab; cat /etc/fstab; echo == units; systemctl list-units --all "*.mount" --no-pager | grep -iv "sys-\|proc-\|dev-"; echo == mirror; systemctl status sbox-mirror-mounts --no-pager -l; echo == host-home; cat /etc/sbox/host-home'
limactl delete -f sbox-dev   # afterwards
```

## Remaining before merge

1. Fix the mirror regression above, then run `./evals/run-evals.sh --layer 1` until it is green.
2. Test the approval panel by hand: run `sudo true` in sbox-dev and approve it from the menu bar. Automated tests use the CLI approver, and the panel has never been run against a live broker.
3. Decide whether to keep the two diagnostic commits (`7f8bacb`, `617a970`). Both are harmless, and the keep-failed switch is useful.
4. Delete this file, then mark the PR ready.

## Behaviour changes to note in the PR

- `sudo -E` and `sudo VAR=value` are refused everywhere, strict VMs included.
- The panel's Allow buttons ignore key presses (Space can never allow). VoiceOver users approve with `sbox approve <id>`.
- Migration: run `sbox update`, then `sbox refresh`. Rootful Docker images in sbox-dev are lost.
