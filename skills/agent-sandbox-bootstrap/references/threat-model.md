# Threat Model & Security Boundaries

This document states clearly what the `agent-sandbox-bootstrap` Lima VM **protects against**, what it **does not protect against**, and how `--strict` narrows the blast radius.

## 1. Security Model: Breaking the Lethal Trifecta
Agentic risk peaks when **Private Data/Secrets**, **Untrusted Content**, and **Outbound Network** coexist in the same execution environment. Rather than fighting brittle outbound domain allowlists (which constantly break `npm`, `uv`, Playwright, and Docker builds), `vm-dev` keeps outbound internet unencumbered and breaks the **Secrets** leg:
- **Zero host credentials in the VM:** No `~/.ssh`, `~/.aws`, `~/.config/gcloud`, `~/.npmrc`, Keychain, or other project directories are mounted.
- **Host-enforced loopback isolation:** `networkOpts.hostLoopback: false` (Lima `>= 2.3.0`) blocks `host.lima.internal` / `127.0.0.1` on the macOS host side, outside guest root control.
- **Locked-down `portForwards`:** Bans Lima's default LAN-exposed port `443` and wildcard localhost port-squatting; permits only localhost-only OAuth callback ports.

## 2. Honest Limitations of `vm-dev` (Standard Mode)
1. **Guest `nftables` is soft defense-in-depth, not a root-proof kernel wall.**
   Because the VM runs rootful Docker and the Lima user has `sudo` for unencumbered dev, an adversarial root breakout inside the VM could flush guest `nftables`. Guest `nftables` prevents accidental LAN/RFC1918/CGNAT/IPv6 hits and provides named drop counters for evals.
2. **Isolated browser OAuth token lives inside the VM.**
   OAuth login works cleanly via `BROWSER=echo` + Lima `localhost` port forwarding, storing only that VM's revocable agent session token inside the VM's home directory. A prompt-injected process inside the VM could read that LLM session token—it cannot reach your macOS browser cookies, Keychain, SSH keys, or cloud credentials.
   - *Alternative for single-repo API-key audits:* If you need even the LLM credential hidden behind a host-side proxy on a single repository, consider Docker Sandboxes (`sbx --clone`) as an external tool.
3. **RW `virtiofs` mount persists writes to the host workspace.**
   A compromised agent inside `vm-dev` can modify `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `diff.external`), `.vscode/tasks.json`, or create symlinks targeting `~/.ssh/...` (dangling inside the VM, but resolving on macOS!).
   - **Mitigation on host:** Inspect diffs before running host tools; prefer hardened git commands on untrusted workspaces:
     ```bash
     git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c diff.external= status
     ```
   - Or use **`--strict`** mode for untrusted repositories.

## 3. What `--strict` Mode Adds
- Mounts the host workspace **read-only** (`--mount-only "<workspace>"` without `:w`), preventing any host file corruption, `.git/hooks` poisoning, or host-symlink planting.
- Agents work on an internal VM copy (`/workspace-rw`) and export patches via `sandbox-bootstrap.sh export-patch <name>`, which runs a **host-side patch validator** rejecting symlink modes (`120000`), submodules (`160000`), and `.git/` paths before you apply them.
- **IDE Remote-SSH is prohibited in `--strict`.**

## 4. IDE Remote-SSH Caveats (Opt-In Only)
Lima generates `~/.lima/<name>/ssh.config`, allowing VS Code / Cursor / Antigravity IDE to attach via Remote-SSH. Be aware of two credential-bridging risks when attaching a host IDE:
1. **`~/.ssh/config` precedence:** Place `Include ~/.lima/*/ssh.config` *above* any `Host *` block containing `ForwardAgent yes`, or explicitly add `ForwardAgent no` / `IdentityAgent none` for `lima-*`.
2. **IDE `GIT_ASKPASS` bridging:** Host IDEs inject `VSCODE_GIT_ASKPASS_NODE` / IPC sockets into remote shells, which can allow a VM process to use the host IDE's GitHub/cloud auth while an IDE window is attached. Disable IDE git credential forwarding if you attach a host IDE to an untrusted workspace.
