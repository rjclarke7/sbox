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

*One portable **Agent Skill** & fast **host CLI** for running **Claude Code**, **Antigravity (`agy`)**, and **Codex CLI** inside isolated Apple Silicon Linux VMs, with their own Docker, dev tools, ~5–10s per-project startup, and zero host credentials.*

</div>

---

## ✨ Why `sbox`?

Running autonomous coding agents directly on your Mac means choosing between **endless permission prompts** or **exposing your home folder, SSH keys, cloud credentials, and local network**. `sbox` removes that trade-off:

- ⚡ **Unencumbered speed, real isolation:** Agents get a full Debian 13 Linux sandbox with private Docker, `mise`, Playwright OS deps, disk-backed `/tmp`, and optional Rosetta 2 (`linux/amd64`). Inner agent sandboxes use streamlined defaults (Claude `auto`, Codex `auto_review`, Antigravity `always-proceed`) because the VM itself is the primary isolation boundary.
- 🚀 **5–10 second project startup, non-destructive updates:** Build two sealed base VMs once (~2–4 min). New projects clone via APFS Copy-on-Write in seconds and resume in ~1s when warm. `sbox login` syncs refreshed logins into existing `vm-dev` sandboxes without wiping Docker volumes or caches, and `sbox update` lets you rebuild projects on your own schedule with `sbox refresh`.
- 💻 **Keep your Mac IDE workflow:** In standard mode (`vm-dev`), edits sync live with your project folder so you can review diffs, browse files, and use your favorite macOS editor as usual, with opt-in multi-port previewing (`sbox forward 3000 8080:8000`).
- 🛡️ **Zero-trust `--strict` mode for untrusted repos:** Clones from a separate zero-credential base (`sbox-base-clean`) with a **read-only** host mount, then exports screened per-repo `.patch` files for you to review before applying.
- 🔌 **Cross-harness by design:** Ships as a single portable **Agent Skill** with native plugin manifests for **Antigravity**, **Claude Code**, and **Codex CLI**, or installs via Homebrew (`brew install rjclarke7/tap/sbox`) with tab completions.

### 🏗️ How It Works

```mermaid
flowchart TB
  subgraph Host["🍎 Your Mac — Workflow & Sealed Bases"]
    Dev["💻 Mac IDE & Terminal — sbox CLI · Shell Gateway"]
    Bases["📦 Dual Sealed Bases — sbox-base (OAuth) · sbox-base-clean (0 creds)"]
  end

  subgraph VM["🐧 Per-Project Linux Sandbox — Apple VZ · Debian 13"]
    Mount["📁 Single Workspace (virtiofs) — vm-dev: live RW · --strict: RO copy"]
    Stack["🤖 Agents & Dev Stack — claude · agy · codex · Docker · mise · Playwright"]
    Guard["🛡️ Isolation Guard — no ~ mount · hostLoopback: false · nftables"]
  end

  Internet(["🌐 Public Internet — npm · PyPI · Docker Hub · APIs"])
  Secrets["🔒 Protected Mac Surface — ~/.ssh · ~/.aws · Keychain · ~ · localhost & LAN"]

  Dev <-->|"Live RW or --strict .patch"| Mount
  Dev -.->|"Opt-in: sbox forward"| Stack
  Bases -->|"APFS CoW clone (~5–10s) · auth sync"| Stack
  Mount <--> Stack
  Stack --> Guard
  Guard -->|"Allowed: Outbound HTTPS"| Internet
  Guard x--x|"Blocked & never mounted"| Secrets

  classDef host fill:#1e3a5f,stroke:#60a5fa,stroke-width:2px,color:#eff6ff
  classDef base fill:#312e81,stroke:#818cf8,stroke-width:2px,color:#eef2ff
  classDef mount fill:#78350f,stroke:#fbbf24,stroke-width:2px,color:#fffbeb
  classDef vm fill:#064e3b,stroke:#34d399,stroke-width:2px,color:#ecfdf5
  classDef guard fill:#1f2937,stroke:#9ca3af,stroke-width:2px,color:#f9fafb
  classDef web fill:#0c4a6e,stroke:#38bdf8,stroke-width:2px,color:#f0f9ff
  classDef secret fill:#7f1d1d,stroke:#ef4444,stroke-width:2px,color:#fef2f2

  class Dev host
  class Bases base
  class Mount mount
  class Stack vm
  class Guard guard
  class Internet web
  class Secrets secret

  style Host fill:none,stroke:#64748b,stroke-width:1.5px,stroke-dasharray:4 4
  style VM fill:none,stroke:#10b981,stroke-width:1.5px,stroke-dasharray:4 4

  linkStyle 5 stroke:#38bdf8,stroke-width:2px
  linkStyle 6 stroke:#ef4444,stroke-width:2px,stroke-dasharray:5 5
```

---

## 🧩 Compatibility & Requirements

| Requirement | Supported |
| :--- | :--- |
| **Machine & OS** | Apple Silicon Mac (`arm64`), macOS 13+ |
| **VM Engine** | **Lima `>= 2.3.0`** (`brew install lima`), the only third-party host dependency |
| **Runtime** | **Python 3** (standard library only; included with Xcode Command Line Tools or `brew install python`) |
| **Coding Agents** | **Claude Code** (`claude`), **Antigravity CLI** (`agy`), **Codex CLI** (`codex`). **Not required on your Mac**: they are installed automatically inside the sandbox VM, so you only need accounts/logins for the ones you use. |
| **Host Shells** | `zsh` and `bash` (optional terminal gateway prompt + tab completions via Homebrew) |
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

### 🔐 Optional Padlock Terminal Prompt

Enable the shell hook during install and just keep typing `claude`, `agy`, or `codex` as usual. Whenever you're in a new project folder, a clean gateway prompt asks how to run:

```text
        .-------.
       /  .---.  \     SANDBOX GATEWAY · claude
       |  |   |  |     ──────────────────────────────────────
      ╭───────────╮    Workspace : ~/code/my-app
      │    .-.    │    FS Scope  : Workspace-only
      │    | |    │    Secrets   : Zero host ~/.ssh / ~/.aws
      │    `-'    │    Network   : Host localhost & LAN blocked
      ╰───────────╯

  Launch claude inside isolated sandbox?
    [1] Yes, once (default)          [3] No, host once
    [2] Yes, always for project      [4] No, always host (this dir)
```

- **Fail-closed by default:** Non-interactive scripts with no saved preference refuse to silently fall back to your Mac.
- **Project-aware boundaries:** Saving "always sandbox" for a parent folder never silently applies to a nested git repo; saving "always host" applies *only* to that exact directory.
- **Sensitive paths protected:** In `/`, `~`, `~/Library`, `~/.ssh`, `~/.aws`, and system directories, mounting is blocked and running on your Mac requires explicit confirmation.

### 🛠️ Everyday Commands

| Command | What It Does |
| :--- | :--- |
| `sbox claude` / `sbox agy` / `sbox codex` | Launch an agent inside this project's sandbox *(all trailing args pass verbatim)* |
| `sbox` *(or `sbox shell`)* | Open an interactive shell inside this project's sandbox |
| `sbox --strict claude` | Launch in zero-credential, read-only host mount mode |
| `sbox exec <command...>` | Run any command inside this project's sandbox |
| `sbox forward 3000 [8080:8000 ...]` | Temporarily preview one or more sandbox dev servers in your Mac browser (`<port>` or `<host>:<guest>`, `Ctrl-C` to close) |
| `sbox --strict export-patch [--out <dir>]` | Export validated per-repo `.patch` files (commits, edits, and new files) from a `--strict` sandbox |
| `sbox list` | Show all `sbox` sandboxes, modes (including `(stale)` after a base update), status, disk usage, and project paths |
| `sbox refresh [-y]` | Rebuild this project's sandbox from the latest sealed base (keeps workspace files safe; resets VM-local caches) |
| `sbox stop` / `sbox destroy` | Stop or permanently delete this project's sandbox |
| `sbox forget` | Clear saved terminal prompt preferences for the current folder/project |
| `sbox setup` | All-in-one interactive setup (multiselect agents, optional shell prompt, build base VMs, and sign in) |
| `sbox update` / `sbox login [agent]` | Rebuild base sandboxes (preserving logins) or refresh saved logins (supports `--auth <agent>=<mode>`; syncs to `vm-dev` VMs without wiping them) |
| `sbox uninstall` | Cleanly remove tracked sandboxes, CLI, local state, and shell prompt snippets |

<details>
<summary><b>💡 Working with Live Workspace Mounts (<code>vm-dev</code>)</b> (click to expand)</summary>

- **Cross-OS native artifacts:** Host macOS (`darwin/arm64`) and sandbox Linux (`linux/aarch64`) share the workspace folder live — native builds (`node_modules/` with `esbuild`/`sharp`/`better-sqlite3`, `.venv/`, or Rust `target/`) are not ABI-compatible across OSes. Install dependencies inside the VM, or point `CARGO_TARGET_DIR` / `UV_PROJECT_ENVIRONMENT` to VM-local disk (`/tmp` or `~`).
- **Small-file throughput & caches:** VM-local `ext4` (`~`, `/tmp`, Docker named volumes) is much faster than `virtiofs` for heavy build caches; `pnpm` store and `uv` copy mode are preconfigured to stay off `virtiofs`.
- **APFS case-insensitivity & host editor file watchers:** The `virtiofs` workspace mount inherits macOS APFS case-insensitivity, and saves from a Mac IDE may not trigger Linux `inotify` inside the VM — use polling (`CHOKIDAR_USEPOLLING=1` / `WATCHPACK_POLLING=true`) when running in-VM dev servers while editing on macOS.
- **Git worktrees:** Standalone `git worktree` directories point to a parent `.git/worktrees` path outside the workspace mount; run `sbox` from the parent repository or a standalone clone.

</details>

<details>
<summary><b>⚙️ Advanced / Auditing Commands</b> (click to expand)</summary>

- `sbox create --workspace <dir> [--name <vm>] [--strict] [--cpus 4] [--memory 8] [--disk 60] --artifact-only`: Generate an auditable, standalone Python bootstrap script without running it.
- `sbox verify <vm-name> [--expected-mounts <n>] [--strict]`: Verify isolation invariants, network blocks, and dev capabilities on a running sandbox.
- `sbox validate-patch <file.patch>`: Screen any patch file against the strict security rules before applying it on your Mac.
- `sbox --version` / `sbox --help`: Print CLI version or complete option reference.

</details>

---

## 🛡️ Security Boundaries

Instead of fragile outbound domain allowlists that constantly break `npm`, `pip`, `cargo`, and Docker builds, `sbox` keeps public internet access working and **removes host secrets and local access from the sandbox**:

| Security Boundary | Standard Mode (`vm-dev`) | Strict Mode (`--strict`) |
| :--- | :---: | :---: |
| **Host `~`, Keychain, `~/.ssh`, `~/.aws`, other projects** | 🚫 Completely absent | 🚫 Completely absent |
| **Host localhost (`127.0.0.1` / `host.lima.internal`)** | 🚫 Blocked *(host-enforced via `hostLoopback: false`)* | 🚫 Blocked *(host-enforced via `hostLoopback: false`)* |
| **Local network (LAN / VPN / cloud metadata)** | 🛡️ Blocked by guest `nftables` *(soft guard; removable by guest root)* | 🛡️ Blocked by guest `nftables` *(soft guard; removable by guest root)* |
| **Automatic port forwarding to your Mac** | 🚫 Blocked *(opt-in `sbox forward`)* | 🚫 Blocked *(requires `--allow-strict`)* |
| **Agent login tokens inside sandbox** | 🔑 Isolated OAuth session *(from `sbox login`)* | 🚫 **Zero credentials** *(separate clean base)* |
| **Project workspace access** | ✏️ Read-write *(live in Mac IDE; agent can modify host-side git hooks/config)* | 🔒 **Read-only** *(edits stay in isolated copy)* |
| **Bringing changes back to Mac** | 🔄 Live in workspace | 📋 Screened per-repo `.patch` export |

> [!NOTE]
> **Honest Limitations:**
> - **Guest root & soft `nftables`:** Inside the VM, the guest user has passwordless `sudo` and rootful Docker for unencumbered dev. Host loopback (`hostLoopback: false`), missing host secrets, and `--strict` read-only mounts are enforced on the macOS host; LAN/RFC1918/metadata filtering is guest-side `nftables` defense-in-depth and can be flushed by guest root.
> - **Standard mode (`vm-dev`)** is built for trusted everyday projects: your agent's revocable OAuth session lives inside the VM and workspace edits sync directly to your Mac. Review diffs before running host tools (e.g. `git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c diff.external= status`), and use **`--strict`** for untrusted repositories.
> - **Escalation Contract:** Every sandbox instructs agents to stop and ask you for high-level host actions (like `git push` or cloning a private repo) instead of attempting workarounds.
> - For the complete threat model (including IDE Remote-SSH caveats, host DNS behavior, and patch screening details), read [threat-model.md](skills/agent-sandbox-bootstrap/references/threat-model.md) and [escalation-contract.md](skills/agent-sandbox-bootstrap/references/escalation-contract.md).

---

## 🧹 Clean Uninstall

```bash
sbox uninstall
```

Shows what will be removed and asks to confirm before deleting tracked `sbox` VMs, `~/.local/bin/sbox`, local sandbox state, and terminal prompt snippets in `~/.zshrc`/`~/.bashrc` *(pass `-y` for non-interactive use)*. If installed via Homebrew, follow up with `brew uninstall sbox`. Your installed skills, unrelated Lima VMs, and Lima's image cache stay completely untouched.

---

## 🗂️ Repository Layout & Verification

- `skills/agent-sandbox-bootstrap/`: Canonical cross-harness Agent Skill (`SKILL.md`, `scripts/sbox`, `scripts/shell-hook.sh`, `completions/`, `assets/lima-dev.yaml`, and security references)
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
