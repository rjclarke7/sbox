---
name: agent-sandbox-bootstrap
description: Bootstraps an isolated Apple Silicon macOS Lima VM sandbox (Debian 13, private Docker, Playwright OS deps, mise, isolated browser OAuth, and a zero-trust Escalation Contract) so CLI coding agents (Claude Code, Antigravity, Codex) can run unencumbered. Guides users step-by-step through either seamless workstation setup (`sbox install` + `sbox update`) or portable zero-install script export (`sbox export-script`).
license: MIT
compatibility: macOS Apple Silicon (Lima >= 2.3.0, Python 3). Cross-harness Agent Skill (Antigravity, Claude Code, Codex CLI).
---

# Agent Sandbox Bootstrap

Guide the user in plain English—assume they have **zero prior context** about Lima, `sbox`, or how this works. Focus every question and summary on **user outcomes and day-to-day behavior**, not technical internals (anyone who wants to audit exact file paths or shell commands can inspect `scripts/sbox` and `assets/lima-dev.yaml` directly).

Throughout these instructions, `<skill-dir>` means the directory containing this `SKILL.md` file.

## Hard Rules
1. **Never freehand-generate `lima.yaml` or bootstrap scripts.** Always invoke `<skill-dir>/scripts/sbox`.
2. **Never write host scripts, state, or Lima configs inside a project workspace.**
3. **Always summarize the outcomes clearly and get explicit confirmation** before running `sbox install` or `sbox update`.
4. **Harness elevation & long-running steps:** `sbox install` writes to `~/.local/bin`, `~/.local/state`, and shell RC files; `sbox update` requires network access and `limactl` VM control and typically takes **2–4 minutes** on a cold run. Request host/network elevation before running them, run `sbox update` with a long timeout (or in the background), and report progress rather than retrying prematurely.

---

## Step 1 — Brief Orientation & Prerequisite Check
Open with a 2-sentence plain-English explanation:
> This sets up an isolated Linux sandbox on your Mac where your coding agents can run freely—with their own Docker and dev tools, zero access to your host home folder (`~`), SSH keys, or cloud credentials, local network access blocked by default, and live file updates still reflected in your Mac IDE.

Before asking setup questions (unless exporting a script for another Mac), check host prerequisites:
- **Apple Silicon macOS** (`uname -m` must be `arm64`).
- **Lima `>= 2.3.0`** (`limactl --version`). If missing or older, tell the user to run `brew install lima` (or `brew upgrade lima`) and wait.
- **Python 3** (`python3 --version` actually executes without triggering an Xcode CLT popup). If missing, tell the user to run `xcode-select --install` (or `brew install python`) and wait.

---

## Step 2 — Short Guided Setup Interview
Skip any question the user already answered. Keep questions outcome-focused:

1. **How would you like to set this up?**
   - **Set up this Mac (Recommended):** Installs `sbox` and prepares a reusable base sandbox once (~2–4 minutes) so every future project opens in its own isolated sandbox in ~5–10 seconds.
   - **Export a portable script only:** Generates a single standalone script you can inspect and run on another Mac without installing anything here.
2. **Which coding agent(s) do you want to use in the sandbox?** *(Mac setup only)*
   - Choose any combination of **`claude`**, **`codex`**, **`agy`**.
   - Explain: this is set once and remembered automatically—only your chosen agent(s) will be set up, logged in, and offered in your terminal.
3. **Should your normal terminal commands (`claude` / `agy` / `codex`) automatically offer sandbox mode?** *(Mac setup only)*
   - **Yes (Recommended):** Whenever you type `claude` (etc.) inside a project folder, a quick padlock menu asks whether to run sandboxed (just this once or always for that project) or directly on your Mac—no new commands to remember.
   - **No:** Keep your normal terminal commands completely unchanged; launch sandboxes explicitly whenever you want using `sbox claude` (or `sbox`).

---

## Step 3 — Confirm Outcomes & Run Setup Directly

### Path A: Set Up This Mac (`sbox install` + `sbox update`)

1. **Summarize what will happen in plain user terms and ask once to proceed:**
   - Installs the `sbox` command configured for your chosen agent(s) (leaves your installed skills untouched).
   - *(If opted into automatic terminal prompts)* Enables the padlock sandbox menu whenever you run your chosen agent(s) in a project folder (in sensitive paths like `~` or `/`, it asks before ever running on your Mac).
   - Builds your reusable base sandboxes hands-free (~2–4 minutes, one-time): a clean zero-credential base for `--strict` mode, and a working base for everyday `vm-dev` projects so future projects launch in ~5–10 seconds.
   - Inside the VM, each agent’s inner sandbox is relaxed to streamlined defaults (Claude `auto`, Codex `auto_review`, Antigravity `always-proceed`) so agents can work freely without double-sandboxing friction (the Lima VM itself is the primary isolation boundary).
   - Afterward, you’ll run **`sbox login`** once in your terminal to sign each agent in inside the base sandbox—so new `vm-dev` projects skip login (first-run onboarding prompts may still appear on first use; `sbox update` keeps existing sign-ins) (`--strict` mode clones from the separate clean base and stays zero-credential by construction).
   - Reversible anytime with **`sbox uninstall`** (prompts before removing tracked sandbox VMs, exported patches, CLI, and terminal prompts; leaves your installed skill and Lima’s image cache untouched).

2. **After confirmation, run both steps directly from the skill (requesting host/network elevation as needed):**
   Pass `<selected-agents>` as a comma-separated lowercase list with no spaces (e.g. `claude`, `claude,codex`, or `claude,codex,agy`):
   ```bash
   <skill-dir>/scripts/sbox install --agents "<selected-agents>" [--no-shell-hook]
   "$HOME/.local/bin/sbox" update
   ```

3. **Prompt the user for their one-time terminal sign-in & wrap up with a short cheat sheet:**
   - If `--no-shell-hook` was chosen and `~/.local/bin` is not on the user's `$PATH`, note that they can either add `export PATH="$HOME/.local/bin:$PATH"` to their shell profile or invoke `~/.local/bin/sbox` directly (so dotfiles stay untouched and a future Homebrew install won't collide).
   - Tell the user to open a new terminal tab and run **`sbox login`** (or `~/.local/bin/sbox login` if not on `$PATH`) once: it asks which sign-in method to use for each agent (e.g. Claude subscription or Anthropic Console, ChatGPT browser/device code or an OpenAI API key, Google code paste), then runs that agent's own sign-in command inside `sbox-base` (temporarily opening localhost OAuth callback ports during login only); ports are then locked and `sbox-base` re-sealed. Use `--auth <agent>=<mode>` to pick a method without the prompt. Agents already signed in carry over from `sbox update` and are skipped.
   - **Everyday commands:**
     - `claude` / `agy` / `codex` *(if terminal prompt enabled)* or `sbox claude` — Open inside the current project’s isolated sandbox (~5–10s first time, ~1s warm)
     - `sbox --strict [claude]` — Read-only host mount + zero-credential clean base (for untrusted repos)
     - `sbox forward 3000 [8080:8000 ...]` — Preview one or more local dev servers from the sandbox on your Mac browser (`<port>` or `<host>:<guest>`, `Ctrl-C` to close)
     - `sbox --strict export-patch [--out <dir>]` — Export validated per-repo `.patch` files (commits, working-tree edits, and untracked files) into an output directory
     - `sbox list` / `sbox refresh` / `sbox stop` / `sbox destroy` / `sbox forget` / `sbox --version`
     - `sbox login [agent...] [--auth <agent>=<mode>]` — Re-run base sandbox sign-in anytime and sync to existing `vm-dev` sandboxes without wiping them
     - `sbox uninstall` — Clean removal of tracked sandbox VMs, CLI, and terminal prompts (leaves this skill intact)

---

### Path B: Export a Portable Script (`sbox export-script`)

1. Ask only where to save the script (outside the workspace; default `~/.local/state/agent-sandbox/sbox-bootstrap.py`, or `--print-script`) and whether to default to `--strict`.
2. Run:
   ```bash
   <skill-dir>/scripts/sbox export-script [--out "<path>"] [--print-script] [--strict] [--cpus 4] [--memory 8] [--disk 60]
   ```
3. Share the script path and note two key details:
   - It is a self-contained Python 3 bootstrap script that works from any project directory on any Apple Silicon Mac (`./sbox-bootstrap.py` or `python3 ./sbox-bootstrap.py` mounts the current directory, or pass `--workspace <dir>` / `--strict`).
   - It provisions the isolated Debian 13 + Docker + `mise` + Playwright VM and Escalation Contract, without pre-installing specific agent CLIs (install your preferred agent inside the VM, or use `sbox install` + `sbox update` on the target Mac for pre-installed agents).

---

## Troubleshooting & Recovery

| Symptom | Fix |
| :--- | :--- |
| `sbox: command not found` after `--no-shell-hook` | Add `export PATH="$HOME/.local/bin:$PATH"` to your shell profile, or run `~/.local/bin/sbox`. |
| `sbox update` fails halfway or one vendor installer fails | Safe to re-run `sbox update` (builds in temp `sbox-base-new`), or limit agents via `sbox update --agents claude` (etc.). |
| `Base VM 'sbox-base' must be Stopped` | Run `limactl stop sbox-base` (or `limactl stop sbox-base-clean`), then retry. |
| `Base VM is unsealed` or stale-seal warning | Run `sbox update` (or `sbox login` in an interactive terminal if login was interrupted). |
| Non-TTY agent run exits `126` | Run the agent interactively once to save a project preference, use `sbox <agent>`, or run `command <agent>` explicitly. |
| `Both vm-dev and --strict sandboxes exist` | Disambiguate with `sbox --vm-dev <cmd>` or `sbox --strict <cmd>`. |
| Lima version error (`< 2.3.0`) | Run `brew upgrade lima`, then retry. |
| `python3` missing / Xcode CLT popup | Run `xcode-select --install` (or `brew install python`), then retry. |

## References
- Security model, OAuth scope, RW mount & IDE Remote-SSH caveats: `references/threat-model.md`
- VM-injected Escalation Contract (guidance for agents inside the VM): `references/escalation-contract.md`
