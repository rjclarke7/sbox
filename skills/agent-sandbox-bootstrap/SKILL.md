---
name: agent-sandbox-bootstrap
description: Bootstraps isolated Apple Silicon macOS Lima VM sandboxes (Debian 13, shared sbox-dev with SSH broker and SwiftUI Menu Bar padlock for Antigravity Desktop, IDE, and CLI agents, plus zero-credential --strict per-repo mode). Guides users step-by-step through workstation setup (`sbox setup`) or portable zero-install script export (`sbox export-script`).
license: MIT
compatibility: macOS Apple Silicon (macOS 13+, Lima >= 2.3.0, Python 3). Cross-harness Agent Skill (Antigravity, Claude Code, Codex CLI).
---

# Agent Sandbox Bootstrap

Guide the user in plain English—assume they have **zero prior context** about Lima, `sbox`, or how this works. Focus every question and summary on **user outcomes and day-to-day behavior**, not technical internals (anyone who wants to audit exact file paths or shell commands can inspect `scripts/sbox` and `assets/lima-dev.yaml` directly).

Throughout these instructions, `<skill-dir>` means the directory containing this `SKILL.md` file.

## Hard Rules
1. **Never freehand-generate `lima.yaml` or bootstrap scripts.** Always invoke `<skill-dir>/scripts/sbox`.
2. **Never write host scripts, state, or Lima configs inside a project workspace.**
3. **Always summarize the outcomes clearly and get explicit confirmation** before running `sbox setup`, `sbox install`, or `sbox update`.
4. **Harness elevation & long-running steps:** `sbox setup` writes to `~/.local/bin` (unless Homebrew-managed), `~/.local/state`, `~/.ssh/config`, `~/Library/LaunchAgents`, and shell RC files, and builds the base VMs over the network (typically **2–4 minutes** on a cold run). Request host/network elevation before running it, use a long timeout (or run in the background), and report progress rather than retrying prematurely. "Request elevation" means asking the user to approve it in the harness, never disabling or working round the harness sandbox yourself.
5. **Confirm before any other state-changing `sbox` command.** Explain the effect and get explicit confirmation before `sbox uninstall`, `sbox destroy`, `sbox refresh` (wipes VM-local state), `sbox mount` / `sbox unmount` / `sbox config --restart` (restart `sbox-dev` and end every session in it) and `sbox off`.
6. **Never bypass the sandbox on the user's behalf.** Do not run `sbox off`, `sbox --host <agent>`, `command <agent>` or a host agent binary by full path to get round a sandbox limit, and do not edit `shell-hook.sh`, the `# >>> agent-sandbox` rc blocks, `~/.local/state/agent-sandbox/config.json` or the `# >>> sbox ssh >>>` block in `~/.ssh/config`. If something needs host access, stop and tell the user.
7. **Say plainly that the current session is not sandboxed.** Setup only routes agents started from new terminals. After setup, `sbox on` or `sbox agents set`, tell the user that every terminal and agent session already open (including the one running this skill) still runs on the host until it is closed and reopened.

---

## Step 1 — Brief Orientation & Prerequisite Check
Open with a 2-sentence plain-English explanation:
> This sets up an isolated Linux sandbox on your Mac where **Antigravity Desktop**, **Antigravity IDE**, and CLI coding agents (`claude`, `agy`, `codex`) can run freely—with their own Docker and dev tools. The sandbox can see only the folders you mount (the rest of your home folder, SSH keys and cloud credentials stay on the Mac), and local network access is blocked by default. You choose which project folders to mount, flip sandboxing ON or OFF globally from a Menu Bar padlock (`🔒`/`🔓`) or terminal, and use `--strict` read-only sandboxes for untrusted repos.

Before asking setup questions (unless exporting a script for another Mac), check host prerequisites:
- **Apple Silicon macOS** (`uname -m` must be `arm64`, macOS 13+).
- **Lima `>= 2.3.0`** (`limactl --version`). If missing or older, tell the user to run `brew install lima` (or `brew upgrade lima`) and wait.
- **Python 3** (`python3 --version` executes without triggering an Xcode CLT popup). If missing, tell the user to run `xcode-select --install` (or `brew install python`) and wait.
- **Xcode Command Line Tools** (`xcode-select -p` — optional, needed only to locally compile the native Menu Bar padlock app `SboxMenu.app`; CLI & SSH broker work without it).

---

## Step 2 — Short Guided Setup Interview
Skip any question the user already answered. Keep questions outcome-focused:

1. **How would you like to set this up?**
   - **Set up this Mac (Recommended):** Installs `sbox`, builds your reusable base sandboxes once (~2–4 minutes), creates your shared `sbox-dev` sandbox with `Host sbox` SSH access, and sets up the Menu Bar padlock app.
   - **Export a portable script only:** Generates a single standalone Python script you can inspect and run on another Mac without installing anything here.
2. **Which coding agent(s) do you want to use in the sandbox?** *(Mac setup only)*
   - Choose any combination of **`claude`**, **`codex`**, **`agy`**.
   - Explain: only your chosen agent(s) are set up, signed in, and intercepted in your terminal.
3. **Which default workspace folder should always be mounted?** *(Mac setup only)*
   - Default is **`~/sbox-workspace`** (created automatically if missing). Extra project folders can be mounted or unmounted anytime via `sbox mount` or `+ Mount Folder…` in the Menu Bar.
4. **Should your normal terminal commands (`claude` / `agy` / `codex`) automatically run inside the sandbox when ON, and do you want the Menu Bar padlock app?** *(Mac setup only)*
   - **Terminal hook (Recommended: Yes):** When global sandboxing is ON (`sbox on`), typing `claude`, `agy`, or `codex` runs inside `sbox-dev` (prompting once to mount an unmounted project folder). Flip `sbox off` anytime for 0ms direct Mac runs, or use `sbox --host <agent>` for a single host run.
   - **Menu Bar padlock app (Recommended: Yes):** Compiles `SboxMenu.app` locally for one-click ON/OFF toggling, mounting folders, opening Antigravity / IDE / terminal, and managing port forwards (`--no-menubar` to skip).

---

## Step 3 — Confirm Outcomes & Run Setup Directly

### Path A: Set Up This Mac (`sbox setup`)

1. **Summarize what will happen in plain user terms and ask once to proceed:**
   - Configures `sbox` for your chosen agent(s) and default workspace (`~/sbox-workspace` or your chosen folder).
   - *(If opted into the terminal hook)* Routes your chosen agent command(s) into `sbox-dev` while global sandboxing is ON (and blocks sensitive host paths like `~`, `/`, `~/.ssh`, `/opt/homebrew`).
   - Builds your reusable base sandboxes hands-free (~2–4 minutes, one-time): a zero-credential base (`sbox-base-clean`) for `--strict` mode and a working base (`sbox-base`) for everyday `sbox-dev` sessions, with inner agent prompts relaxed (`auto`, `auto_review`, `always-proceed`).
   - Creates your shared `sbox-dev` sandbox with host-mirrored `$HOME` paths, adds `Host sbox` to `~/.ssh/config` with a pinned host key, starts the background `launchd` SSH broker (auto-wakes `sbox-dev` when Antigravity Desktop or Antigravity IDE connects, auto-sleeps after idle inactivity), and compiles `SboxMenu.app` *(unless skipped)*.
   - Reversible anytime with **`sbox uninstall`** (removes tracked sandbox VMs, LaunchAgents, the `Host sbox` SSH block, CLI, state, and terminal hooks; leaves your workspace folders, installed skill, and Lima’s image cache untouched).

2. **After confirmation, run setup directly (requesting host/network elevation as needed):**
   Pass `<selected-agents>` as a comma-separated lowercase list with no spaces (e.g. `claude`, `claude,codex`, or `claude,codex,agy`). Note `--no-login` lets setup complete non-interactively so the user can run interactive browser/code OAuth in their terminal next:
   ```bash
   <skill-dir>/scripts/sbox setup --agents "<selected-agents>" --default-workspace "<workspace-dir>" --shell-hook --no-login
   ```
   *(Replace `--shell-hook` with `--no-shell-hook` if declined, and append `--no-menubar` if the user skipped the Menu Bar app. If `sbox` is already installed via Homebrew, you can invoke `sbox setup ...` directly.)*

3. **Prompt the user for their one-time terminal sign-in & wrap up with a short cheat sheet:**
   - If `--no-shell-hook` was chosen and `~/.local/bin` is not on `$PATH`, note they can add `export PATH="$HOME/.local/bin:$PATH"` or run `~/.local/bin/sbox`.
   - Tell the user clearly: **terminals and agent sessions that were already open, including this one, are not sandboxed.** Close them and open new ones; check with `type claude` (it should say "shell function").
   - Tell the user to open a new terminal tab and run **`sbox login`** once: it asks which sign-in method to use per agent (Claude subscription/Console/SSO, ChatGPT browser/device/API key, Google code paste), signs in inside `sbox-base` (opening localhost callback ports only during login), re-seals `sbox-base`, and syncs logins to `sbox-dev`.
   - **Connecting Antigravity Desktop & Antigravity IDE:** Point Remote-SSH at **`sbox`** (already configured at the top of `~/.ssh/config`) and open `~/sbox-workspace` or any folder you mount.
   - **Everyday commands:**
     - `sbox on` / `sbox off` *(or Menu Bar `🔒`/`🔓`)* — Toggle global sandboxing ON/OFF (stopping `sbox-dev` and closing SSH/forwards when OFF)
     - `sbox mount [dir]` / `sbox unmount [dir]` / `sbox mounts` — Mount or unmount folders in `sbox-dev`
     - `claude` / `agy` / `codex` *(with shell hook ON)* or `sbox claude` / `sbox` — Run inside `sbox-dev`
     - `sbox --host <claude|agy|codex>` — One-shot unsandboxed host run without turning off global sandboxing
     - `sbox --strict [claude]` & `sbox --strict export-patch [--out <dir>]` — Per-repo VM with a read-only mount and no stored sign-ins, for untrusted repos (agents start signed out)
     - `sbox forward 3000 [8080:8000 ...]` *(or `sbox forward add|remove|list`)* — Forward local dev servers to `127.0.0.1`
     - `sbox status` / `sbox config` / `sbox ui` / `sbox list` / `sbox refresh` / `sbox stop` / `sbox destroy` / `sbox login` / `sbox uninstall`

---

### Path B: Export a Portable Script (`sbox export-script`)

1. Ask only where to save the script (outside the workspace; default `~/.local/state/agent-sandbox/sbox-bootstrap.py`, or `--print-script`) and whether to default to `--strict`.
2. Run:
   ```bash
   <skill-dir>/scripts/sbox export-script [--out "<path>"] [--print-script] [--strict] [--cpus 4] [--memory 8] [--disk 60]
   ```
3. Share the script path and note two key details:
   - It is a self-contained Python 3 bootstrap script that works from any project directory on any Apple Silicon Mac (`./sbox-bootstrap.py` or `python3 ./sbox-bootstrap.py` mounts the current directory, or pass `--workspace <dir>` / `--strict`).
   - It provisions the isolated Debian 13 + Docker + `mise` + Playwright VM and Escalation Contract, without pre-installing specific agent CLIs or the shared `Host sbox` broker (use `sbox setup` on the target Mac for the full Desktop/IDE/CLI workflow).

---

## Troubleshooting & Recovery

| Symptom | Fix |
| :--- | :--- |
| `sbox: command not found` after `--no-shell-hook` | Add `export PATH="$HOME/.local/bin:$PATH"` to your shell profile, or run `~/.local/bin/sbox`. |
| `sbox is currently OFF` | Run `sbox on` (or click `🔓` → Turn On in the Menu Bar), or use `sbox --host <agent>` / `sbox --strict`. |
| Non-TTY agent run exits `126` | Mount the folder first (`sbox mount` in that directory), or use `sbox --host <agent>` explicitly. |
| `Host sbox` SSH connection refused | Ensure global sandboxing is ON (`sbox status`), or restart the broker with `sbox on` / `sbox setup`. |
| `SboxMenu.app` failed to compile | Install Xcode CLT (`xcode-select --install`) and run `sbox ui rebuild`. |
| `sbox update` fails halfway or one vendor installer fails | Safe to re-run `sbox update` (builds in temp `sbox-base-new`), or limit agents via `sbox update --agents claude` (etc.). |
| `Base VM 'sbox-base' must be Stopped` | Run `limactl stop sbox-base` (or `limactl stop sbox-base-clean`), then retry. |
| `Base VM is unsealed` or stale-seal warning | Run `sbox update` (or `sbox login` in an interactive terminal if login was interrupted). |
| Lima version error (`< 2.3.0`) | Run `brew upgrade lima`, then retry. |
| `python3` missing / Xcode CLT popup | Run `xcode-select --install` (or `brew install python`), then retry. |

## References
- Security model, `sbox-dev` co-tenancy, OAuth scope & IDE Remote-SSH caveats: `references/threat-model.md`
- VM-injected Escalation Contract (guidance for agents inside the VM): `references/escalation-contract.md`
