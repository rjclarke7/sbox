---
name: agent-sandbox-bootstrap
description: Bootstraps an isolated Apple Silicon macOS Lima VM sandbox (Debian 13, private Docker, Playwright OS deps, mise, isolated browser OAuth, and a zero-trust Escalation Contract) so CLI coding agents (Claude Code, Antigravity, Codex) can run unencumbered. Guides users step-by-step through either seamless workstation setup (`sbox install` + `sbox update`) or portable zero-install script export (`sbox export-script`).
license: MIT
compatibility: macOS Apple Silicon (Lima >= 2.3.0). Cross-harness Agent Skill (Antigravity, Claude Code, Codex CLI).
---

# Agent Sandbox Bootstrap

Guide the user in plain English—assume they have **zero prior context** about Lima, `sbox`, or how this works. Focus every question and summary on **user outcomes and day-to-day behavior**, not technical internals (anyone who wants to audit exact file paths or shell commands can inspect `scripts/sbox` and `assets/lima-dev.yaml` directly).

## Hard Rules
1. **Never freehand-generate `lima.yaml` or bootstrap scripts.** Always invoke `scripts/sbox` (or `scripts/sandbox-bootstrap.sh`) from this skill directory.
2. **Never write host scripts, state, or Lima configs inside a project workspace.**
3. **Always summarize the outcomes clearly and get explicit confirmation** before running `sbox install` or `sbox update`.

---

## Step 1 — Brief Orientation & Prerequisite Check
Open with a 2-sentence plain-English explanation:
> This sets up an isolated Linux sandbox on your Mac where your coding agents can run freely—with their own Docker and dev tools, zero access to your personal files (`~`, SSH keys, cloud credentials, or local network), and live file updates still reflected in your Mac IDE.

Before asking setup questions (unless exporting a script for another Mac), check `limactl --version` (`>= 2.3.0` on Apple Silicon macOS). If missing or outdated, give the user the exact command (`brew install lima` or `brew upgrade lima`) and wait.

---

## Step 2 — Short Guided Setup Interview
Skip any question the user already answered. Keep questions outcome-focused:

1. **How would you like to set this up?**
   - **Set up this Mac (Recommended):** Installs `sbox` and prepares a reusable base sandbox once (~60s) so every future project opens in its own isolated sandbox in ~5 seconds.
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
   - Installs the `sbox` command configured for your chosen agent(s) (does not touch your installed skills).
   - *(If opted into automatic terminal prompts)* Enables the padlock sandbox menu whenever you run your chosen agent(s) in a project folder.
   - Builds your reusable base sandbox hands-free (~60 seconds, one-time) so future projects launch in ~5 seconds.
   - Afterward, you’ll run **`sbox login`** once in your terminal to sign in and click through each agent’s first-run setup wizard once inside the base sandbox—so new projects skip both login and setup wizards (strict mode for untrusted repos always stays zero-credential).
   - Fully reversible anytime with a single **`sbox uninstall`** command (removes all sandbox VMs, CLI, and terminal prompts with zero trace, leaving the skill itself intact).

2. **After confirmation, run both steps directly from the skill (hands-free):**
   ```bash
   <skill-dir>/scripts/sbox install --agents "<selected-agents>" [--no-shell-hook]
   "$HOME/.local/bin/sbox" update
   ```

3. **Prompt the user for their one-time terminal sign-in & wrap up with a short cheat sheet:**
   - Tell the user to open a new terminal tab and run **`sbox login`** once: it launches each chosen agent inside the base sandbox so they can sign in and finish its first-run setup wizard, then exit (`Ctrl-D` or `/exit`) to seal the base sandbox.
   - **Everyday commands:**
     - `claude` / `agy` / `codex` *(if terminal prompt enabled)* or `sbox claude` — Open inside the current project’s isolated sandbox (~5s first time, ~1s warm)
     - `sbox --strict [claude]` — Read-only host mount + zero credentials (for untrusted repos)
     - `sbox forward 3000` — Preview a local dev server from the sandbox on your Mac browser (`Ctrl-C` to close)
     - `sbox list` / `sbox stop` / `sbox destroy` / `sbox export-patch` / `sbox forget`
     - `sbox login` — Re-run base sandbox sign-in & first-run setup anytime
     - `sbox uninstall` — Complete zero-trace removal (all sandbox VMs, CLI, and terminal prompts; leaves the skill intact)

---

### Path B: Export a Portable Script (`sbox export-script`)

1. Ask only where to save the script (outside the workspace; default `~/.local/state/agent-sandbox/sbox-bootstrap.sh`, or `--print-script`) and whether to default to `--strict`.
2. Run:
   ```bash
   <skill-dir>/scripts/sbox export-script [--out "<path>"] [--strict] [--cpus 4] [--memory 8] [--disk 60]
   ```
3. Share the script path and note it works from any project directory on any Apple Silicon Mac (`./sbox-bootstrap.sh` mounts the current directory, or pass `--workspace <dir>` / `--strict`).

---

## References
- Security model, OAuth scope, RW mount & IDE Remote-SSH caveats: `references/threat-model.md`
- VM-injected read-only (`0444`) anti-workaround Escalation Contract: `references/escalation-contract.md`
