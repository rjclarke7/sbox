# Threat Model & Security Boundaries

This document states clearly what the `agent-sandbox-bootstrap` Lima VM **protects against**, what it **does not protect against**, and how `--strict` narrows the blast radius.

## 1. Security Model: Breaking the Lethal Trifecta
Agentic risk peaks when **Private Data/Secrets**, **Untrusted Content**, and **Outbound Network** coexist in the same execution environment. Rather than fighting brittle outbound domain allowlists (which constantly break `npm`, `uv`, Playwright, and Docker builds), `vm-dev` keeps outbound internet unencumbered and breaks the **Secrets** leg:
- **Zero host credentials in the VM:** No `~/.ssh`, `~/.aws`, `~/.config/gcloud`, `~/.npmrc`, Keychain, or other project directories are mounted.
- **Host-enforced loopback isolation:** `networkOpts.hostLoopback: false` (Lima `>= 2.3.0`) blocks `host.lima.internal` / `127.0.0.1` on the macOS host side, outside guest root control.
- **Zero auto-forwarded ports on project VMs:** Steady-state `lima-dev.yaml` ignores **all** guest listening ports (`proto: "any"`, `ignore: true`, including Lima’s default port `443`), preventing localhost port-squatting. TCP-only `127.0.0.1` OAuth callback ports are enabled *temporarily* on `sbox-base` only during `sbox login` and locked again before stopping. On-demand web previews use explicit foreground SSH tunnels (`sbox forward <port>`).

## 2. Honest Limitations of `vm-dev` (Standard Mode)
1. **Guest `nftables` is soft defense-in-depth, not a root-proof kernel wall.**
   Because the VM runs rootful Docker and the Lima user has `sudo` for unencumbered dev, an adversarial root breakout inside the VM could flush guest `nftables`. Guest `nftables` filters all non-loopback / non-Docker interfaces (`lo`, `docker0`, `br-*`, `veth*` excluded), drops RFC1918/CGNAT/link-local/IPv6 ULA by default, prevents accidental LAN hits (including from Docker containers), and provides named drop counters for evals.
2. **Isolated browser OAuth token lives inside `vm-dev` VMs.**
   Running `sbox login` once signs you into your chosen agents inside `sbox-base` via your Mac browser (or device code / API key), and `vm-dev` clones inherit those revocable agent tokens (while your macOS browser cookies, Keychain, `~/.ssh`, `~/.aws`, and other projects stay 100% isolated). A prompt-injected process inside a `vm-dev` VM could read its own LLM session token.
3. **Inner agent sandboxes are relaxed inside the VM.**
   `lima-dev.yaml` configures `defaultMode: "auto"` (Claude Code classifier-gated auto mode), `approval_policy = "on-request"` with `approvals_reviewer = "auto_review"` and `sandbox_mode = "danger-full-access"` (Codex), and `enableTerminalSandbox: false` + `toolPermission: "always-proceed"` (Antigravity CLI) so agents don't fight double-sandboxing. The Escalation Contract (`0444` files in VM `$HOME`) is **guidance** for cooperative agents, not a kernel enforcement mechanism (the guest user owns the files).
4. **In-VM agent installers (`curl | bash`) during `sbox update`.**
   Official vendor install scripts (`claude.ai/install.sh`, `chatgpt.com/codex/install.sh`, `antigravity.google/cli/install.sh`) run inside the isolated `sbox-base-new` VM (never on the host Mac), and their installed versions are recorded in `sbox-base.seal` / `sbox-base-clean.seal`.
5. **RW `virtiofs` mount persists writes to the host workspace.**
   A compromised agent inside `vm-dev` can modify `.git/hooks/*`, `.git/config` (`core.fsmonitor`, `core.sshCommand`, `diff.external`), `.vscode/tasks.json`, or create symlinks targeting `~/.ssh/...` (dangling inside the VM, but resolving on macOS!).
   - **Mitigation on host:** Inspect diffs before running host tools; prefer hardened git commands on untrusted workspaces:
     ```bash
     git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c diff.external= status
     ```
   - Or use **`--strict`** mode for untrusted repositories.
6. **Lima `hostResolver` DNS (`192.168.5.{1,2,3}:53`) traverses the host resolver.**
   Guest DNS queries are answered via Lima's `hostResolver`, which can resolve host split-DNS / corporate VPN internal hostnames, `/etc/hosts` entries, or `.local` mDNS names even though direct IP egress to RFC1918/LAN/CGNAT/link-local/multicast ranges is dropped.

## 3. What `--strict` Mode Adds
- **Zero-credential by construction:** `--strict` VMs clone from the separate **`sbox-base-clean`** base VM, which is sealed before `sbox login` ever runs—so no OAuth tokens ever exist on the `--strict` disk.
- **Read-only host mount:** Mounts the host workspace read-only (`--mount-only "<workspace>"` without `:w`), preventing any host file corruption, `.git/hooks` poisoning, or host-symlink planting.
- **Isolated `/workspace-rw` copy & patch screening:** Agents work on `/workspace-rw` inside the VM, where `.git/hooks` is stripped and `.git/config` is reset to a minimal allowlisted config (preserving `remote.*.url` only). Export diffs with `sbox --strict export-patch`, which exports validated per-repo `.patch` files (capturing commits, working-tree edits, and untracked files) screened via `git apply --summary --numstat -z`, an octal regular-file mode allowlist (`100644`/`100755`, blocking symlinks `120000`, submodules `160000`, and opaque binary patches), and an expanded host-execution config blocklist (case-insensitive `.git` paths, `.gitmodules`, `.mise.toml`/`mise.toml`, `.direnv/`, `.vscode/{tasks,mcp,launch}.json`, `.claude/{settings*.json,hooks/}`, `.cursor/mcp.json`, `.codex/config.toml`, `.gemini/{mcp.json,antigravity-cli/settings.json}`, `.mcp.json`, and `.envrc`), while **warning-and-listing** other host-steering files (`CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.vscode/settings.json`, `.gemini/settings.json`, `.agents/`, `.cursor/`, `.codex/`, `.claude/`, `.husky/`, `.devcontainer/`, `Makefile`, `GNUmakefile`, `package.json`, `.pre-commit-config.yaml`, `.gitattributes`, `.github/workflows/`). Always review exported patches before applying on the host.
- **IDE Remote-SSH is prohibited in `--strict`.**

## 4. IDE Remote-SSH Caveats (Opt-In Only)
Lima generates `~/.lima/<name>/ssh.config`, allowing VS Code / Cursor / Antigravity IDE to attach via Remote-SSH. Be aware of two credential-bridging risks when attaching a host IDE:
1. **`~/.ssh/config` precedence:** Place `Include ~/.lima/*/ssh.config` *above* any `Host *` block containing `ForwardAgent yes`, or explicitly add `ForwardAgent no` / `IdentityAgent none` for `lima-*`.
2. **IDE `GIT_ASKPASS` bridging:** Host IDEs inject `VSCODE_GIT_ASKPASS_NODE` / IPC sockets into remote shells, which can allow a VM process to use the host IDE's GitHub/cloud auth while an IDE window is attached. Disable IDE git credential forwarding if you attach a host IDE to an untrusted workspace.
