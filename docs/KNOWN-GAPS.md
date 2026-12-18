# Known gaps

Open issues found in use that are not yet fixed. Remove an entry once its fix ships.

## Terminal hook: agents can silently run on the host while sbox is ON

Found 17/12/2026. A Claude Code session started in `~/sbox-workspace/sbox` (mounted, global switch ON) ran on the macOS host instead of in `sbox-dev`. `sbox _gate claude` returned 20 (run in VM) from that folder, and a fresh interactive zsh resolved `claude` to the hook function, so routing was correct. The session was launched from a Terminal tab that had read `~/.zshrc` before `sbox setup` changed it.

### 1. `sbox setup` cannot re-route shells that are already open

**Status: mitigated on `fix/review-2026-12`.** `setup` (summary), `sbox on` and `sbox agents set` now say plainly that already-open terminals and agent sessions are not sandboxed, and SKILL.md tells the agent to say so. The underlying limit (an rc file only affects new shells) remains.

The hook is only loaded when an interactive shell reads its rc file. Any terminal open during `sbox setup` (including the one setup ran in, and any agent harness session that ran setup through the skill) keeps calling the host binaries until it is restarted. Setup prints a single "Open a new terminal tab for the shell hook" line (`scripts/sbox` around line 6172), which is easy to miss and does not say that existing sessions are unprotected.

Fix ideas: end `sbox setup` (and `sbox on`) with a prominent "open a new terminal or run `exec $SHELL`" message; optionally detect that the current shell lacks the hook (for example, `type claude` is not a function) and say so.

### 2. No warning when an agent starts on the host while sbox is ON

**Status: open.** Decided 17/12/2026 not to add agent hooks or binary shims for now; the shell-level warning in item 3 and the notices in item 1 are the chosen mitigation.

If the hook is bypassed for any reason (old shell, `command claude`, full binary path, IDE-launched terminal, a non-interactive launcher), the agent runs unsandboxed with no signal to the user.

Fix ideas: a host-side check at agent start (for example a Claude Code `SessionStart` hook, or equivalent for `agy` and `codex`) that warns when the OS is macOS, the global switch is ON and the working directory is under a mounted folder. Deliberate host runs (`sbox --host`, gate choice `h`) could set an environment marker to suppress the warning.

### 3. rc block silently skips when `shell-hook.sh` is missing

**Status: fixed on `fix/review-2026-12`.** The rc block now prints a warning to stderr in interactive shells when the hook file is missing or fails its checks; `sbox update` rewrites existing rc blocks so upgrades pick this up. Covered by Layer 0.

The rc block checks `[ -f "$_asb_hook" ] && [ -O "$_asb_hook" ] && [ ! -L "$_asb_hook" ]` and does nothing if any check fails. If the hook file is deleted, replaced by a symlink or changes owner, every new shell runs agents on the host without any message.

`cmd_install` already writes `shell-hook.sh` before editing rc files (`scripts/sbox` lines 5840 then 5843), so install ordering is fine; the later 21:10 timestamp seen on the hook file came from the post-update resync at line 5038. Nothing tests that ordering, though.

Fix ideas: in the rc block, print a one-line warning to stderr when the hook file is missing or fails the owner/symlink checks, rather than skipping silently; add a layer 0 test that pins install ordering and the warning.

## Guest-controlled symlinks in mounted folders are followed on the host

Found 18/12/2026 by in-guest validation (REVIEW.md V2). Every mount is a host directory shared over VirtioFS, so a symlink written from the guest is an ordinary host symlink. Any host process that opens it reads the link target on the Mac. The guest cannot use this to read host files itself, but it can plant bait for host-side readers: an agent run on the host in that folder (see gap 1 and gap 2), an editor or indexer, or a person running `cat`.

Fix ideas: document it in the threat model; a host-side scan (for example in `sbox doctor`, or after a session ends) that lists links in mounts whose targets resolve outside every mount; keep host-run agents out of mounted folders (gap 2).

## LAN isolation depends on a guest-side firewall that guest root can remove

Found 18/12/2026 (REVIEW.md V1). `hostLoopback: false` blocks the host and the Lima gateway from the host side, but other LAN addresses are dropped only by the in-guest nftables table. The agent user has passwordless sudo and is in the `docker` group, so it can flush that table.

Fix: branch 2 removes sudo and the `docker` group from the agent user and moves Docker to rootless mode; a host-side block is being assessed.

## Host checks and the approval relay pass through the guest user's shell

Found 18/12/2026 (sudo approval review, finding 9). Two host-side paths reach root-owned guest sockets by running a command over ssh as the guest user, so the guest user's login shell (and its rc files, `PATH` and anything else it controls) sits in the middle:

- `verify_instance` reads `/run/sbox-status.sock` with `socat` through that shell. The socket and its report are root-owned, but once an agent has run in the VM it can make the shell return any text it likes, so a passing verify after agent use proves nothing about the nft guard, sshd settings, sudo mode or signer. It can be trusted only while no agent has yet run as the guest user in that VM.
- The approval relay (`ssh ... socat - UNIX-CONNECT:/run/sbox/approval-host.sock`) also starts through that shell, so every line it delivers is hostile. sbox treats it that way: decisions are signed over the guest daemon's own pending request (an altered or invented request can never be approved), relay text is rendered inert, an id the guest has resolved is never admitted again, a re-announced id must keep its nonce and hash, and the menu bar arms Allow only for the exact record (id, nonce and hash) on screen. A hostile relay can still show fabricated prompts, hide real ones, or cut the relay so requests time out (deny). Approval availability cannot be guaranteed against the guest user.

Fix ideas: reach these sockets through a dedicated guest account whose home, shell and `authorized_keys` are root-owned (with a forced command), so neither path runs anything the agent user controls.
