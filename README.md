> [!WARNING]
> **This is basic and was thrown together quickly.** It is not audited, not production-hardened, and may break, change, or lose data without notice. Use it for experiments, and review the code before trusting it with anything that matters.

<div align="center">

# 🔒 `sbox`: Isolated Sandboxes for Coding Agents

**Let autonomous coding agents run unencumbered, while keeping your Mac locked down.**

[![CI](https://github.com/rjclarke7/sbox/actions/workflows/ci.yml/badge.svg)](https://github.com/rjclarke7/sbox/actions/workflows/ci.yml)
[![macOS Apple Silicon](https://img.shields.io/badge/macOS-Apple%20Silicon-000000?logo=apple&logoColor=white)](#-compatibility--requirements)
[![Lima >= 2.3.0](https://img.shields.io/badge/Lima-%3E%3D%202.3.0-2E8B57)](#-compatibility--requirements)
[![Python 3 Stdlib](https://img.shields.io/badge/Python-3%20stdlib%20only-3776AB?logo=python&logoColor=white)](#-compatibility--requirements)
[![Agents: Claude · AGY · Codex](https://img.shields.io/badge/Agents-Claude%20%C2%B7%20AGY%20%C2%B7%20Codex-6E40C9)](#-quick-start)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

*One portable **Agent Skill**, fast **host CLI**, fixed-port **SSH broker (`Host sbox`)**, and native **Menu Bar padlock** for running **Antigravity Desktop**, **Antigravity IDE**, **Claude Code**, **`agy`**, and **Codex CLI** inside isolated Apple Silicon Linux VMs.*

</div>

---

## ✨ Why `sbox`?

Running autonomous coding agents directly on your Mac means choosing between **endless permission prompts** or **exposing your home folder, SSH keys, cloud credentials, and local network**. `sbox` removes that trade-off across desktop, IDE, and terminal workflows:

- ⚡ **Unencumbered speed, real isolation:** Agents get a Debian 13 Linux sandbox with private Docker, `mise`, Playwright OS deps, disk-backed `/tmp`, and optional Rosetta 2 (`linux/amd64`). Inner agent settings use streamlined defaults (Claude `auto`, Codex `auto_review` + `danger-full-access`, Antigravity Desktop `Turbo` & CLI `always-proceed`) because the VM itself is the primary isolation boundary, preventing double-sandboxing.
- 🖥️ **Desktop, IDE & CLI in one shared sandbox (`sbox-dev`):** By default, `sbox` runs one warm shared VM (`sbox-dev`) with `~/sbox-workspace` mounted plus any extra folders you add via `sbox mount` or the menu bar app (Settings › Folders › Mount Folder…, or Choose Folder… in the pane). Mounted `$HOME` folders appear at matching paths inside the VM, and a `launchd` SSH broker (`Host sbox` in `~/.ssh/config`) auto-wakes `sbox-dev` on connect (~3–5s) and auto-sleeps when idle.
- 🔒 **Global On/Off padlock & native Menu Bar app:** Flip sandboxing on/off globally with `sbox on` / `sbox off` or the `🔒` / `🔓` SwiftUI Menu Bar app (`SboxMenu.app`, locally compiled via Xcode CLT `swiftc` with zero Gatekeeper quarantine). When OFF, terminal hooks pass straight through to the host binaries, `sbox-dev` stops, and the SSH broker refuses connections.
- 🛡️ **`--strict` mode for untrusted repos:** Clones from a separate base with no stored sign-ins (`sbox-base-clean`) with a **read-only** host mount, isolated `/workspace-rw`, no SSH broker exposure, and screened per-repo `.patch` export (`sbox --strict export-patch`).
- 🔌 **Cross-harness by design:** Ships as a single portable **Agent Skill** with native plugin manifests for **Antigravity** and **Claude Code**, or installs via Homebrew (`brew install rjclarke7/tap/sbox`) with `zsh`/`bash` tab completions.

### 🏗️ How It Works

![sbox architecture diagram](docs/architecture.svg)

---

## 🧩 Compatibility & Requirements

| Requirement | Supported |
| :--- | :--- |
| **Machine & OS** | Apple Silicon Mac (`arm64`), macOS 13+ (Ventura or newer) |
| **VM Engine** | **Lima `>= 2.3.0`** (`brew install lima`), the only third-party host dependency |
| **Runtime & Menu Bar** | **Python 3** (stdlib only) + **Xcode Command Line Tools** (`xcode-select --install`, optional—needed to locally compile `SboxMenu.app`) |
| **Desktop, IDE & CLI Agents** | **Antigravity Desktop**, **Antigravity IDE** (Remote-SSH via `Host sbox`), **Claude Code** (`claude`), **Antigravity CLI** (`agy`), **Codex CLI** (`codex`). CLI agents are installed inside the VM automatically; you only need logins for the ones you use. |
| **Host Shells** | `zsh` and `bash` (optional terminal gateway hook + tab completions via Homebrew) |
| **Rosetta 2 *(Optional)*** | Automatically enables `linux/amd64` binaries & Docker images inside VMs when Rosetta 2 is installed on the host Mac |

---

## 🚀 Quick Start

Choose **one** of the three options below depending on how you prefer to set up `sbox`:

### Option A: Guided Setup Inside Your Agent Harness *(Recommended)*

Install the skill in your harness, then let your agent check prerequisites, install `sbox`, and build your base sandboxes hands-free.

**1. Install the skill in your harness:**

```bash
# Universal install (Antigravity, Claude Code, Codex, Cursor, etc.):
npx skills add rjclarke7/sbox -g

# Antigravity local plugin (appears immediately in Customizations):
git clone https://github.com/rjclarke7/sbox.git ~/.gemini/config/plugins/agent-sandbox-bootstrap

# Codex / manual local skill copy:
cp -R skills/agent-sandbox-bootstrap ~/.agents/skills/agent-sandbox-bootstrap
```

Or inside **Claude Code**, run the plugin marketplace slash commands directly:

```text
/plugin marketplace add rjclarke7/sbox
/plugin install agent-sandbox-bootstrap@agent-sandbox-bootstrap
```

**2. Trigger guided setup in your agent chat (copy & paste):**

> Use the `agent-sandbox-bootstrap` skill to set up an isolated sandbox on this Mac for my coding agents.

---

### Option B: Install via Homebrew or Direct Terminal Setup

**With Homebrew** (automatically installs Lima + shell completions):

```bash
# Install latest tagged release via tap (or pass --HEAD to track main):
brew install rjclarke7/tap/sbox

# Interactive all-in-one setup (pick agents, optional shell prompt, build base VMs, and sign in):
sbox setup
```

**Without Homebrew** (from a cloned repo):

```bash
skills/agent-sandbox-bootstrap/scripts/sbox setup
```

---

### Option C: Zero-Install Portable Script

Want to audit a single self-contained file or spin up a sandbox on another Mac without installing `sbox`?

```bash
skills/agent-sandbox-bootstrap/scripts/sbox export-script --out /tmp/sbox-bootstrap.py
/tmp/sbox-bootstrap.py [--strict]
```

---

## 🧑‍💻 Day-to-Day Usage

### 🔒 Global On/Off Switch, Menu Bar Padlock & Terminal Hook

- **Global Switch (`sbox on` / `sbox off`):** Controls both the terminal hook and the `Host sbox` SSH broker.
  - **ON (`🔒`):** `claude`, `agy`, and `codex` automatically run inside `sbox-dev` when invoked in a mounted folder (or prompt to mount an unmounted non-sensitive folder). Only terminals opened after the hook was installed are routed: restart any terminal or agent session that was already open. `Host sbox` wakes `sbox-dev` on SSH connect and sleeps after idle inactivity (default 45 min).
  - **OFF (`🔓`):** Terminal hooks pass through to host binaries, `sbox-dev` is stopped, active SSH connections/forwards are closed, and the broker refuses new connections.
  - **One-shot host run:** Run `sbox --host <claude|agy|codex> [args...]` (or `command <agent>`) for an occasional unsandboxed run without flipping the global switch.
- **Native Menu Bar App (`SboxMenu.app`):** Compiled locally during `sbox setup` and run as a single lightweight background Menu Bar helper (`dev.sbox.menubar`) that supervises the SSH broker (manage with `sbox ui start|stop|rebuild|status`, or pass `--no-menubar` to `sbox setup` for a single headless `dev.sbox.broker` service). Clicking the padlock opens a Control Centre style pane: a switch to turn sandboxing on or off, a **Folder** pop-up (recent folders, folders mounted in `sbox-dev`, or Choose Folder…; choosing an unmounted folder offers to mount it first), and round launch buttons that open in that folder: Claude Code, Codex and Antigravity CLI in Terminal, Claude Desktop (Claude Desktop 2.110 or later), Antigravity Desktop, a sandbox shell and a new `--strict` sandbox. Agents you have not enabled stay visible but greyed out. Below them are Sleep/Wake `sbox-dev`, Settings… (⌘,) and Quit. The Settings window holds enabled agents and sign-in, mounted folders and the default folder, strict sandboxes (export patch, destroy, create), port forwards, VM resources and idle auto-sleep, and maintenance (update, rebuild, verify, uninstall). The header shows whether *new* agent sessions will be sandboxed; it cannot tell you about terminals that were already open. Quitting the app also stops the `Host sbox` SSH broker.
- **Connecting Antigravity Desktop & Antigravity IDE:** `sbox setup` adds a pinned `Host sbox` block at the top of `~/.ssh/config`. Point Antigravity Desktop or Antigravity IDE's Remote-SSH target at **`sbox`** and open your mirrored folders (such as `~/sbox-workspace` or any `sbox mount` directory)—the broker wakes `sbox-dev` automatically.
- **Sensitive paths stay protected:** Mounting is always blocked for `/`, `~`, `~/.ssh`, `~/.aws`, all top-level `$HOME` dotdirs, `~/go`, `~/bin`, `~/workspaces`, `~/Library`, `/opt` and everything under it, `/private/var`, `/Users/Shared` and other users' home folders, the top level of each `/Volumes/<disk>` (subfolders on external disks are allowed), and system directories. `~/Desktop`, `~/Documents` and `~/Downloads` need an explicit yes; non-interactive runs fail closed (`exit 126`).

### 🛠️ Everyday Commands

| Command | What It Does |
| :--- | :--- |
| `sbox on` / `sbox off` | Turn global sandboxing ON or OFF (stopping `sbox-dev` and closing broker SSH/forwards when OFF) |
| `sbox status [--json]` | Show global ON/OFF state, enabled agents, `sbox-dev` status/resources, active SSH/CLI sessions, mounts, and forwards |
| `sbox agents [list \| set <list>]` | View or change enabled coding agents (`claude`, `codex`, `agy`) without re-running full setup |
| `sbox mount [dir]` / `sbox unmount [dir]` | Add or remove a host folder from `sbox-dev`. If `sbox-dev` is running this restarts it, which **ends every session in it**: `--restart` does so without asking, `--no-restart` saves nothing and exits (code 25) so you can retry later. `sbox mounts` lists all |
| `sbox config [opts]` | View or update `--default-workspace`, `--idle-timeout`, `--cpus`, `--memory`, `--disk`, or `--broker-port` (`--json` supported) |
| `sbox ui [start\|stop\|rebuild\|status]` | Manage the native SwiftUI Menu Bar app (`SboxMenu.app`) |
| `sbox approvals [--json] [--watch]` | List guest `sudo` requests waiting for your Mac, active 15 minute windows and the last 10 decisions (works without the broker by connecting to the VM itself) |
| `sbox approve <id> [--window]` / `sbox deny <id>` | Approve (after retyping the id) or refuse a pending guest `sudo` request. Real terminal only, never from a script or the guest. `--window` also allows any root command from that session for 15 minutes |
| `sbox claude` / `sbox agy` / `sbox codex` | Launch an agent inside `sbox-dev` *(requires CWD inside a mounted folder; trailing args pass verbatim)* |
| `sbox` *(or `sbox shell`)* | Open an interactive shell inside `sbox-dev` *(at mirrored CWD, or `~/sbox-workspace` when outside mounted dirs)* |
| `sbox --host <claude\|agy\|codex> ...` | One-shot unsandboxed run on your Mac without turning off global sandboxing |
| `sbox --strict <claude\|agy\|codex\|shell>` | Launch in per-repo zero-credential, read-only host mount mode (never exposed via `Host sbox`) |
| `sbox exec <command...>` | Run any command inside `sbox-dev` (or `--strict` VM with `--strict`) |
| `sbox forward <port\|host:guest>...` | Temporarily forward guest ports to `127.0.0.1` (`Ctrl-C` to close); or `sbox forward add\|remove\|list` via broker |
| `sbox --strict export-patch [--out <dir>]` | Export validated per-repo `.patch` files (commits, edits, and new files) from a `--strict` sandbox |
| `sbox list` | Show `sbox-dev`, base VMs, any `--strict` or legacy VMs, status, disk usage, and workspace/mount summary |
| `sbox refresh [-y] [--clean-auth]` | Rebuild `sbox-dev` (or `--strict` VM) from the latest sealed base (preserves desktop OAuth tokens unless `--clean-auth`) |
| `sbox stop` / `sbox destroy` | Stop `sbox-dev` (or `--strict` VM); delete a `--strict` VM (or `sbox-dev` with `--name sbox-dev`) |
| `sbox setup` | All-in-one interactive setup (agents, default workspace, shell hook, base VMs, login, `sbox-dev`, single Menu Bar + SSH broker service; `--no-menubar` for headless broker) |
| `sbox update` / `sbox login [agent]` | Rebuild base VMs (keeping logins) or refresh agent logins (auto-opens OAuth URLs in macOS browser; `agy` seeds both CLI & Antigravity GUI) |
| `sbox uninstall [-y]` | Cleanly remove tracked VMs, LaunchAgents, SSH `Host sbox` block, CLI, local state, and shell RC blocks |

<details>
<summary><b>💡 Working with Host-Mirrored Workspace Mounts (<code>sbox-dev</code>)</b> (click to expand)</summary>

- **1:1 Host-Mirrored Paths:** Every mounted folder under `$HOME` (default `~/sbox-workspace`, plus any `sbox mount` folder) is bind-mounted at the matching relative path under guest `$HOME` as a real directory (not a symlink), while also remaining available at `/Users/<user>/...`.
- **Cross-OS native artifacts:** Host macOS (`darwin/arm64`) and sandbox Linux (`linux/aarch64`) share mounted folders live — native builds (`node_modules/` with `esbuild`/`sharp`/`better-sqlite3`, `.venv/`, or Rust `target/`) are not ABI-compatible across OSes. Install dependencies inside the VM, or point `CARGO_TARGET_DIR` / `UV_PROJECT_ENVIRONMENT` to VM-local disk (`/tmp` or `~`).
- **Small-file throughput & caches:** VM-local `ext4` (`~`, `/tmp`, Docker named volumes) is much faster than `virtiofs` for heavy build caches; `pnpm` store and `uv` copy mode are preconfigured to stay off `virtiofs`.
- **APFS case-insensitivity & host editor file watchers:** The `virtiofs` workspace mount inherits macOS APFS case-insensitivity, and saves from a Mac IDE may not trigger Linux `inotify` inside the VM — use polling (`CHOKIDAR_USEPOLLING=1` / `WATCHPACK_POLLING=true`) when running in-VM dev servers while editing on macOS.
- **Git worktrees:** Standalone `git worktree` directories point to a parent `.git/worktrees` path outside the mount; mount the parent repository instead.

</details>

<details>
<summary><b>⚙️ Advanced / Auditing Commands</b> (click to expand)</summary>

- `sbox create --workspace <dir> [--name <vm>] [--strict] [--cpus 4] [--memory 8] [--disk 60] --artifact-only`: Generate an auditable, standalone Python bootstrap script without running it.
- `sbox verify <vm-name> [--expected-mounts <n>] [--expected-mount <path>] [--strict]`: Verify isolation invariants, network blocks, `sshd` hardening, and mounts on a running sandbox.
- `sbox validate-patch <file.patch>`: Screen any patch file against the strict security rules before applying it on your Mac.
- `sbox --version` / `sbox --help`: Print CLI version or complete option reference.

</details>

---

## 🛡️ Security Boundaries

Instead of fragile outbound domain allowlists that constantly break `npm`, `pip`, `cargo`, and Docker builds, `sbox` keeps public internet access working and **removes host secrets and local access from the sandbox**:

| Security Boundary | Standard Shared Mode (`sbox-dev` / `Host sbox`) | Strict Mode (`--strict`) |
| :--- | :---: | :---: |
| **Host `~` (except folders you mount), Keychain, `~/.ssh`, `~/.aws`, top-level dotdirs, `/opt/homebrew`, unmounted folders** | 🚫 Not mounted | 🚫 Not mounted |
| **Host localhost (`127.0.0.1` / `host.lima.internal`)** | 🚫 Blocked *(host-enforced via `hostLoopback: false`)* | 🚫 Blocked *(host-enforced via `hostLoopback: false`)* |
| **Local network (LAN / VPN / cloud metadata)** | 🛡️ Blocked by guest `nftables` *(soft guard; removable by guest root)* | 🛡️ Blocked by guest `nftables` *(soft guard; removable by guest root)* |
| **SSH broker (`Host sbox`) & Remote-SSH hardening** | 🔒 `00-sbox-remote.conf` disables agent/Unix-socket/X11/tunnel forwarding; IDE git auth & auto-port-forward pre-disabled | 🚫 **No SSH broker / `Host sbox` access** |
| **Port forwarding to your Mac** | 🚫 Opt-in only (`sbox forward` / Menu Bar) | 🚫 Blocked *(requires `--allow-strict`)* |
| **Agent login tokens inside sandbox** | 🔑 Isolated OAuth tokens *(from `sbox login` / Desktop hub)* | 🚫 **Zero credentials** *(separate clean base)* |
| **Workspace isolation & access** | ✏️ **Shared VM** across mounted folders *(co-tenant; RW live sync)* | 🔒 **Per-repo VM, read-only host mount** |
| **Bringing changes back to Mac** | 🔄 Live in mounted folders | 📋 Screened per-repo `.patch` export |

> [!NOTE]
> **Honest Limitations:**
> - **Shared `sbox-dev` co-tenancy:** In standard mode, all mounted folders (`~/sbox-workspace` and `sbox mount` directories) live inside the same `sbox-dev` VM with read-write host sync and revocable OAuth tokens. Review diffs before running host git commands (e.g. `git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c diff.external= status`), and use **`sbox --strict`** for any untrusted repository.
> - **Guest root & soft `nftables`:** Inside any VM, the guest user has passwordless `sudo` and rootful Docker for unencumbered dev. Host loopback (`hostLoopback: false`), missing host secrets, and `--strict` read-only mounts are enforced on the macOS host; LAN/RFC1918/metadata filtering is guest-side `nftables` defense-in-depth and can be flushed by guest root.
> - **Remote-SSH IDE defense-in-depth:** `00-sbox-remote.conf` disables SSH agent forwarding and Unix socket forwarding at the guest `sshd` layer, and pre-seeded remote IDE settings disable git credential helpers and automatic port forwarding—though an attached host IDE window still holds a user-initiated remote UI channel.
> - **Escalation Contract:** Every sandbox instructs agents to stop and ask you for high-level host actions (like `git push`, private clones, or host port forwarding) instead of attempting workarounds.
> - For the complete threat model (including `sbox-dev` co-tenancy, Remote-SSH caveats, host DNS behavior, and patch screening details), read [threat-model.md](skills/agent-sandbox-bootstrap/references/threat-model.md) and [escalation-contract.md](skills/agent-sandbox-bootstrap/references/escalation-contract.md).

---

## 🧹 Clean Uninstall

```bash
sbox uninstall
```

Shows what will be removed and asks to confirm before deleting tracked `sbox` VMs (including `sbox-dev`), the background LaunchAgent (`dev.sbox.menubar`, or `dev.sbox.broker` in headless `--no-menubar` mode), the `# >>> sbox ssh >>>` block in `~/.ssh/config`, `~/.local/bin/sbox`, local sandbox state (including `SboxMenu.app`), and terminal hook snippets in `~/.zshrc`/`~/.bashrc` *(pass `-y` for non-interactive use)*. If installed via Homebrew, run `sbox uninstall` **first** and then `brew uninstall sbox`: Homebrew cannot run clean-up code, so `brew uninstall` on its own leaves the VMs, `Host sbox` SSH block, shell hooks and menu bar app behind. If you already removed it with Homebrew, finish with `~/.local/state/agent-sandbox/runtime/scripts/sbox uninstall` (a private copy sbox keeps for this) or **Finish Uninstalling sbox…** in the menu bar. Your workspace folders, installed skills, unrelated Lima VMs, and Lima's image cache stay completely untouched.

---

## 🗂️ Repository Layout & Verification

- `skills/agent-sandbox-bootstrap/`: Canonical cross-harness Agent Skill (`SKILL.md`, `scripts/sbox`, `scripts/shell-hook.sh`, `menubar/`, `completions/`, `assets/lima-dev.yaml`, and security references)
- `skills/agent-sandbox-bootstrap/assets/guest/`: Guest programs kept out of `lima-dev.yaml` (Lima copies that file into every instance): the sudo approval plugin source (`sbox_approval.c`), `sbox-approvald.py`, `sbox-status.sh`, `sbox-sudo-failsafe.sh` and the host-home mirror helper `sbox-apply-mounts.py`. Only `sbox update` delivers them, as a read-only mount on the temporary base VM; first-boot provisioning checks each file against the sha256 passed in `SBOX_GUEST_SHA256` and bakes it into `/usr/local/share/sbox/guest`, and the mount is removed before the base is sealed. Clones inherit the baked copy, and per-boot provisioning reinstalls from it after re-checking its `SHA256SUMS` (on a mismatch sudo is denied and the boot fails). Exported bootstrap scripts carry the same files and deliver them the same way.
- `Formula/sbox.rb`: Homebrew formula template (synced automatically to `rjclarke7/homebrew-tap` on tagged releases via `.github/workflows/release.yml`)
- `.github/workflows/`: Apple Silicon Layer 0 CI (`ci.yml`) and automated GitHub Release + Homebrew tap sync (`release.yml`)
- `plugin.json` & `.claude-plugin/`: Native plugin manifests for Antigravity and Claude Code
- `evals/`: Automated verification suite (static & mocked host tests, live disposable VM security & capability checks, and offline agentic grader tests)

```bash
# Fast host verification (syntax, linting, unit & mocked CLI/hook tests, grader self-test; $0, ~30s)
./evals/run-evals.sh --layer 0

# Live disposable Lima VM security, capability, and full lifecycle checks ($0, zero LLM calls)
./evals/run-evals.sh --layer 1
./evals/run-evals.sh --layer 1 --strict

# Grader offline self-test (Layer 2 live agentic runner is scaffolded for a future release)
python3 ./evals/layer2-agentic/grade.py --self-test
```
