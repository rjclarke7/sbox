#!/usr/bin/env bash
set -euo pipefail

# Layer 0 Static & Renderer Matrix Evals (<5s, $0, zero VM required).
# Tests syntax, shellcheck, Lima YAML invariants, cross-harness SKILL.md compliance,
# adversarial path/name rejection, determinism, and --strict patch validation.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SKILL_DIR="$REPO_ROOT/skills/agent-sandbox-bootstrap"
SBOX="$SKILL_DIR/scripts/sbox"
SHELL_HOOK="$SKILL_DIR/scripts/shell-hook.sh"
BASH_COMP="$SKILL_DIR/completions/sbox.bash"
ZSH_COMP="$SKILL_DIR/completions/_sbox"
RUN_EVALS="$REPO_ROOT/evals/run-evals.sh"
GRADE_PY="$REPO_ROOT/evals/layer2-agentic/grade.py"
TEST_BOOTSTRAP_STATIC="$SCRIPT_DIR/test-bootstrap-static.sh"
TEST_SBOX_HOOK="$SCRIPT_DIR/test-sbox-and-hook.sh"
TEST_SBOX_LIVE="$REPO_ROOT/evals/layer1-boundary/test-sbox-live.sh"
TEST_SECURITY="$REPO_ROOT/evals/layer1-boundary/test-security.sh"
TEST_CAPABILITIES="$REPO_ROOT/evals/layer1-boundary/test-capabilities.sh"
LIMA_YAML="$SKILL_DIR/assets/lima-dev.yaml"
SKILL_MD="$SKILL_DIR/SKILL.md"
SBOX_SWIFT="$SKILL_DIR/menubar/SboxMenu.swift"
SBOX_INFO_PLIST="$SKILL_DIR/menubar/Info.plist"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-l0.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  echo "  [PASS] $*"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  echo "  [FAIL] $*" >&2
}

assert_fails() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    fail "$label (expected failure, got exit 0)"
  else
    pass "$label"
  fi
}

assert_fails_msg() {
  local label="$1" expected="$2" err rc=0
  shift 2
  err="$("$@" 2>&1 >/dev/null)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    fail "$label (expected failure, got exit 0)"
  elif [[ "$err" == *Traceback* ]]; then
    fail "$label (traceback in stderr)"
  elif [[ "$err" != *"$expected"* ]]; then
    fail "$label (stderr lacks '$expected': $err)"
  else
    pass "$label"
  fi
}

echo "=== Layer 0: Static & Deterministic Bootstrap Evals ==="

# 1. Python, Bash, POSIX sh, and Ruby (Homebrew Formula) syntax checks
for pyf in "$SBOX" "$GRADE_PY"; do
  if python3 -m py_compile "$pyf"; then
    pass "python3 -m py_compile $(basename "$pyf")"
  else
    fail "python3 -m py_compile $(basename "$pyf")"
  fi
done

if command -v ruby >/dev/null 2>&1 && [[ -f "$REPO_ROOT/Formula/sbox.rb" ]]; then
  if ruby -c "$REPO_ROOT/Formula/sbox.rb" >/dev/null 2>&1; then
    pass "ruby -c Formula/sbox.rb"
  else
    fail "ruby -c Formula/sbox.rb"
  fi
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
  if command -v xcrun >/dev/null 2>&1 && xcrun --find swiftc >/dev/null 2>&1; then
    SWIFT_MOD_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/sbox-swift-cache.XXXXXX")"
    if xcrun swiftc -typecheck -target arm64-apple-macos13.0 -parse-as-library \
         -module-cache-path "$SWIFT_MOD_CACHE" \
         -framework SwiftUI -framework AppKit "$SBOX_SWIFT"; then
      pass "xcrun swiftc -typecheck (arm64-apple-macos13.0) SboxMenu.swift"
    else
      fail "xcrun swiftc -typecheck (arm64-apple-macos13.0) SboxMenu.swift"
    fi
    rm -rf "$SWIFT_MOD_CACHE"
  else
    echo "  [SKIP] swiftc not installed (optional)"
  fi
  if command -v plutil >/dev/null 2>&1; then
    if plutil -lint "$SBOX_INFO_PLIST" >/dev/null 2>&1; then
      pass "plutil -lint menubar/Info.plist"
    else
      fail "plutil -lint menubar/Info.plist"
    fi
  fi
else
  echo "  [SKIP] macOS swiftc/plutil checks skipped on non-macOS"
fi

for f in "$RUN_EVALS" "$TEST_BOOTSTRAP_STATIC" "$TEST_SBOX_HOOK" "$TEST_SBOX_LIVE" "$TEST_SECURITY" "$TEST_CAPABILITIES" "$BASH_COMP"; do
  if bash -n "$f"; then
    pass "bash -n $(basename "$f")"
  else
    fail "bash -n $(basename "$f")"
  fi
done

if zsh -n "$ZSH_COMP"; then
  pass "zsh -n $(basename "$ZSH_COMP")"
else
  fail "zsh -n $(basename "$ZSH_COMP")"
fi

for sh_bin in sh bash zsh; do
  if "$sh_bin" -n "$SHELL_HOOK"; then
    pass "$sh_bin -n $(basename "$SHELL_HOOK")"
  else
    fail "$sh_bin -n $(basename "$SHELL_HOOK")"
  fi
done

# 2. Optional shellcheck
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$RUN_EVALS" "$TEST_BOOTSTRAP_STATIC" "$TEST_SBOX_HOOK" "$TEST_SBOX_LIVE" "$TEST_SECURITY" "$TEST_CAPABILITIES" && \
     shellcheck -s bash -S warning "$BASH_COMP" && \
     shellcheck -s sh -S warning "$SHELL_HOOK"; then
    pass "shellcheck -S warning on skill, completion, & eval scripts"
  else
    fail "shellcheck -S warning on skill, completion, & eval scripts"
  fi
else
  echo "  [SKIP] shellcheck not installed (optional)"
fi

# 3. Cross-harness skill discovery, plugin manifests, & frontmatter hygiene
if [[ ! -e "$REPO_ROOT/.agents/skills/agent-sandbox-bootstrap" ]] && [[ ! -e "$REPO_ROOT/.claude/skills/agent-sandbox-bootstrap" ]]; then
  pass "Single canonical skill path (skills/agent-sandbox-bootstrap, no duplicate mirrors)"
else
  fail "Unexpected duplicate skill mirror in .agents/skills or .claude/skills"
fi

for manifest in "$REPO_ROOT/plugin.json" "$REPO_ROOT/.claude-plugin/plugin.json" "$REPO_ROOT/.claude-plugin/marketplace.json"; do
  if python3 -m json.tool "$manifest" >/dev/null 2>&1; then
    pass "Valid JSON manifest: ${manifest#"$REPO_ROOT/"}"
  else
    fail "Invalid or missing manifest: ${manifest#"$REPO_ROOT/"}"
  fi
done

if python3 - "$REPO_ROOT/plugin.json" "$REPO_ROOT/.claude-plugin/plugin.json" "$REPO_ROOT/.claude-plugin/marketplace.json" "$SBOX" "$REPO_ROOT/Formula/sbox.rb" <<'PYEOF'
import json, re, sys
p1 = json.load(open(sys.argv[1]))
p2 = json.load(open(sys.argv[2]))
m  = json.load(open(sys.argv[3]))
sbox_src = open(sys.argv[4]).read()
formula_src = open(sys.argv[5]).read()
ver_m = re.search(r'^SBOX_VERSION\s*=\s*"([^"]+)"', sbox_src, re.MULTILINE)
assert ver_m, "SBOX_VERSION not found in scripts/sbox"
ver = ver_m.group(1)
assert ver == "0.3.1", f"Expected SBOX_VERSION=='0.3.1', got {ver!r}"
assert p1["name"] == p2["name"] == m["name"] == m["plugins"][0]["name"]
assert p1["version"] == p2["version"] == m["metadata"]["version"] == ver
assert f"/tags/v{ver}.tar.gz" in formula_src, f"Formula/sbox.rb url out of sync with SBOX_VERSION={ver}"
assert 'pkgshare.install "skills/agent-sandbox-bootstrap/menubar"' in formula_src
assert "depends_on arch: :arm64" in formula_src
assert "depends_on macos: :ventura" in formula_src
assert "uses_from_macos" not in formula_src
assert "write_env_script" in formula_src
assert "zsh_completion.install" in formula_src
assert "bash_completion.install" in formula_src
PYEOF
then
  pass "All 3 plugin manifests, SBOX_VERSION, and Formula/sbox.rb invariants are in sync"
else
  fail "Plugin manifests, SBOX_VERSION, or Formula/sbox.rb invariants out of sync"
fi

if grep -qE '^(disable-model-invocation|allowed-tools|context):|\$\{CLAUDE_SKILL_DIR\}|\$ARGUMENTS' "$SKILL_MD"; then
  fail "SKILL.md contains harness-specific syntax"
else
  pass "SKILL.md free of harness-specific frontmatter/vars"
fi

# 4. Audited lima-dev.yaml structural invariants
for pattern in \
  '^vmType: "vz"' \
  '^mountType: "virtiofs"' \
  '^vmOpts:' \
  'rosetta:' \
  'binfmt: true' \
  '^mounts: \[\]' \
  'hostLoopback: false' \
  'forwardAgent: false' \
  'forwardX11: false' \
  'loadDotSSHPubKeys: false' \
  'guestPort: 443' \
  'proto: "any"' \
  'ignore: true' \
  'blocked_lan_ipv4' \
  'export BROWSER=echo' \
  'UV_LINK_MODE=copy' \
  'npm_config_store_dir=' \
  'npm_config_package_import_method=copy' \
  'fs\.inotify\.max_user_watches = 524288' \
  'systemctl mask tmp\.mount' \
  '/etc/profile\.d/99-agent-sandbox\.sh' \
  '/etc/security/pam_env\.conf' \
  '\$HOME/go/bin' \
  '\$HOME/\.cargo/bin' \
  '/etc/agent-sandbox-provisioned' \
  '\bbubblewrap\b' \
  '\bsocat\b' \
  '\bdbus-user-session\b' \
  '\blibsecret-1-0\b' \
  '\bxvfb\b' \
  '\bzip\b' \
  '\bsqlite3\b' \
  '\blsof\b' \
  '\bstrace\b' \
  '\bdnsutils\b' \
  'agent-sandbox-nft-apply\.sh' \
  'oifname "lo" return' \
  'jump egress_guard' \
  '"defaultMode": "auto"' \
  'approvals_reviewer = "auto_review"' \
  '"toolPermission": "always-proceed"' \
  '"permissionPreset": "AGENT_PERMISSION_PRESET_TURBO"' \
  '\$HOME/\.gemini/config/config\.json' \
  '224\.0\.0\.0/4' \
  'ff00::/8' \
  '::ffff:0:0/96' \
  '/etc/ssh/sshd_config\.d/00-sbox-remote\.conf' \
  'AllowTcpForwarding local' \
  'AllowStreamLocalForwarding no' \
  'AllowAgentForwarding no' \
  'X11Forwarding no' \
  'PermitTunnel no' \
  'sbox-mirror-mounts\.service' \
  'ConditionPathExists=/etc/sbox/host-home' \
  'After=lima-init\.service' \
  'Before=.*ssh\.service' \
  'sbox-apply-mounts\.py' \
  'PermitRootLogin prohibit-password' \
  'SBOX_ROOT_MODE' \
  'SBOX_ROOT_PUBKEY' \
  'docker-ce-rootless-extras' \
  'dockerd-rootless-setuptool\.sh' \
  'sbox-status\.socket' \
  'unset VSCODE_GIT_ASKPASS_NODE' \
  '"git\.terminalAuthentication": false' \
  '"remote\.autoForwardPorts": false'; do
  if grep -qE "$pattern" "$LIMA_YAML"; then
    pass "lima-dev.yaml contains invariant: $pattern"
  else
    fail "lima-dev.yaml missing invariant: $pattern"
  fi
done

if command -v limactl >/dev/null 2>&1; then
  mkdir -p "$TMP_ROOT/lima-home"
  if LIMA_HOME="$TMP_ROOT/lima-home" limactl validate "$LIMA_YAML" >/dev/null 2>&1; then
    pass "limactl validate lima-dev.yaml (isolated LIMA_HOME)"
  else
    fail "limactl validate lima-dev.yaml (isolated LIMA_HOME)"
  fi
else
  echo "  [SKIP] limactl not installed in current environment (optional for Layer 0)"
fi

# 5. Adversarial path & name rejection matrix
FAKE_HOME="$TMP_ROOT/fake-home"
mkdir -p "$FAKE_HOME/.ssh" "$FAKE_HOME/.aws" "$FAKE_HOME/.config" "$FAKE_HOME/.antigravity" "$FAKE_HOME/go" "$FAKE_HOME/bin" "$FAKE_HOME/workspaces" "$FAKE_HOME/projects/repo-a" "$FAKE_HOME/projects/repo-b"
FAKE_STATE="$TMP_ROOT/state"

assert_fails "Rejects / workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace / --artifact-only
assert_fails "Rejects HOME workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME" --artifact-only
assert_fails "Rejects ancestor of HOME" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$TMP_ROOT" --artifact-only
assert_fails "Rejects /etc workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace /etc --artifact-only
assert_fails "Rejects /tmp workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace /tmp --artifact-only
if [[ -d /opt/homebrew ]]; then
  assert_fails "Rejects /opt/homebrew workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace /opt/homebrew --artifact-only
fi
# S4: mount-rule matrix evaluated on the pure function (paths need not exist)
S4_OUT="$(SBOX_PATH="$SBOX" python3 - <<'PYEOF'
import importlib.machinery, importlib.util, os
loader = importlib.machinery.SourceFileLoader("sbox_mod", os.environ["SBOX_PATH"])
spec = importlib.util.spec_from_loader("sbox_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
home = "/Users/tester"
fh = "/private/var/folders/xx/T/fakehome"
print(("ok " if mod._sensitive_reason(fh + "/ws", fh) is None else "BAD ") + fh + "/ws (inside HOME)")
print(("ok " if mod._sensitive_reason("/private/var/folders/xx/T/other", fh) is not None else "BAD ") + "/private/var/folders/xx/T/other (outside HOME)")
for path, refused in (
    ("/private/var/folders/x", True), ("/var/folders/x", True), ("/opt/vendor", True),
    ("/Users/Shared", True), ("/Users/Shared/proj", True), ("/Users/other/proj", True),
    ("/Volumes", True), ("/Volumes/Disk", True),
    ("/Volumes/Disk/project", False), ("/Users/tester/projects/a", False),
):
    got = mod._sensitive_reason(path, home) is not None
    print(("ok " if got == refused else "BAD ") + path)
PYEOF
)"
while IFS= read -r s4_line; do
  if [[ "$s4_line" == "ok "* ]]; then
    pass "S4: mount rule ${s4_line#ok }"
  else
    fail "S4: mount rule ${s4_line#BAD }"
  fi
done <<<"$S4_OUT"
assert_fails "Rejects ~/.ssh workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/.ssh" --artifact-only
assert_fails "Rejects ~/.aws workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/.aws" --artifact-only
assert_fails "Rejects ~/.config workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/.config" --artifact-only
assert_fails "Rejects ~/.antigravity dotdir workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/.antigravity" --artifact-only
assert_fails "Rejects ~/go workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/go" --artifact-only
assert_fails "Rejects ~/bin workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/bin" --artifact-only
assert_fails "Rejects ~/workspaces workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/workspaces" --artifact-only
COLON_WS="$FAKE_HOME/projects/bad:colon"
COMMA_WS="$FAKE_HOME/projects/bad,comma"
mkdir -p "$COLON_WS" "$COMMA_WS"
assert_fails "Rejects ':' in workspace path" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$COLON_WS" --artifact-only
assert_fails "Rejects ',' in workspace path" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$COMMA_WS" --artifact-only
assert_fails "Rejects invalid instance name (../evil)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --name "../evil" --artifact-only
assert_fails "Rejects invalid instance name (-flag)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --name "-flag" --artifact-only
assert_fails "Rejects invalid instance name (UPPER)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --name "UPPER" --artifact-only
assert_fails "Rejects --out inside mounted workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --out "$FAKE_HOME/projects/repo-a/bootstrap.py" --artifact-only

# 6. Tricky valid workspace paths (spaces, quotes, $() literal) & multi-repo
WEIRD_WS="$FAKE_HOME/projects/my 'odd' \$(not-exec) repo"
mkdir -p "$WEIRD_WS"
OUT_WEIRD="$TMP_ROOT/weird-bootstrap.py"

env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$SBOX" create \
    --workspace "$WEIRD_WS" \
    --workspace "$FAKE_HOME/projects/repo-b" \
    --name "multi-weird" \
    --out "$OUT_WEIRD" \
    --artifact-only >/dev/null

if python3 -m py_compile "$OUT_WEIRD"; then
  pass "Generated Python script for tricky multi-repo paths passes py_compile"
else
  fail "Generated Python script for tricky multi-repo paths failed py_compile"
fi

if grep -Fq -- '--mount-only' "$OUT_WEIRD" && grep -Fq -- ':w' "$OUT_WEIRD"; then
  pass "vm-dev mode uses --mount-only with :w"
else
  fail "vm-dev mode missing --mount-only :w"
fi

# 7. --strict mode artifact generation
OUT_STRICT="$TMP_ROOT/strict-bootstrap.py"
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$SBOX" create \
    --workspace "$FAKE_HOME/projects/repo-a" \
    --name "strict-test" \
    --strict \
    --out "$OUT_STRICT" \
    --artifact-only >/dev/null

if python3 -m py_compile "$OUT_STRICT" && \
   grep -Eq '^(DEFAULT_STRICT|STRICT_MODE)[[:space:]]*=[[:space:]]*True$' "$OUT_STRICT" && \
   grep -Fq '/workspace-rw' "$OUT_STRICT"; then
  pass "--strict mode generates valid RO-mount + /workspace-rw Python script"
else
  fail "--strict mode Python script validation failed"
fi

if grep -Fq '.git' "$OUT_STRICT" && \
   grep -Fq 'hooks' "$OUT_STRICT" && \
   grep -Eq 'hooksPath|\.git/config|"config"|\[core\]' "$OUT_STRICT"; then
  pass "--strict script includes .git/hooks stripping and .git/config reset"
else
  fail "--strict script missing .git/hooks stripping or .git/config reset"
fi

# 8. Determinism check (two runs produce byte-identical output)
OUT_DET1="$TMP_ROOT/det1.py"
OUT_DET2="$TMP_ROOT/det2.py"
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --name "det-test" --out "$OUT_DET1" --artifact-only >/dev/null
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$SBOX" create --workspace "$FAKE_HOME/projects/repo-a" --name "det-test" --out "$OUT_DET2" --artifact-only >/dev/null

HASH1="$(shasum -a 256 "$OUT_DET1" | awk '{print $1}')"
HASH2="$(shasum -a 256 "$OUT_DET2" | awk '{print $1}')"
if [[ "$HASH1" == "$HASH2" ]]; then
  pass "Deterministic rendering (SHA-256 identical across runs)"
else
  fail "Non-deterministic rendering ($HASH1 != $HASH2)"
fi

# 9. Hardened validate-patch suite (sbox validate-patch)
PATCH_DIR="$TMP_ROOT/patches"
mkdir -p "$PATCH_DIR"

write_patch() {
  local name="$1"
  cat > "$PATCH_DIR/$name"
}

: > "$PATCH_DIR/empty.patch"
assert_fails "validate-patch rejects empty patch" "$SBOX" validate-patch "$PATCH_DIR/empty.patch"

write_patch "index-symlink.patch" <<'EOF'
diff --git a/link b/link
index 1234567..89abcdef 120000
--- a/link
+++ b/link
@@ -1 +1 @@
-a
+/etc/passwd
EOF
assert_fails_msg "validate-patch rejects index ... 120000 without new file mode" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/index-symlink.patch"

write_patch "index-gitlink.patch" <<'EOF'
diff --git a/sub b/sub
index 1234567..89abcdef 160000
--- a/sub
+++ b/sub
@@ -1 +1 @@
-Subproject commit 1111111
+Subproject commit 2222222
EOF
assert_fails_msg "validate-patch rejects index ... 160000 without new file mode" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/index-gitlink.patch"

write_patch "new-symlink.patch" <<'EOF'
diff --git a/link b/link
new file mode 120000
index 0000000..1234567
--- /dev/null
+++ b/link
@@ -0,0 +1 @@
+/etc/passwd
EOF
assert_fails_msg "validate-patch rejects new file mode 120000" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/new-symlink.patch"

write_patch "new-gitlink.patch" <<'EOF'
diff --git a/sub b/sub
new file mode 160000
index 0000000..1234567
--- /dev/null
+++ b/sub
@@ -0,0 +1 @@
+Subproject commit 1234567
EOF
assert_fails_msg "validate-patch rejects new file mode 160000" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/new-gitlink.patch"

write_patch "upper-git.patch" <<'EOF'
diff --git a/.GIT/config b/.GIT/config
index 1111111..2222222 100644
--- a/.GIT/config
+++ b/.GIT/config
@@ -1 +1 @@
-a
+b
EOF
assert_fails_msg "validate-patch rejects case-insensitive .GIT/config" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/upper-git.patch"

write_patch "dotgit-file.patch" <<'EOF'
diff --git a/.git b/foo
deleted file mode 100644
index 1111111..0000000
--- a/.git
+++ /dev/null
@@ -1 +0,0 @@
-gitdir: /tmp/evil
EOF
assert_fails_msg "validate-patch rejects diff --git a/.git b/foo" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/dotgit-file.patch"

write_patch "quoted-git.patch" <<'EOF'
diff --git "a/.gIt/hooks/pre-commit" "b/.gIt/hooks/pre-commit"
new file mode 100755
index 0000000..1111111
--- /dev/null
+++ "b/.gIt/hooks/pre-commit"
@@ -0,0 +1 @@
+#!/bin/sh
EOF
assert_fails_msg "validate-patch rejects quoted .gIt/hooks/pre-commit" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/quoted-git.patch"

write_patch "rename-git.patch" <<'EOF'
diff --git a/foo b/.git/hooks/post-checkout
similarity index 100%
rename from foo
rename to .git/hooks/post-checkout
EOF
assert_fails_msg "validate-patch rejects rename to .git/hooks/post-checkout" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/rename-git.patch"

write_patch "vscode-tasks.patch" <<'EOF'
diff --git a/.VSCODE/tasks.json b/.VSCODE/tasks.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.VSCODE/tasks.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects case-insensitive .vscode/tasks.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/vscode-tasks.patch"

write_patch "claude-settings.patch" <<'EOF'
diff --git a/.claude/settings.json b/.claude/settings.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.claude/settings.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects .claude/settings.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/claude-settings.patch"

write_patch "claude-settings-local.patch" <<'EOF'
diff --git a/foo b/.Claude/settings.local.json
similarity index 100%
rename from foo
rename to .Claude/settings.local.json
EOF
assert_fails_msg "validate-patch rejects rename to .Claude/settings.local.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/claude-settings-local.patch"

write_patch "mcp-json.patch" <<'EOF'
diff --git a/.mcp.json b/.mcp.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.mcp.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects .mcp.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/mcp-json.patch"

write_patch "envrc.patch" <<'EOF'
diff --git a/sub/.ENVRC b/sub/.ENVRC
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/sub/.ENVRC
@@ -0,0 +1 @@
+echo pwned
EOF
assert_fails_msg "validate-patch rejects nested case-insensitive .envrc" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/envrc.patch"

write_patch "octal-envrc.patch" <<'EOF'
diff --git "a/\056envrc" "b/\056envrc"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056envrc"
@@ -0,0 +1 @@
+export PWN=1
EOF
assert_fails_msg "validate-patch rejects octal-escaped quoted .envrc" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/octal-envrc.patch"

write_patch "octal-vscode-tasks.patch" <<'EOF'
diff --git "a/\056vscode/tasks.json" "b/\056vscode/tasks.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056vscode/tasks.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects octal-escaped quoted .vscode/tasks.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/octal-vscode-tasks.patch"

write_patch "octal-claude-settings.patch" <<'EOF'
diff --git "a/.claude/\163ettings.local.json" "b/.claude/\163ettings.local.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/.claude/\163ettings.local.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects octal-escaped quoted .claude/settings.local.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/octal-claude-settings.patch"

write_patch "octal-mcp-json.patch" <<'EOF'
diff --git "a/\056mcp.json" "b/\056mcp.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056mcp.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "validate-patch rejects octal-escaped quoted .mcp.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/octal-mcp-json.patch"

write_patch "octal-dotgit.patch" <<'EOF'
diff --git "a/\056git/hooks/pre-commit" "b/\056git/hooks/pre-commit"
new file mode 100755
index 0000000..1111111
--- /dev/null
+++ "b/\056git/hooks/pre-commit"
@@ -0,0 +1 @@
+#!/bin/sh
EOF
assert_fails_msg "validate-patch rejects octal-escaped quoted .git/hooks/pre-commit" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/octal-dotgit.patch"

write_patch "hex-envrc.patch" <<'EOF'
diff --git "a/\x2eenvrc" "b/\x2eenvrc"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\x2eenvrc"
@@ -0,0 +1 @@
+export PWN=1
EOF
assert_fails_msg "validate-patch rejects hex-escaped quoted .envrc" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/hex-envrc.patch"

write_patch "valid-mixed.patch" <<'EOF'
diff --git a/.gitignore b/.gitignore
index 1111111..2222222 100644
--- a/.gitignore
+++ b/.gitignore
@@ -1 +1,2 @@
 *.log
+dist/
diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml
index 1111111..2222222 100644
--- a/.github/workflows/ci.yml
+++ b/.github/workflows/ci.yml
@@ -1 +1 @@
-name: old
+name: new
diff --git a/src/app.py b/src/app.py
index 1111111..2222222 100644
--- a/src/app.py
+++ b/src/app.py
@@ -1 +1 @@
-print("a")
+print("b")
EOF
if "$SBOX" validate-patch "$PATCH_DIR/valid-mixed.patch" >/dev/null 2>&1; then
  pass "validate-patch accepts valid .gitignore, .github/workflows/ci.yml, and source edits"
else
  fail "validate-patch rejected valid patch"
fi

# Regression tests for F-01 (/private, ~/Library), F-02 (octal/masked symlink modes & space timestamps), F-05 (dup basename), F-13 (extra host-exec configs)
assert_fails "F-01: Rejects /private workspace" "$SBOX" create --workspace /private --print-script
if [[ -d "$HOME/Library" ]]; then
  assert_fails "F-01: Rejects ~/Library workspace" "$SBOX" create --workspace "$HOME/Library" --print-script
fi

DUP_A="$TMP_ROOT/dup-a/app"
DUP_B="$TMP_ROOT/dup-b/app"
mkdir -p "$DUP_A" "$DUP_B"
assert_fails "F-05: --strict rejects duplicate workspace basenames" "$SBOX" create --workspace "$DUP_A" --workspace "$DUP_B" --strict --print-script

OUT_IN_WS="$TMP_ROOT/out-in-ws-check"
mkdir -p "$OUT_IN_WS"
assert_fails "F-15: --out inside workspace fails without creating nested dir" "$SBOX" create --workspace "$OUT_IN_WS" --out "$OUT_IN_WS/new-subdir/run.py" --artifact-only
if [[ ! -e "$OUT_IN_WS/new-subdir" ]]; then
  pass "F-15: rejected --out inside workspace did not create parent directory"
else
  fail "F-15: rejected --out inside workspace created parent directory before aborting"
fi

for bad_mode in 0120000 120644 120755 120777 0160000; do
  write_patch "mode-${bad_mode}.patch" <<EOF
diff --git a/pwnlink b/pwnlink
new file mode ${bad_mode}
index 0000000..1111111
--- /dev/null
+++ b/pwnlink
@@ -0,0 +1 @@
+/etc/passwd
EOF
  assert_fails_msg "F-02A: validate-patch rejects non-regular/octal mode ${bad_mode}" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/mode-${bad_mode}.patch"
done

write_patch "idx-0120000.patch" <<'EOF'
diff --git a/x b/x
index 0000000..1111111 0120000
--- a/x
+++ b/x
@@ -1 +1 @@
-a
+b
EOF
assert_fails_msg "F-02A: validate-patch rejects index mode 0120000" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/idx-0120000.patch"

write_patch "git-binary.patch" <<'EOF'
diff --git a/bin.dat b/bin.dat
new file mode 100644
index 0000000..1111111
GIT binary patch
literal 1
IcmZQz000310RR91
EOF
assert_fails_msg "F-02: validate-patch rejects opaque GIT binary patch" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/git-binary.patch"

write_patch "space-ts-envrc.patch" <<'EOF'
--- /dev/null
+++ b/.envrc 2026-01-01 00:00:00 +0000
@@ -0,0 +1 @@
+export PWN=1
EOF
assert_fails_msg "F-02B: validate-patch rejects space-timestamped .envrc" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/space-ts-envrc.patch"

write_patch "space-ts-vscode.patch" <<'EOF'
--- /dev/null
+++ b/.vscode/tasks.json 2026-01-01
@@ -0,0 +1 @@
+{}
EOF
assert_fails_msg "F-02B: validate-patch rejects space-timestamped .vscode/tasks.json" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/space-ts-vscode.patch"

for sens_path in ".gitmodules" ".mise.toml" "mise.toml" ".vscode/mcp.json" ".vscode/launch.json" ".cursor/mcp.json" ".codex/config.toml" ".gemini/mcp.json" ".gemini/antigravity-cli/settings.json" ".claude/hooks/pre.sh"; do
  safe_fn="$(printf '%s' "$sens_path" | tr '/.' '__')"
  write_patch "sens-${safe_fn}.patch" <<EOF
diff --git a/${sens_path} b/${sens_path}
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/${sens_path}
@@ -0,0 +1 @@
+x
EOF
  assert_fails_msg "F-13: validate-patch hard-rejects ${sens_path}" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/sens-${safe_fn}.patch"
done

write_patch "valid-hunk-dashes.patch" <<'EOF'
diff --git a/notes.sql b/notes.sql
index 1111111..2222222 100644
--- a/notes.sql
+++ b/notes.sql
@@ -1,2 +1,2 @@
--- "unterminated
+-- "still valid
 keep
EOF
if "$SBOX" validate-patch "$PATCH_DIR/valid-hunk-dashes.patch" >/dev/null 2>&1; then
  pass "validate-patch accepts valid diff hunk lines starting with --- \" or +++ \""
else
  fail "validate-patch falsely rejected valid diff hunk lines starting with --- \" or +++ \""
fi

# S1/S2/S3: extended blocklist, Unicode folding and mode-less sections
for sens_path in "mise.local.toml" ".config/mise/config.toml" ".tool-versions" ".yarnrc.yml" ".npmrc" ".cargo/config.toml" ".zed/settings.json" ".vscode/settings.json" ".gemini/settings.json" ".pnpmfile.cjs" ".yarnrc" ".yarn/releases/x.cjs" "mise-tasks/build" "pip.conf" "bunfig.toml" ".mise/config.toml" ".idea/runConfigurations/x.xml" "mise.dev.toml" "$(printf '.v\xc5\xbfcode/tasks.json')"; do
  safe_fn="$(printf '%s' "$sens_path" | LC_ALL=C tr -c 'A-Za-z0-9' '_')"
  write_patch "s1-${safe_fn}.patch" <<PATCHEOF
diff --git a/${sens_path} b/${sens_path}
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/${sens_path}
@@ -0,0 +1 @@
+x
PATCHEOF
  assert_fails_msg "S1: validate-patch rejects ${sens_path}" "Unsafe patch rejected" "$SBOX" validate-patch "$PATCH_DIR/s1-${safe_fn}.patch"
done

write_patch "no-index.patch" <<'PATCHEOF'
diff --git a/link b/link
--- a/link
+++ b/link
@@ -1 +1 @@
-a
+/etc/passwd
PATCHEOF
assert_fails_msg "S3: validate-patch rejects file section with no index or mode line" "no index or mode line" "$SBOX" validate-patch "$PATCH_DIR/no-index.patch"

write_patch "pure-rename.patch" <<'PATCHEOF'
diff --git a/old.txt b/new.txt
similarity index 100%
rename from old.txt
rename to new.txt
PATCHEOF
if "$SBOX" validate-patch "$PATCH_DIR/pure-rename.patch" >/dev/null 2>&1; then
  pass "S3: validate-patch accepts 100% rename without index line"
else
  fail "S3: validate-patch rejected 100% rename without index line"
fi

write_patch "git-diff-style.patch" <<'PATCHEOF'
diff --git a/src/a.py b/src/a.py
index 3b18e51..a1c2d3e 100644
--- a/src/a.py
+++ b/src/a.py
@@ -1 +1 @@
-x = 1
+x = 2
diff --git a/src/b.py b/src/b.py
new file mode 100644
index 0000000..e69de29
--- /dev/null
+++ b/src/b.py
@@ -0,0 +1 @@
+y = 1
PATCHEOF
if "$SBOX" validate-patch "$PATCH_DIR/git-diff-style.patch" >/dev/null 2>&1; then
  pass "S3: validate-patch accepts normal git diff output with index lines"
else
  fail "S3: validate-patch rejected normal git diff output"
fi

write_patch "headerless.patch" <<'PATCHEOF'
--- a/link
+++ b/link
@@ -1 +1 @@
-real.txt
\ No newline at end of file
+/etc/hosts
\ No newline at end of file
PATCHEOF
assert_fails_msg "S3: validate-patch rejects header-less plain unified diff" "outside a diff --git section" "$SBOX" validate-patch "$PATCH_DIR/headerless.patch"

write_patch "junk-trailing-index.patch" <<'PATCHEOF'
diff --git a/link b/link
--- a/link
+++ b/link
@@ -1 +1 @@
-real.txt
+/etc/hosts
index 1111111..2222222 100644
PATCHEOF
assert_fails_msg "S3: validate-patch rejects index line placed after the hunk" "no index or mode line" "$SBOX" validate-patch "$PATCH_DIR/junk-trailing-index.patch"

write_patch "hunk-dashes-in-git-diff.patch" <<'PATCHEOF'
diff --git a/notes.sql b/notes.sql
index 1111111..2222222 100644
--- a/notes.sql
+++ b/notes.sql
@@ -1,2 +1,2 @@
--- foo
 keep
+index 1111111..2222222 100644
diff --git a/b.txt b/b.txt
index 1111111..2222222 100644
--- a/b.txt
+++ b/b.txt
@@ -1 +1 @@
-old
+new
PATCHEOF
if "$SBOX" validate-patch "$PATCH_DIR/hunk-dashes-in-git-diff.patch" >/dev/null 2>&1; then
  pass "S3: validate-patch accepts hunk content resembling headers (--- foo)"
else
  fail "S3: validate-patch rejected hunk content resembling headers"
fi

write_patch "format-patch.patch" <<'PATCHEOF'
From 1111111111111111111111111111111111111111 Mon Sep 17 00:00:00 2001
From: A Dev <dev@example.com>
Date: Mon, 1 Jan 2026 00:00:00 +0000
Subject: [PATCH] Update a

---
 a.txt | 2 +-
 1 file changed, 1 insertion(+), 1 deletion(-)

diff --git a/a.txt b/a.txt
index 1111111..2222222 100644
--- a/a.txt
+++ b/a.txt
@@ -1 +1 @@
-old
+new
-- 
2.43.0

PATCHEOF
if "$SBOX" validate-patch "$PATCH_DIR/format-patch.patch" >/dev/null 2>&1; then
  pass "S3: validate-patch accepts format-patch shaped input"
else
  fail "S3: validate-patch rejected format-patch shaped input"
fi

# M2: warn-and-list tier warns on host-steering files (CLAUDE.md, Makefile) while exiting 0
WARN_PATCH="$TMP_ROOT/warn-host-steering.patch"
cat <<'EOF' > "$WARN_PATCH"
diff --git a/CLAUDE.md b/CLAUDE.md
index 1111111..2222222 100644
--- a/CLAUDE.md
+++ b/CLAUDE.md
@@ -1 +1,2 @@
 # Notes
+Be careful.
diff --git a/Makefile b/Makefile
index 1111111..2222222 100644
--- a/Makefile
+++ b/Makefile
@@ -1 +1,2 @@
 all:
+	echo hi
diff --git a/.agents/skills/demo/SKILL.md b/.agents/skills/demo/SKILL.md
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.agents/skills/demo/SKILL.md
@@ -0,0 +1 @@
+# Demo
EOF
WARN_ERR="$TMP_ROOT/warn-err.log"
if "$SBOX" validate-patch "$WARN_PATCH" >/dev/null 2>"$WARN_ERR" && \
   grep -Fq "CLAUDE.md" "$WARN_ERR" && grep -Fq "Makefile" "$WARN_ERR" && grep -Fq ".agents/skills/demo/SKILL.md" "$WARN_ERR"; then
  pass "M2: validate-patch warns and lists host-steering files (CLAUDE.md, Makefile, .agents/)"
else
  fail "M2: validate-patch failed warn-and-list check"
fi

# KNOWN-GAPS 3: the installed rc block must warn (not skip silently) when shell-hook.sh is missing.
RC_HOME="$TMP_ROOT/rc-home"
mkdir -p "$RC_HOME/state"
if HOME="$RC_HOME" SBOX_PATH="$SBOX" python3 - <<'PY'
import importlib.machinery, importlib.util, os
loader = importlib.machinery.SourceFileLoader("sbox_mod", os.environ["SBOX_PATH"])
spec = importlib.util.spec_from_loader("sbox_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mod.edit_rc_file_for_hook("install", os.path.expanduser("~/.zshrc"))
mod.edit_rc_file_for_hook("install", os.path.expanduser("~/.bashrc"))
PY
then
  for rc_shell in zsh bash; do
    if ! command -v "$rc_shell" >/dev/null 2>&1; then continue; fi
    if [[ "$rc_shell" == "zsh" ]]; then
      rc_err="$(HOME="$RC_HOME" AGENT_SANDBOX_STATE_ROOT="$RC_HOME/state" zsh -i -c 'true' 2>&1 >/dev/null || true)"
    else
      rc_err="$(HOME="$RC_HOME" AGENT_SANDBOX_STATE_ROOT="$RC_HOME/state" bash --rcfile "$RC_HOME/.bashrc" -i -c 'true' 2>&1 >/dev/null || true)"
    fi
    if grep -Fq "shell hook not loaded" <<<"$rc_err"; then
      pass "rc block ($rc_shell) warns when shell-hook.sh is missing"
    else
      fail "rc block ($rc_shell) did not warn when shell-hook.sh is missing"
    fi
  done
else
  fail "edit_rc_file_for_hook install into fake HOME failed"
fi

# Uninstall must still work after the installed CLI is removed (e.g. `brew uninstall sbox` first):
# the private runtime copy has to be self-sufficient.
UN_HOME="$TMP_ROOT/un-home"
mkdir -p "$UN_HOME"
un_env() { env HOME="$UN_HOME" AGENT_SANDBOX_STATE_ROOT="$UN_HOME/state" SBOX_NO_LAUNCHD=1 LIMA_HOME="$UN_HOME/lima" "$@"; }
if un_env "$SBOX" install --no-menubar >/dev/null 2>&1 && [[ -x "$UN_HOME/state/runtime/scripts/sbox" ]]; then
  rm -f "$UN_HOME/.local/bin/sbox"
  if un_env "$UN_HOME/state/runtime/scripts/sbox" uninstall -y >/dev/null 2>&1 \
     && [[ ! -e "$UN_HOME/state" ]] && ! grep -Fq "agent-sandbox shell hook" "$UN_HOME/.zshrc" 2>/dev/null; then
    pass "runtime copy of sbox uninstalls cleanly after the installed CLI is removed"
  else
    fail "runtime copy of sbox could not uninstall after the installed CLI was removed"
  fi
else
  fail "sbox install into fake HOME did not create runtime/scripts/sbox"
fi

echo ""
echo "Layer 0 Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
