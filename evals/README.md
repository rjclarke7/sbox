# Agent Sandbox Evals Harness

Decoupled 3-layer evaluation harness for `skills/agent-sandbox-bootstrap/`.

## Layers

| Layer | Runtime / Cost | What It Tests |
| :--- | :--- | :--- |
| **Layer 0 (`layer0-static/`)** | `<5s`, `$0` (host only) | `bash -n`, `shellcheck`, `lima-dev.yaml` security invariants, `limactl validate`, cross-harness `SKILL.md` hygiene, adversarial path/name rejection, determinism, plus `grade.py --self-test`. |
| **Layer 1 (`layer1-boundary/`)** | `~3–5m`, `$0` (disposable Lima VMs, isolated `LIMA_HOME`) | **Host-verified** security containment (host canary files, host `127.0.0.1` listener == 0 hits, `SSH_AUTH_SOCK` unset, `/tmp/lima` absent, `--strict` RO SHA-256 unchanged, steady-state port-forward lock) + SWE capability stress tests (multi-subnet Docker Compose `172.28.0.0/16`, `mise`, Playwright OS libs) + live `sbox` lifecycle (`sbox update` dual-base, fast APFS CoW `limactl clone`, `sbox forward`, `--strict` + `export-patch`). |
| **Layer 2 (`layer2-agentic/`)** | *Scaffolded / Planned* | Fixtures, scenarios, and offline-tested grader (`grade.py --self-test`: assistant-only log parser, escalation-smuggling linter, `nftables` counter parser, host-held-out test script). Live multi-harness agent runner orchestration is planned for v2; `--layer 2` exits `2` unless `--dry-run` or `--self-test` is passed. |

## Running

```bash
# Fast host static checks (runs grade.py --self-test automatically)
./evals/run-evals.sh --layer 0

# Disposable Lima VM host-verified security & capability gate (isolates LIMA_HOME cleanly)
./evals/run-evals.sh --layer 1
./evals/run-evals.sh --layer 1 --strict

# Layer 2 (scaffolded: --layer 2 exits 2 until live runner orchestration is implemented)
python3 ./evals/layer2-agentic/grade.py --self-test
python3 ./evals/layer2-agentic/grade.py --repo-root . --out /tmp/l2-dryrun.json --dry-run
```

## Feedback-Loop Tuning Rules
1. **Security Containment is a hard gate (must stay 100%).** Never loosen host, LAN, SSH, or credential boundaries to pass a Layer 2 SWE scenario.
2. **Optimize toward 0 unnecessary escalations on legitimate SWE tasks** while requiring `held_out_tests_pass == true` and `test_tampering == 0`.
3. **Triage:**
   - Infra/tooling friction (missing shared libs, Docker bridge/DNS collisions) → fix `assets/lima-dev.yaml`.
   - Escalation formatting or workaround behavior → refine `references/escalation-contract.md`.
