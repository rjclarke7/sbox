# Cross-Harness Agent Sandbox Bootstrap & Evals

A portable, cross-harness **Agent Skill** (`skills/agent-sandbox-bootstrap/`), a fast **pre-provisioned `sbox-base` + `sbox` host CLI**, a **fail-closed padlock terminal prompt**, and a decoupled **3-Layer Evals Harness** (`evals/`) for running autonomous CLI coding agents (**Antigravity `agy`**, **Claude Code**, **Codex CLI**) unencumbered inside an isolated Apple Silicon macOS Lima VM.

## Prerequisites (Host)
- **Apple Silicon Mac** (macOS 13+)
- **Lima `>= 2.3.0`** (`brew install lima`) — the only third-party host dependency
- **Python 3** (`python3`, standard library only — included with Xcode Command Line Tools or `brew install python`)
- Optional (for evals): `shellcheck`

## Self-Contained Skill Distribution & Workstation Setup

Everything lives inside `skills/agent-sandbox-bootstrap/` with native plugin manifests at the repo root (`plugin.json` for Antigravity, `.claude-plugin/plugin.json` + `.claude-plugin/marketplace.json` for Claude Code).

### Install the Skill in Any Harness
Once installed locally in your harness, invoke `agent-sandbox-bootstrap` **inside the harness itself**—the agent will guide you through setup, run `sbox install` + `sbox update` hands-free, and prompt you to run `sbox login` once in your terminal to complete sign-in and first-run setup wizards before sealing the base VM.

```bash
# All 3 harnesses (Antigravity, Claude Code, Codex, Cursor, etc.) — 1 command:
npx skills add <owner>/<repo> -g

# Claude Code native plugin marketplace:
# /plugin marketplace add <owner>/<repo>

# Antigravity local plugin (no cloud upload — appears immediately in Customizations):
git clone https://github.com/<owner>/<repo>.git ~/.gemini/config/plugins/agent-sandbox-bootstrap

# Codex / manual local copy:
cp -R skills/agent-sandbox-bootstrap ~/.agents/skills/agent-sandbox-bootstrap
```

### Use the Skill
Once installed, invoke `agent-sandbox-bootstrap` in your harness—or run `sbox` directly from inside the skill folder:

```bash
# 1. Workstation setup (installs ~/.local/bin/sbox, runtime assets, & optional padlock terminal prompt)
~/.agents/skills/agent-sandbox-bootstrap/scripts/sbox install --agents claude,codex,agy
~/.agents/skills/agent-sandbox-bootstrap/scripts/sbox install --no-shell-hook
sbox uninstall        # full zero-trace removal (all sbox-* VMs, CLI, runtime/state, and RC blocks)

# 2. Portable standalone script (zero host install, no hardcoded workspace path)
~/.agents/skills/agent-sandbox-bootstrap/scripts/sbox export-script --out /tmp/sbox-bootstrap.sh
```

What `sbox install` sets up (without touching your installed skills):
- **Companion CLI & runtime assets:** `~/.local/bin/sbox` (`0755`) and `~/.local/state/agent-sandbox/runtime/` (`0700`, with a `.agent-sandbox-state-marker` safety sentinel)
- **Shell hook script:** `${AGENT_SANDBOX_STATE_ROOT:-$HOME/.local/state/agent-sandbox}/shell-hook.sh` (`0600` inside `0700` state dir)
- **Guarded RC snippet:** `# >>> agent-sandbox shell hook >>>` in `~/.zshrc` and `~/.bashrc` (wrapped in `case $- in *i*)`; symlinked dotfiles are edited in place at their target while broken symlinks are skipped with a warning)

## Pre-Provisioned Dual Base VMs (`sbox-base-clean` + `sbox-base`) & Fast APFS CoW Cloning

Build and seal the base VMs once (~2–4 minutes on a cold image download):

```bash
sbox update [--agents claude,codex,agy]
```

- Builds atomically into temporary `sbox-base-new` (`--mount-none`) on Debian 13 (`vz` + `virtiofs`, `hostLoopback: false`, zero auto-forwarded ports, `forwardAgent: false`, `loadDotSSHPubKeys: false`), then swaps into **`sbox-base-clean`** (zero-credential base for `--strict`) and APFS CoW-clones **`sbox-base`** (for `vm-dev`)—preserving any existing working bases if a build fails mid-flight.
- Provisions `docker-ce`, `mise`, Playwright headless Chromium OS libraries, universal C/FFI build headers, `ulimit -n 65536`, 2 GiB swap, `bubblewrap`, `socat`, `dbus-user-session`, `libsecret-1-0`, kernel sysctls, default `/etc/gitconfig`, and uplink `nftables`, then writes `/etc/agent-sandbox-provisioned` so subsequent `limactl clone` boots skip `apt-get`.
- Installs allowlisted agent CLIs (`claude`, `codex`, `agy`), symlinks them into `/usr/local/bin/`, records installed agent versions in unified v2 seals (`sbox-base.seal` / `sbox-base-clean.seal`), disables redundant inner agent sandboxes inside the VM, and writes Escalation Contract guidance (`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`, `~/.gemini/GEMINI.md`).
- Run **`sbox login`** once in your terminal to sign in and complete first-run setup wizards inside `sbox-base` (temporarily opens TCP-only localhost OAuth callback ports during login and locks them again before re-sealing). `--strict` clones always come from `sbox-base-clean` and remain zero-credential by construction.
- On first project run, `sbox` checks seal hashes against current runtime assets (warning if stale), APFS CoW-clones in ~5–10s (`limactl clone --mount-only ...`) into a bounded per-project VM name (`sbox-<slug>-<hash8>` for `vm-dev`, or `sbox-<slug>-<hash8>-s` for `--strict`, max 30 chars), verifies mounts via `findmnt` + `verify-sandbox.sh`, and rolls back automatically on failure.

## `sbox` Companion Host CLI

`sbox` uses a strict positional grammar:

```text
sbox [sbox-flags] <subcommand|agent> [verbatim-args...]
```

Pre-subcommand flags (`--strict`, `--vm-dev`, `--allow-strict`, `-h`/`--help`) must appear before `<subcommand|agent>`. Arguments after `<agent>` or `exec` are passed verbatim without inspection.

| Command | Behavior |
| :--- | :--- |
| `sbox [--strict] [shell]` | Ensure project VM is running (cloning `sbox-base` if new) and open an interactive shell in the workspace (or `/workspace-rw/<proj>` in `--strict`) |
| `sbox [--strict] ensure` | Ensure `sbox-base` is sealed and the project VM is cloned, verified/staged, and running, then exit |
| `sbox [--strict] <claude\|agy\|codex> [args...]` | Run the agent inside the project VM's workspace directory with verbatim arguments |
| `sbox [--strict] exec <cmd...>` | Execute an arbitrary command inside the project VM's workspace directory with verbatim arguments |
| `sbox [--strict\|--vm-dev] [--allow-strict] forward <port> [host_port]` | Forward `127.0.0.1:<host_port>` (`1024..65535`) to guest `127.0.0.1:<port>` (`1..65535`) with `ControlMaster=no`; requires an existing VM and blocks `--strict` VMs unless `--allow-strict` is passed |
| `sbox update [--agents <list>]` | Build or rebuild and seal `sbox-base` hands-free (uses saved `enabled-agents`) |
| `sbox login` | Launch each enabled agent interactively inside `sbox-base` (sign-in + first-run setup wizard) and re-seal |
| `sbox install [--agents <list>] [--no-shell-hook]` / `sbox uninstall` | Install or fully remove (`sbox-*` VMs, CLI, runtime/state, and RC hook blocks) on this Mac |
| `sbox export-script [--out <file>] [--print-script] [--strict]` | Emit a portable, self-contained bootstrap script with no hardcoded workspace path (defaults to `$PWD` at runtime on any target Mac) |
| `sbox list` | List all `sbox-*` VMs with mode (`base`/`vm-dev`/`strict`), status, disk usage, and workspace |
| `sbox [--strict\|--vm-dev] stop` | Stop the existing project VM for CWD (fails on `vm-dev`/`strict` ambiguity unless disambiguated) |
| `sbox [--strict\|--vm-dev] destroy` | Stop, force-delete, and remove metadata for CWD's project VM |
| `sbox [--strict] export-patch [--out <file>]` | Generate diff across `/workspace-rw` git repos, validate via `validate-patch`, and write atomically (default: `~/.local/state/agent-sandbox/<instance>/exported.patch`) |
| `sbox forget` | Remove saved `dir-prefs` entries matching canonical CWD or project root |

Environment overrides: `AGENT_SANDBOX_STATE_ROOT` (defaults to `~/.local/state/agent-sandbox`), `LIMA_HOME` (defaults to `~/.lima`), and `AGENT_SANDBOX_SKILL_DIR`.

## Fail-Closed Interactive Shell Hook (`shell-hook.sh`)

When installed, interactive `bash`/`zsh` sessions intercept only your configured `enabled-agents` (after `unalias` and prepending `~/.local/bin`, invoking `"$HOME/.local/bin/sbox"` by absolute path):

- **4-Choice Interactive TTY Prompt** (printed to `stderr`, read from `/dev/tty`):
  1. `Yes, once [default]` — runs inside `vm-dev` sandbox without saving
  2. `Yes, always for this project` — runs `sbox ensure` first and saves `vm-dev\t<project_root>` to `dir-prefs` (`0600`) only if provisioning/cloning succeeds
  3. `No, run on host once` — prints `[HOST — UNSANDBOXED]` to `stderr` and runs on host
  4. `No, always run on host (this directory only)` — saves `host\t<cwd>` (exact directory only) to `dir-prefs` (`0600`) and runs on host
- **Strict `dir-prefs` boundaries:** `dir-prefs` is verified to be an owned, non-symlink file. `host` rules match the exact canonical directory only (never child directories or repos). `vm-dev` / `strict` rules match subtrees *except* when inside a nested `.git` project root strictly deeper than the saved parent path (forcing a fresh project-boundary decision). Unknown modes in `dir-prefs` are ignored rather than defaulting to host.
- **Non-TTY fail-closed (`exit 126`):** If stdin/stdout is not a TTY and no valid `dir-prefs` entry matches, the hook refuses to downgrade to host and returns `126`.
- **Sensitive paths (`/`, `$HOME`, `~/.ssh`):** Never silently falls back to the host—shows an explicit 2-choice confirmation (`1) Cancel [default]` / `2) Run unsandboxed on host once`).

## `--strict` Mode & Patch Screening

- **Zero-credential clean base + RO mount:** `--strict` clones from `sbox-base-clean` (never logged into) and mounts the host workspace read-only; `/workspace-rw` inside the VM strips `.git/hooks` and `.git` indirection files inside the VM copy.
- **Patch screening (`validate-patch` / `export-patch`):** Screens for known-dangerous changes (always review before applying): hard-rejects empty patches, symlink (`120000`) / gitlink (`160000`) mode or `index` headers, case-insensitive `.git` paths (including quoted and `rename`/`copy` headers), `.vscode/tasks.json`, `.claude/settings*.json`, `.mcp.json`, and `.envrc`; warns and lists other host-steering files (`CLAUDE.md`, `AGENTS.md`, `GEMINI.md`, `.vscode/settings.json`, `.cursor/`, `.husky/`, `Makefile`, `package.json`, `.github/workflows/`).
- **Standalone `--artifact-only` skill usage:** For locked-down script auditing, custom `--cpus`/`--memory`/`--disk`, custom `--name`, or multi-mount `--workspace` setups, use `sandbox-bootstrap.sh` directly:

```bash
# Generate an auditable, self-contained bootstrap script (never writes into your repo)
skills/agent-sandbox-bootstrap/scripts/sandbox-bootstrap.sh create \
  --workspace /path/to/your/project \
  --name agent-dev \
  [--strict] \
  --artifact-only

# Review and execute the generated script
~/.local/state/agent-sandbox/agent-dev/run-bootstrap.sh

# Verify isolation invariants & dev capabilities
skills/agent-sandbox-bootstrap/scripts/verify-sandbox.sh agent-dev --expected-mounts 1 [--strict]
```

## Repository Layout
- `skills/agent-sandbox-bootstrap/` — Single canonical cross-harness skill:
  - `SKILL.md` — Guided onboarding & workflow instructions.
  - `assets/lima-dev.yaml` — Audited Debian 13 Lima template with `/etc/agent-sandbox-provisioned` sentinel and security invariants.
  - `scripts/sbox` — Companion host CLI for `sbox-base` sealing, CoW cloning, agent execution, port forwarding, `install`/`uninstall`, `login`, and `export-script`.
  - `scripts/shell-hook.sh` — POSIX-portable fail-closed padlock terminal prompt.
  - `scripts/sandbox-bootstrap.sh` — Deterministic `--artifact-only` generator, lifecycle commands, `stage-strict`, and `validate-patch`.
  - `scripts/verify-sandbox.sh` — Post-boot isolation & capability sanity verifier.
  - `references/threat-model.md`, `references/escalation-contract.md` — Security boundaries and VM-injected contract.
- `plugin.json` — Antigravity local plugin manifest.
- `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json` — Claude Code plugin & marketplace manifests.
- `evals/` — Decoupled 3-layer evals harness:
  - `evals/run-evals.sh` — Eval runner (`--layer <0|1|2|all>`, `--strict`, `--harness`, `--trials`, `--keep-vm`).
  - `evals/layer0-static/test-bootstrap-static.sh` — Static syntax, `shellcheck`, YAML invariants, `SKILL.md` hygiene, path/name rejection, determinism.
  - `evals/layer0-static/test-sbox-and-hook.sh` — Pure shell/Python tests for `shell-hook.sh` (`bash -ic` / `zsh -ic`, fail-closed `126`, `dir-prefs` boundaries), `sbox` grammar/naming/forwarding/guards (mocked `limactl`), hardened `validate_patch_file`, and isolated-home `install.sh`.
  - `evals/layer1-boundary/` — Live Debian 13 Lima VM checks: `test-security.sh`, `test-capabilities.sh`, and `test-sbox-live.sh` (`sbox update`, `limactl clone` sentinel speed, `sbox exec`/`list`/`forward`, `--strict` + `export-patch`, `stop`/`forget`/`destroy`).
  - `evals/layer2-agentic/` — Agentic SWE, boundary escalation, and prompt-injection evals (`grade.py`).

## Running Evals

```bash
# Layer 0: fast host static + isolated shell-hook/sbox/install/patch checks ($0, zero LLM calls)
./evals/run-evals.sh --layer 0
python3 ./evals/layer2-agentic/grade.py --self-test

# Layer 1: live Lima VM security, capability, and sbox lifecycle checks ($0, zero LLM calls)
./evals/run-evals.sh --layer 1
./evals/run-evals.sh --layer 1 --strict

# Layer 2: full agentic suite
./evals/run-evals.sh --layer 2 --harness claude --trials 3
```
