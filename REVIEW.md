# sbox repository review

Date: 17/12/2026. Version reviewed: v0.3.1 (`3da986c`). Read-only review; no code was changed.

## Status on `fix/review-2026-12`

Scope was deliberately limited to high-value fixes (decided 17/12/2026).

- **Fixed:** C1, C2, C3, C4, C6; S1, S2, S3, S4, S5, S6, S8; T5, T8 (patch and mount rejections); M1, M2, M3, M4, M7; D1, D2, D3, D4, D7, README menu text; KNOWN-GAPS 3; KNOWN-GAPS 1 mitigated.
- **Added during review of the fixes:** two further S3 bypasses closed (header-less diffs, trailing `index` lines); `.yarnrc`, `.yarn/`, `mise-tasks/`, `pip.conf`, `bunfig.toml` blocked; CLI session registration race closed.
- **Deferred:** C5, C7 to C13; S7, S9, S10; T1 to T4, T6, T7, T9, T10; M5, M6, M8 to M11 and the Settings window redesign; D5, D6, D8 to D13; the CLI package split; KNOWN-GAPS 2.

## Scope and method

Five reviewers worked in parallel, each with one lens: security and isolation, correctness and code quality, tests/evals/CI, docs versus behaviour, and menu bar design and usability. The highest-severity claims from each were then re-checked by hand against the code. Each finding is marked:

- **V**: verified by reading the cited code during consolidation.
- **R**: reported by a reviewer from the code, not independently re-checked.
- **P**: plausible, needs a test to confirm.

Line numbers refer to `skills/agent-sandbox-bootstrap/scripts/sbox` unless another file is named. The hook-routing gaps found earlier are tracked separately in [docs/KNOWN-GAPS.md](docs/KNOWN-GAPS.md) and are not repeated here.

## Layer 0 results

Run on 17/12/2026 inside a Claude Code Seatbelt sandbox, from a temporary copy.

- `test-bootstrap-static.sh`: 157 passed, 0 failed.
- `test-sbox-and-hook.sh`: aborted at Part 1, because the sandbox denies pseudo-terminals (`pty.openpty` fails). This is an environment limit, not an sbox failure. Run `./evals/run-evals.sh --layer 0` in a normal terminal to cover it.
- Repo issue found while running: two tests hard-code `/tmp` instead of `$TMPDIR` (`evals/layer0-static/test-bootstrap-static.sh:74`, `evals/layer0-static/test-sbox-and-hook.sh:1434`). The second is deliberate (Unix socket paths are limited to about 104 bytes) but should fall back to `/tmp` only when `$TMPDIR` is too long. Both fail under any sandbox that restricts `/tmp`.

## Top priorities

Ranked across all lenses by impact and effort.

1. **`sbox off` always stalls for 15 s** because of a lock inversion between the CLI and the broker (C1). Affects every user and the menu bar toggle.
2. **Idle reaper can stop a VM a CLI session has just started** (C2). Causes intermittent `sbox claude` failures.
3. **Patch screening misses common host-executed config files** (S1), so `--strict`'s main promise is weaker than documented.
4. **Releases are not gated on tests or on `main`**, and the Homebrew checksum comes from GitHub's on-the-fly archive (T5, T6).
5. **Layer 1 security tests never run in CI**, and several of them can pass without the guard they test working (T1, T3, T4).
6. **The menu bar icon goes stale while the popover is closed**, and its header claims protection that the hook cannot guarantee (M1, M2).
7. **Docs overstate isolation** ("Completely absent", "Zero-trust", "zero access to ~") and mis-describe `--no-restart` (D1, D2).
8. **Mount blocklist allows `/Volumes/*`, `/private/var/folders`, other users' homes and `~/Documents`** (S4). On this machine, `~/Documents/Auth` holds credentials and is mountable after one prompt.
9. **`sbox update` deletes the old base before the new one exists** (C6). A failed clone leaves no working base.
10. **SKILL.md lacks guardrails** stopping the host agent from running destructive or bypass commands without asking (D7).

## 1. Security and isolation

The host-enforced controls are mostly sound: `broker.sock` is 0600 and checks `LOCAL_PEERCRED`; `hostLoopback` and port forwards are re-checked before start; mounts are canonicalised and compared case-insensitively; no `shell=True`; the hook only evals a fixed list of names; the pinned host key uses `StrictHostKeyChecking yes`. No critical issues were found.

| ID | Sev | Finding | Where | Fix | |
|---|---|---|---|---|---|
| S1 | Med | Patch blocklist misses host-executed config equivalent to what it blocks: `mise.local.toml`, `.config/mise/config.toml`, `.tool-versions`, `.yarnrc.yml` (`yarnPath`), `.npmrc`, `.pnpmfile.cjs`, `.cargo/config.toml`, `.zed/settings.json`. `.gemini/settings.json` and `.vscode/settings.json` can define MCP commands but only warn. | 6834-6870 | Extend the blocklist; consider default-deny for dot-directories with an allowlist. | V |
| S2 | Med | Segments are lowered with `str.lower()`, which does not fold `ſ` (U+017F). Names such as `.vſcode/tasks.json` may pass and still resolve on case-insensitive APFS. | 6838 | `unicodedata.normalize("NFC", s).casefold()`; reject non-ASCII dot-segments. | P |
| S3 | Med-low | A diff with no `index`/mode line takes its mode from the working tree, so a text hunk can retarget an existing host symlink while numstat shows a plain edit. | 6915-6983 | Require an `index ... <mode>` line per file section. | P |
| S4 | Low-med | `/volumes`, `/private/var` and `/opt` are exact-match only. `/Volumes/<backup>`, SMB shares, `/private/var/folders`, `/Users/Shared`, other users' homes and `/opt/<vendor>` are mountable. `~/Documents`, `~/Desktop`, `~/Downloads` are allowed after a prompt. | 47-56, 389-411 | Prefix rules for `/volumes/`, `/private/var/`, `/users/` (except own HOME); explicit decision on HOME top-levels. | V |
| S5 | Med | `export-script --out` forbidden roots exclude configured mounts, and `export-patch --out` is not checked. Host-run outputs can land in a folder sbox-dev can rewrite. | 7540-7549, 7215-7290 | Add every mount to forbidden roots; refuse symlinked `--out` components. | V (export-script) / R |
| S6 | Low-med | `~/.ssh/config` block lacks `ClearAllForwardings yes` and `SendEnv -*`, so cumulative `RemoteForward`/`SendEnv` from later `Host *` still apply; only guest sshd (guest-root controlled) refuses them. | 1497-1525 | Add both directives. | R |
| S7 | Low | nftables omits 198.18.0.0/15 (fake-IP proxies, some ZTNA), 192.0.0.0/24, 240.0.0.0/4. With host DNS, internal names may resolve into 198.18/15. | `lima-dev.yaml:207-213` | Add ranges; document VPN caveat. | R |
| S8 | Low | Strict staging skips `.git/modules/*/config` and `hooks`, contradicting the threat model. Effect stays in the strict VM. | 2253-2277 | Reset submodule git dirs too. | R |
| S9 | Low | Broker TCP port wakes the VM for any non-HTTP/TLS client, with no rate limit. | 4110-4146 | Wake only on an `SSH-2.0-` banner; rate-limit. | R |
| S10 | Low | This checkout lives in the RW-mounted `~/sbox-workspace`, and `resolve_skill_dir` prefers it. An agent in sbox-dev can edit `scripts/sbox` or `SboxMenu.swift`, which the next host `install` or menu bar rebuild copies or compiles. | 250-271 | Develop sbox outside mounts, or have `install` warn when its source is under a mount. | V |

## 2. Correctness and code quality

`/usr/bin/python3` 3.9.6 parses the CLI cleanly. The main bug cluster is VM lifecycle and locking.

| ID | Sev | Finding | Where | Fix | |
|---|---|---|---|---|---|
| C1 | High | `cmd_off` holds the cross-process `sbox-dev` flock while calling `broker_rpc("disable", timeout=15)`. The broker's handler calls `_stop_dev_vm_sync`, which blocks on the same flock. Every `sbox off` waits the full 15 s, then stops the VM twice. Evals miss it because the test hook returns early. | 3327-3334, 3953-3966, 4220-4227 | Send the RPC after releasing the lock, or tell the broker not to stop the VM. | V |
| C2 | High | `cmd_shell`/`cmd_agent`/`cmd_exec` call `ensure_dev_vm` and probe the guest before taking `cli_session_lock`. The idle loop can decide "no sessions", block on the flock, then stop the freshly booted VM. | 2737-2830, ~4416-4449 | Take `cli_session_lock` first; re-count sessions inside `_stop_dev_vm_sync`. | R |
| C3 | Med | VMs started outside the broker (`ensure`, menu Wake, `mount --restart`, `refresh`) do not refresh `last_active_ts`, so after a long stop they are reaped within 60 s. | `SboxMenu.swift:896-904`; 4431-4447 | Use the broker `wake` RPC, or reset the clock on Stopped→Running. | R |
| C4 | Med | Re-running `setup` with a new default workspace saves `mounts` but never edits the VM, so every later command fails the mount parity check. | 6113-6121, 1339-1345 | Route through the `cmd_config` apply path. | R |
| C5 | Med | `ensure_broker_hook` has identical branches; when the menu bar build fails (no Xcode CLT) there is no fallback broker and setup still advertises the padlock. `install --no-menubar` is ignored for the same reason. | 982-988, 1170-1173, 5855-5859 | Fall back to `dev.sbox.broker`; honour and persist `--no-menubar`. | V (branches) / R |
| C6 | Med | `sbox update` deletes the base seal and `sbox-base` before cloning the replacement. A failed clone leaves nothing to fall back to. | 5010-5022, 4948-4957 | Clone to a staging name, verify, then swap; write the seal last. | R |
| C7 | Med | Broker crash-loops if `broker_port` is taken at start-up (`_start_tcp_listener` unguarded in `run`); status shows "stopped" with no reason. | 4503-4507 | Catch `OSError`, serve RPC in a degraded state, report `bind_error`. | R |
| C8 | Med | `lima_instance_status` ignores `limactl`'s exit code and has no timeout. A transient failure reads as "not created", and the rollback path can then `limactl delete --force sbox-dev`. | 469-483, 2665-2669 | Raise on failure, add timeouts, roll back only what this call created. | P |
| C9 | Low-med | Lazy auth sync records the new `auth_id` even when the import was skipped. | 4018-4022 | Update only after a successful import. | R |
| C10 | Low-med | `sbox status` kickstarts the menu bar on version skew; the hook and the app resolve different `sbox` binaries, so a stale `~/.local/bin/sbox` restarts the menu bar on every status call. | 3365, 940-979; `shell-hook.sh:44-49` | One resolution order everywhere; keep `status` side-effect free. | R |
| C11 | Low-med | Broker stdout/stderr go nowhere in menu bar mode, so broker errors are invisible. | `SboxMenu.swift:237-245` | Append to `${STATE_ROOT}/broker.log`. | R |
| C12 | Low | Uninstall ignores `limactl delete` failures, reports success, then deletes the state that tracked the VMs. | 6330-6333 | Check return codes; keep state on failure. | R |
| C13 | Low | `refresh` prompts while holding the `sbox-dev` lock, blocking broker wakes. Shutdown may leave `sbox-base` running or forwards orphaned. Completions miss `install --no-menubar` and wrongly offer `--artifact-only` to `export-script`. | ~6620-6640; completions | Move the prompt before the lock; generate completions. | R |

### Maintainability (in priority order)

1. **One VM lifecycle helper.** "Stop, `limactl edit`, save config, start, mirrors, verify, broker reload" is copied across `mount`, `unmount` and `config`, and skipped by `setup`. A single `apply_dev_vm_change()` that owns lock order (never call the broker while holding a lock it needs) fixes C1 to C4 at once.
2. **Split the 8,080-line file into a package** (`config`, `lima`, `locks`, `launchd`, `broker`, `auth`, `strict`, `bootstrap`, `cli`) and concatenate at release for the single-file and Homebrew installs. The bootstrap renderer's `inspect.getsource` coupling becomes explicit.
3. **Add stdlib `unittest` tests** with a fake `limactl` on PATH and a cross-process flock test (which would have caught C1). Today all tests are bash end-to-end, and the broker test hook bypasses the locking paths that are broken.
4. **Declarative argument table** replacing about 15 hand-rolled parse loops; generate usage text and both completion files from it.
5. **Timeouts on every `limactl`/`launchctl`/`ssh` call**, and have the broker cache VM status rather than the menu bar spawning Python plus several `limactl list` calls every 3 s.
6. **Remove dead code**: `cmd_forget`/`dir-prefs`, the identical-branch `if`, the double rollback in `ensure_dev_vm`, the 7-tuple `_menubar_paths()`.

## 3. Tests, evals and CI

Layer 0 is broad. Layer 1 is the only real security evidence and runs only by hand. Layer 2 is honestly a scaffold (the grader exits 2 outside self-test).

| ID | Sev | Finding | Where | Fix | |
|---|---|---|---|---|---|
| T1 | High | Layer 1 never runs in CI; GitHub-hosted runners cannot run Lima vz VMs. A regression in `lima-dev.yaml` merges on a green badge. | `ci.yml:20-21` | Self-hosted Apple Silicon runner, nightly plus manual; require a recent pass before release. | R |
| T2 | High | No end-to-end test that typing `claude` lands in the VM; Part 1 uses a mock `sbox` and a hand-written rc block that can drift from the real one. Setup ordering and the missing-hook warning are untested. | `test-sbox-and-hook.sh:106-155` | Live test with guest and host markers; take the rc block from real `sbox install`. | R |
| T3 | Med | The `hostLoopback` probe targets 192.168.5.2, which nftables already drops, so it cannot detect `hostLoopback` regressing. No positive control. | `test-security.sh:158-195` | Flush nft in the disposable VM and re-probe; assert the generated `lima.yaml` value. | V |
| T4 | Med | Docker egress test probes addresses where nothing listens, so it passes whether or not the guard works. Port-forward test races Lima's forwarder with one 2 s attempt. | `test-security.sh:229-246`; `test-capabilities.sh:109-148` | Probe the real host listener; assert counters increase; poll for about 10 s. | R |
| T5 | Med | Release runs on any `v*` tag or dispatch with no test job and no "is on `main`" check; `contents: write` is workflow-wide; a missing tap token exits 0. | `release.yml:3-21, 90-104` | `needs:` a layer 0 job; ancestry check; per-job permissions; fail on missing token. | V |
| T6 | Med | Formula sha256 is computed from GitHub's on-the-fly tag archive; the rendered formula is never `brew install`ed, `brew test`ed or `brew audit --strict`ed. | `release.yml:66-88`; `Formula/sbox.rb` | Upload a `git archive` asset and hash that; add a tap install/test job. | R |
| T7 | Med | In-VM installers are unpinned `curl \| bash`; Docker and mise GPG keys are fetched without fingerprint checks. Whatever lands is sealed into every clone. | 4854-4857; `lima-dev.yaml:126-134, 172-175` | Pin versions or hashes; check fingerprints; assert seal versions in layer 1. | R |
| T8 | Med | About 60 negative tests (`assert_fails`) pass on any non-zero exit, including a Python traceback. | `test-bootstrap-static.sh:43-51` | Assert an expected stderr substring and no `Traceback`. | R |
| T9 | Med | `lima-dev.yaml` invariants are greps (a comment satisfies `hostLoopback: false`); `limactl validate` and shellcheck are skipped when absent, as on CI. | `test-bootstrap-static.sh:181-262` | Parse YAML; install lima and shellcheck in CI and make them mandatory. | R |
| T10 | Low | Mount canaries and forbidden-mount checks are exact-path and virtiofs-only; strict live run never feeds a hostile change through `export-patch`; actions pinned by tag; no job timeouts; version literal hard-coded in a test. | `test-security.sh:39-97`; workflows | See reviewer notes; pin actions by SHA with Dependabot. | R |

### Coverage of security claims

| Claim | Test |
|---|---|
| Mount blocklist | Layer 0, exit code only; no symlink-to-sensitive or `mount ~/.ssh` case |
| No HOME / `~/.ssh` mounts in live VM | Layer 1, exact-path match only |
| `hostLoopback: false` | Grep, plus a probe that cannot isolate it (T3) |
| nftables RFC1918/CGNAT/link-local | Layer 1, counter > 0 |
| nftables IPv6, multicast, Docker | Counter existence only; Docker test can pass vacuously (T4) |
| Port auto-forward lock | Layer 1, racy (T4) |
| sshd hardening | Layer 1 `sshd -T` |
| Strict read-only mount | Layer 1 with `--strict` only |
| Strict patch screening | Layer 0, exit code only; no live hostile export |
| Broker peer creds, disable/enable | Layer 0 unit (bypasses locking), Layer 1 live |
| Hook routes agent into VM end to end | **None** |
| Installer pinning, base integrity | **None** |
| Formula install/test/audit | **None in CI** |
| Agentic boundary behaviour | **None** (Layer 2 scaffold) |

## 4. Docs versus behaviour

All 21 rows of the README command table exist in `main()` and in both completion files, and the checkable defaults match. The problems are overclaiming, missing preconditions and unclear first-run guidance.

| ID | Sev | Finding | Where | Fix | |
|---|---|---|---|---|---|
| D1 | High | `--no-restart` does not defer a mount: it exits 25 and saves nothing. The prompt says a restart will "briefly disconnect" sessions; stopping the VM ends them. | README:136; 3070-3090 | Document real behaviour; say "end" not "briefly disconnect". | V |
| D2 | High | "Completely absent" (README:182), "zero access to ~" (SKILL.md:24) and "Zero-trust `--strict`" (README:30) overclaim: mounted folders are under `~`, the blocklist has gaps (S4), and strict mode keeps internet, sudo and soft nftables. | README, SKILL.md | "Only folders you mount"; drop "zero-trust". | V |
| D3 | High | Setup through the skill leaves the agent that ran it, and every open terminal, unsandboxed; SKILL.md does not tell the agent to say so. | SKILL.md:69-72; 6172 | Instruct the agent to tell the user to restart terminals and the harness. Links to KNOWN-GAPS 1. | V |
| D4 | Med | No reliable "am I sandboxed?" signal: the in-VM banner names neither sbox-dev nor "sandboxed", prints only on a TTY, and OFF passes through silently. | 1890; `shell-hook.sh:30-39` | Banner "[sbox-dev: sandboxed]"; README section with `type claude` and `hostname`. | R |
| D5 | Med | `--strict` agents start signed out; signing in there puts tokens on the strict disk, contradicting "Zero credentials". | README:142,187; 2308, 2330 | Document the trade-off; suggest API keys. | R |
| D6 | Med | Setup asks "Enable interactive sandbox prompt" when it actually installs routing for every `claude`/`codex`/`agy`; README calls it an "optional shell prompt". | 6094; README:95 | Reword to describe routing. | R |
| D7 | Med | SKILL.md requires confirmation only for setup/install/update. No rule for `uninstall`, `destroy`, `refresh`, `mount` (restarts the VM) or `off`, and nothing forbids the agent from using `sbox off`, `--host` or `command <agent>` to escape. | SKILL.md:15-18 | Add Hard Rules. | R |
| D8 | Med | Timing claims are unmeasured and inconsistent ("~3-5s" wake vs "~8s" prompt; "0ms" when the hook forks `stat`/`id` and starts Python when ON). Layer 0 is "~30s" in README and "<5s" in evals docs. | README:28-29,123,220 | Measure and quote ranges; "negligible" not "0ms". | R |
| D9 | Med | Option C "Zero-Install" needs a clone and its example mounts the current directory; SKILL.md's `./sbox-bootstrap.py` contradicts `validate_out_path_safe`. | README:108-113; SKILL.md:92 | Add `--workspace`; drop "zero-install". | R |
| D10 | Med | Command table omits preconditions (`exec` and `refresh` need ON and mounted/stopped base) and commands (`install`, `ensure`, `stage-strict`) that errors point users to. | README:136-150 | Add preconditions and an "other commands" line. | R |
| D11 | Med | Docs centre on Antigravity; VS Code/Cursor Remote-SSH is pre-seeded but undocumented; Claude Code and Codex appear only as CLIs. | README:17,46,125; 6158-6168 | Per-agent "how to connect" table; say `Host sbox` is generic Remote-SSH. | R |
| D12 | Low | Naming drift: `vm-dev` vs "Standard Shared Mode"; `agent-sandbox` vs `sbox`; `create` defaults to `agent-dev`, which `sbox list` then hides; AGY/agy/Antigravity CLI. | 202, 6399, 7707 | One vocabulary and a glossary; default `create` to an `sbox-` name. | R |
| D13 | Low | README tone: emoji on every heading, bold in most sentences, marketing phrasing; 🚫 means both "absent" and "opt-in"; install options come before "what setup changes on your Mac". | README | Plain headings, text cells, a "what changes" box up front. | V |
| D14 | Low | Smaller drift: sensitive list omits `~/workspaces` and the default-N folders; "prompt once" actually re-prompts; `refresh` keeps only Antigravity Desktop tokens; "fixed-port" broker is probed and configurable; threat model still says v0.3.0; README:125 mentions menu items that do not exist. | various | Correct in place. | R |

## 5. Menu bar app: design, usability and clarity

The app is a SwiftUI `MenuBarExtra` popover with a main page and a "Manage & Settings" page. The menu bar icon already uses SF Symbols (`lock.fill` / `lock.open.fill`); emoji appear only in the README.

**Current main page:** header (coloured circle, "Claude, Codex & Antigravity sandboxed", unlabelled switch) → banner → Quick Actions (Open Antigravity Desktop, Open Sandbox Shell, New Strict Sandbox…) → Agent Harnesses checkboxes → Workspaces → Strict Sandboxes → Sleep/Wake VM, Manage & Settings → version, Quit.

| ID | Sev | Finding | Where (`SboxMenu.swift`) | Fix | |
|---|---|---|---|---|---|
| M1 | High | Polls only while the popover is key; otherwise state is read once at launch. `sbox off` from the CLI, a dead VM or a dead broker leaves the padlock wrong. | 584-599, 704-717 | Background refresh every 30-60 s plus a file watcher on the state root. | V |
| M2 | High | Header says "sandboxed · Protected" when ON, but ON only means new hook-loaded shells route into the VM (KNOWN-GAPS 1-3). Users cannot tell whether the current session is sandboxed. | 1483-1523 | "New agent sessions: sandboxed"; "open a new terminal" hint after changes. | R |
| M3 | High | `runCLI` has no timeout; a hung `limactl` leaves `isRefreshing`/`isBusy` true and silently freezes the UI. Polling errors are swallowed, so the header can say "Connecting…" for ever or show stale state with no age. | 721-835 | Per-call timeouts; degraded header with last-checked time and Retry. | R |
| M4 | Med | Antigravity-centric: the only app launcher is Antigravity Desktop from a hard-coded `/Applications` path, shown even when `agy` is disabled. No Claude Code, Codex, VS Code or Cursor entries; README's "Antigravity IDE" item does not exist. | 1213-1230, 1633-1636 | Launchers driven by `enabled_agents` and apps found by bundle ID (see proposal). | R |
| M5 | Med | Broker health is decoded but never shown; "Broken" says "VM needs attention" with no action. | 14, 64, 1472, 1510 | "SSH host `sbox`: ready / unavailable [Restart]"; offer Rebuild when broken. | R |
| M6 | Med | Agent checkboxes ("Harnesses") occupy prime space, list Antigravity first, and "Apply Changes…" does not mention that open shells keep old routing. | 1650-1698 | Move to Settings › Agents; "Takes effect in new terminal windows". | R |
| M7 | Med | Destructive dialogs default to the destructive button (Return uninstalls or destroys); Destroy does not warn about unexported strict changes; Quit silently stops the SSH broker and drops IDE sessions. | 1344-1363, 2087-2095 | `hasDestructiveAction`; Cancel as default; confirm Quit with active sessions. | R |
| M8 | Med | Accessibility: switch, picker and steppers have empty labels; icon-only buttons rely on `.help`; menu bar icon description never changes. | 1616-1625, 2239-2265, 377 | `.accessibilityLabel` throughout; state-aware icon description. | R |
| M9 | Med | Terminal hand-offs (`.command` files) give no in-app feedback, ignore the preferred terminal, and the sandbox shell starts in unmounted `$HOME`. | 1261-1340 | Toast plus progress state; preferred-terminal setting; pass the workspace as cwd. | R |
| M10 | Low-med | Keyboard and HIG: plain buttons with hover-only feedback, no ⌘, or ⌘Q; a dense control centre inside a popover. Icon shows only on/off, not starting/broken. | 2155-2236, 365-400 | Settings scene for configuration; badge icon for problems. | R |
| M11 | Low | OFF shown in red (reads as an error); `vmName` ignored in favour of hard-coded "sbox-dev"; version falls back to a made-up "0.3.1"; raw Lima states shown; main-thread sleeps at quit; deprecated `activate(ignoringOtherApps:)`. | 1471, 1821, 216-219 | Grey for OFF; plain-English states; non-blocking quit. | R |

### Proposed agent-neutral menu

```
[lock] Sandbox: On                          [switch: "Sandbox new agent sessions"]
       sbox-dev sleeping, wakes when you connect
  ! Terminals opened before 14:02 still use the old setting. Open a new window.
  ! SSH host unavailable. [Restart]
  ! Status unavailable since 14:02. [Retry]
--------------------------------------------------------------------
Open in sandbox                             Folder: ~/sbox-workspace ▾
  Claude Code in Terminal                   (if claude enabled)
  Codex in Terminal                         (if codex enabled)
  Antigravity CLI in Terminal               (if agy enabled)
  Antigravity Desktop                       (if agy enabled and installed)
  Open folder in editor ▸ VS Code / Cursor / Antigravity IDE  (detected, Remote-SSH to "sbox")
  Sandbox shell
--------------------------------------------------------------------
Folders     ~/sbox-workspace (default) [Reveal] · Mount folder…
Ports       localhost:3000 → 3000 [Open] [Stop] · Forward a port…
Strict      repo-x · Stopped [Export patch…] [Shell] [Destroy…] · New strict sandbox…
--------------------------------------------------------------------
Sleep VM / Wake VM
Settings…                                                       ⌘,
Quit sbox (stops SSH host)                                      ⌘Q

Settings window: Agents (which to sandbox, sign in) · Launchers (preferred
terminal, editors shown, primary action) · VM (folder, idle, CPU, memory,
disk) · Maintenance (update, rebuild, verify) · Danger zone (uninstall)
```

Config to drive it: the existing `enabled_agents`, plus `preferred_terminal`, an ordered `launchers` list (`terminal-agent` / `remote-ssh-editor` / `app`, with bundle IDs) and `primary_launcher` in `config.json`. `status --json` would also need `config_changed_at` (for the "open a new terminal" hint) and could report host agent processes for KNOWN-GAPS 2. Each editor's remote-open syntax needs checking before building.

## Suggested order of work

1. C1, C2, C3 together through a lifecycle/locking refactor (maintainability item 1), with a cross-process lock test.
2. S1, S2, S3 and S5: harden patch screening and `--out` handling, with message-asserting tests (T8).
3. Release hygiene: T5, T6, then a self-hosted layer 1 job (T1) with the T3/T4 fixes.
4. KNOWN-GAPS items plus D3, D4, M2: make "am I sandboxed?" obvious everywhere.
5. Docs pass: D1, D2, D7 first, then the rest.
6. Menu bar: M1, M3, M7 (correctness and safety), then the agent-neutral redesign (M4 to M6).

## 6. In-guest validation, 18/12/2026

An agent inside `sbox-dev` ran a read-only validation (report: `~/sbox-workspace/sbox-sandbox-validation-2026-12-18.md`, outside the repo). It confirmed the host-side controls hold: `hostLoopback: false`, gvisor-tap-vsock networking, no agent forwarding, the single writable share, no host credentials in the guest, and private ranges dropped from the guest and from containers (including `--network host`). No escape was attempted. New findings:

| ID | Finding | Severity | Plan |
|---|---|---|---|
| V1 | LAN egress (for example `192.168.1.0/24`) is blocked only by the in-guest nftables table. The agent user has passwordless sudo and is in the `docker` group, so it can flush the table. Not exercised live. | High | Branch 2: remove sudo and the `docker` group, rootless Docker. Also assess a host-side block (gvproxy or macOS `pf`) so LAN isolation does not rest on the guest. |
| V2 | The writable share is a host directory, so a symlink planted from the guest (for example `-> /etc/passwd` or `-> ~/.aws/credentials`) is followed by any host process that reads it. The guest itself gains nothing (it resolves links in its own filesystem), but host tools and, above all, agents that run on the host (KNOWN-GAPS 1 and 2) can be pointed at host secrets. sbox's own host code does not walk the share: strict staging and patch export run in the guest, and `--out` already refuses symlinked paths. | Medium | Branch 3 docs: state it in the threat model. Consider a host-side check that lists symlinks in mounted folders that resolve outside them. |
| V3 | The host was on macOS 27.2.1; the report cites a Virtualization out-of-bounds read fixed in 27.3 (CVE-2026-132355, not verified here). | Medium (host patching) | Update macOS. Branch 3 docs: tell users to keep macOS current; optionally have `sbox doctor` show the macOS version. |
