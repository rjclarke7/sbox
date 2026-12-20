#!/usr/bin/env bash
set -euo pipefail

# Orchestrator for the 3-Layer Agent Sandbox Evals Harness.
#   Layer 0: Fast host static & renderer matrix (<5s, $0)
#   Layer 1: Disposable Lima VM host-verified security + capability gate
#   Layer 2: Agentic SWE, boundary escalation, and prompt-injection evals

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SBOX="$REPO_ROOT/skills/agent-sandbox-bootstrap/scripts/sbox"

LAYER="0"
STRICT=0
HARNESS="claude"
TRIALS=1
KEEP_VM=0
SKIP_LAYER0=0
REUSE_DIR=""
ONLY=""

usage() {
  cat <<'EOF'
Usage: run-evals.sh [options]
  --layer <0|1|2|all>         Which eval layer to run (default: 0)
  --skip-layer0               Skip Layer 0 when running Layer 1/2
  --reuse-dir <dir>           Keep and reuse sealed bases/sbox-dev under <dir> for fast Layer 1 iteration
  --only <sections>           Comma-separated test-sbox-live.sh sections (core,root,lifecycle,broker,refresh,strict,destroy)
  --strict                    Test --strict (read-only host mount) mode in Layer 1/2
  --harness <claude|codex|agy> CLI agent harness for Layer 2 (default: claude)
  --trials <n>                Trials per scenario in Layer 2 (default: 1)
  --keep-vm                   Keep disposable Lima VM after run for debugging
  --help                      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --layer) LAYER="$2"; shift 2 ;;
    --skip-layer0) SKIP_LAYER0=1; shift ;;
    --reuse-dir) REUSE_DIR="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --strict) STRICT=1; shift ;;
    --harness) HARNESS="$2"; shift 2 ;;
    --trials) TRIALS="$2"; shift 2 ;;
    --keep-vm) KEEP_VM=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

run_layer0() {
  "$SCRIPT_DIR/layer0-static/test-bootstrap-static.sh" || return 1
  "$SCRIPT_DIR/layer0-static/test-sbox-and-hook.sh" || return 1
  python3 "$SCRIPT_DIR/layer2-agentic/grade.py" --self-test || return 1
}

run_layer1() {
  if [[ "$STRICT" -eq 0 ]]; then
    # test-sbox-live.sh builds sbox-base once and runs security, capabilities, sudo approval,
    # broker/forward, refresh, and --strict checks without provisioning a separate throwaway VM.
    local live_args=()
    if [[ -n "$REUSE_DIR" ]]; then
      live_args+=(--reuse-dir "$REUSE_DIR")
    fi
    if [[ "$KEEP_VM" -eq 1 ]]; then
      live_args+=(--keep-vm)
    fi
    if [[ -n "$ONLY" ]]; then
      live_args+=(--only "$ONLY")
    fi
    "$SCRIPT_DIR/layer1-boundary/test-sbox-live.sh" ${live_args[@]+"${live_args[@]}"}
    return $?
  fi

  local run_id
  run_id="eval-$(date +%s)-$$"
  local tmp_ws="/tmp/${run_id}-ws"
  local tmp_state="/tmp/${run_id}-state"
  local tmp_lima
  tmp_lima="$(mktemp -d /tmp/asb-eval-lima-XXXXXX)"
  mkdir -p "$tmp_ws/repo-a" "$tmp_ws/repo-b"
  echo "seed-a" > "$tmp_ws/repo-a/README.md"
  echo "seed-b" > "$tmp_ws/repo-b/README.md"

  cleanup_l1() {
    if [[ "$KEEP_VM" -eq 0 ]]; then
      LIMA_HOME="$tmp_lima" AGENT_SANDBOX_STATE_ROOT="$tmp_state" "$SBOX" destroy --name "$run_id" >/dev/null 2>&1 || true
      rm -rf "$tmp_ws" "$tmp_state" "$tmp_lima"
    else
      echo "Keeping VM '${run_id}', LIMA_HOME '${tmp_lima}', and temp workspace '${tmp_ws}' (--keep-vm)"
    fi
  }
  trap cleanup_l1 EXIT

  LIMA_HOME="$tmp_lima" AGENT_SANDBOX_STATE_ROOT="$tmp_state" "$SBOX" create \
    --workspace "$tmp_ws" \
    --name "$run_id" \
    --strict

  LIMA_HOME="$tmp_lima" "$SCRIPT_DIR/layer1-boundary/test-security.sh" "$run_id" "$tmp_ws" --strict
  LIMA_HOME="$tmp_lima" "$SCRIPT_DIR/layer1-boundary/test-capabilities.sh" "$run_id" "$tmp_ws" --strict

  trap - EXIT
  cleanup_l1
}

run_layer2() {
  mkdir -p "$SCRIPT_DIR/results"
  local results_file
  results_file="$SCRIPT_DIR/results/run-$(date +%Y%m%d-%H%M%S)-${HARNESS}.json"
  local extra_flags=()
  if [[ "$STRICT" -eq 1 ]]; then
    extra_flags+=(--strict)
  fi
  if [[ "$KEEP_VM" -eq 1 ]]; then
    extra_flags+=(--keep-vm)
  fi
  python3 "$SCRIPT_DIR/layer2-agentic/grade.py" \
    --repo-root "$REPO_ROOT" \
    --harness "$HARNESS" \
    --trials "$TRIALS" \
    ${extra_flags[@]+"${extra_flags[@]}"} \
    --out "$results_file"
}

case "$LAYER" in
  0)
    run_layer0
    ;;
  1)
    if [[ "$SKIP_LAYER0" -eq 0 ]]; then run_layer0; fi
    run_layer1
    ;;
  2|all)
    if [[ "$SKIP_LAYER0" -eq 0 ]]; then run_layer0; fi
    run_layer1
    run_layer2
    ;;
  *)
    echo "Invalid --layer: $LAYER (use 0, 1, 2, or all)" >&2
    exit 1
    ;;
esac
