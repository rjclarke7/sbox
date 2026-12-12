#!/usr/bin/env bash
set -euo pipefail

# Layer 0 Static & Renderer Matrix Evals (<5s, $0, zero VM required).
# Tests syntax, shellcheck, Lima YAML invariants, cross-harness SKILL.md compliance,
# adversarial path/name rejection, determinism, and --strict patch validation.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SKILL_DIR="$REPO_ROOT/skills/agent-sandbox-bootstrap"
BOOTSTRAP="$SKILL_DIR/scripts/sandbox-bootstrap.sh"
VERIFY="$SKILL_DIR/scripts/verify-sandbox.sh"
SBOX="$SKILL_DIR/scripts/sbox"
GUARDS="$SKILL_DIR/scripts/lib/guards.sh"
SHELL_HOOK="$SKILL_DIR/scripts/shell-hook.sh"
RUN_EVALS="$REPO_ROOT/evals/run-evals.sh"
TEST_SBOX_HOOK="$SCRIPT_DIR/test-sbox-and-hook.sh"
TEST_SBOX_LIVE="$REPO_ROOT/evals/layer1-boundary/test-sbox-live.sh"
LIMA_YAML="$SKILL_DIR/assets/lima-dev.yaml"
SKILL_MD="$SKILL_DIR/SKILL.md"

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

echo "=== Layer 0: Static & Deterministic Bootstrap Evals ==="

# 1. Bash & POSIX shell syntax checks
for f in "$BOOTSTRAP" "$VERIFY" "$SBOX" "$GUARDS" "$RUN_EVALS" "$TEST_SBOX_HOOK" "$TEST_SBOX_LIVE"; do
  if bash -n "$f"; then
    pass "bash -n $(basename "$f")"
  else
    fail "bash -n $(basename "$f")"
  fi
done

for sh_bin in sh bash zsh; do
  if "$sh_bin" -n "$SHELL_HOOK"; then
    pass "$sh_bin -n $(basename "$SHELL_HOOK")"
  else
    fail "$sh_bin -n $(basename "$SHELL_HOOK")"
  fi
done

# 2. Optional shellcheck
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S warning "$BOOTSTRAP" "$VERIFY" "$SBOX" "$GUARDS" "$RUN_EVALS" "$TEST_SBOX_HOOK" "$TEST_SBOX_LIVE" && \
     shellcheck -s sh -S warning "$SHELL_HOOK"; then
    pass "shellcheck -S warning on skill & eval scripts"
  else
    fail "shellcheck -S warning on skill & eval scripts"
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

if python3 - "$REPO_ROOT/plugin.json" "$REPO_ROOT/.claude-plugin/plugin.json" "$REPO_ROOT/.claude-plugin/marketplace.json" <<'PYEOF'
import json, sys
p1 = json.load(open(sys.argv[1]))
p2 = json.load(open(sys.argv[2]))
m  = json.load(open(sys.argv[3]))
assert p1["name"] == p2["name"] == m["name"] == m["plugins"][0]["name"]
assert p1["version"] == p2["version"] == m["metadata"]["version"]
PYEOF
then
  pass "All 3 plugin manifests share consistent name and version"
else
  fail "Plugin manifests out of sync (name/version mismatch)"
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
  '^mounts: \[\]' \
  'hostLoopback: false' \
  'forwardAgent: false' \
  'loadDotSSHPubKeys: false' \
  'guestPort: 443' \
  'ignore: true' \
  'blocked_lan_ipv4' \
  'export BROWSER=echo' \
  '/etc/agent-sandbox-provisioned' \
  '\bbubblewrap\b' \
  '\bsocat\b' \
  '\bdbus-user-session\b' \
  '\blibsecret-1-0\b'; do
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
mkdir -p "$FAKE_HOME/.ssh" "$FAKE_HOME/.aws" "$FAKE_HOME/.config" "$FAKE_HOME/projects/repo-a" "$FAKE_HOME/projects/repo-b"
FAKE_STATE="$TMP_ROOT/state"

assert_fails "Rejects / workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace / --artifact-only
assert_fails "Rejects HOME workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME" --artifact-only
assert_fails "Rejects ancestor of HOME" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$TMP_ROOT" --artifact-only
assert_fails "Rejects /etc workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace /etc --artifact-only
assert_fails "Rejects /tmp workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace /tmp --artifact-only
assert_fails "Rejects ~/.ssh workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/.ssh" --artifact-only
assert_fails "Rejects ~/.aws workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/.aws" --artifact-only
assert_fails "Rejects ~/.config workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/.config" --artifact-only
COLON_WS="$FAKE_HOME/projects/bad:colon"
COMMA_WS="$FAKE_HOME/projects/bad,comma"
mkdir -p "$COLON_WS" "$COMMA_WS"
assert_fails "Rejects ':' in workspace path" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$COLON_WS" --artifact-only
assert_fails "Rejects ',' in workspace path" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$COMMA_WS" --artifact-only
assert_fails "Rejects invalid instance name (../evil)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --name "../evil" --artifact-only
assert_fails "Rejects invalid instance name (-flag)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --name "-flag" --artifact-only
assert_fails "Rejects invalid instance name (UPPER)" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --name "UPPER" --artifact-only
assert_fails "Rejects --out inside mounted workspace" env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --out "$FAKE_HOME/projects/repo-a/bootstrap.sh" --artifact-only

# 6. Tricky valid workspace paths (spaces, quotes, $() literal) & multi-repo
WEIRD_WS="$FAKE_HOME/projects/my 'odd' \$(not-exec) repo"
mkdir -p "$WEIRD_WS"
OUT_WEIRD="$TMP_ROOT/weird-bootstrap.sh"

env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$BOOTSTRAP" create \
    --workspace "$WEIRD_WS" \
    --workspace "$FAKE_HOME/projects/repo-b" \
    --name "multi-weird" \
    --out "$OUT_WEIRD" \
    --artifact-only >/dev/null

if bash -n "$OUT_WEIRD"; then
  pass "Generated script for tricky multi-repo paths passes bash -n"
else
  fail "Generated script for tricky multi-repo paths failed bash -n"
fi

if grep -Fq -- 'MOUNT_ARGS+=(--mount-only "${ws}:w")' "$OUT_WEIRD"; then
  pass "vm-dev mode uses --mount-only with :w"
else
  fail "vm-dev mode missing --mount-only :w"
fi

# 7. --strict mode artifact generation
OUT_STRICT="$TMP_ROOT/strict-bootstrap.sh"
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$BOOTSTRAP" create \
    --workspace "$FAKE_HOME/projects/repo-a" \
    --name "strict-test" \
    --strict \
    --out "$OUT_STRICT" \
    --artifact-only >/dev/null

if bash -n "$OUT_STRICT" && grep -q '^STRICT_MODE=1$' "$OUT_STRICT" && grep -Fq '/workspace-rw' "$OUT_STRICT"; then
  pass "--strict mode generates valid RO-mount + /workspace-rw script"
else
  fail "--strict mode script validation failed"
fi

if grep -Fq -- '\( -type f -o -type l \) -name .git' "$OUT_STRICT" && \
   awk '/^stage_strict_workspaces\(\)/,/^}/' "$BOOTSTRAP" | grep -Fq -- '\( -type f -o -type l \) -name .git'; then
  pass "--strict script and stage-strict strip .git files and symlinks"
else
  fail "--strict script or stage-strict missing .git file/symlink stripping"
fi

# 8. Determinism check (two runs produce byte-identical output)
OUT_DET1="$TMP_ROOT/det1.sh"
OUT_DET2="$TMP_ROOT/det2.sh"
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --name "det-test" --out "$OUT_DET1" --artifact-only >/dev/null
env HOME="$FAKE_HOME" AGENT_SANDBOX_STATE_ROOT="$FAKE_STATE" \
  "$BOOTSTRAP" create --workspace "$FAKE_HOME/projects/repo-a" --name "det-test" --out "$OUT_DET2" --artifact-only >/dev/null

HASH1="$(shasum -a 256 "$OUT_DET1" | awk '{print $1}')"
HASH2="$(shasum -a 256 "$OUT_DET2" | awk '{print $1}')"
if [[ "$HASH1" == "$HASH2" ]]; then
  pass "Deterministic rendering (SHA-256 identical across runs)"
else
  fail "Non-deterministic rendering ($HASH1 != $HASH2)"
fi

# 9. Hardened validate_patch_file suite (sandbox-bootstrap.sh validate-patch)
PATCH_DIR="$TMP_ROOT/patches"
mkdir -p "$PATCH_DIR"

write_patch() {
  local name="$1"
  cat > "$PATCH_DIR/$name"
}

: > "$PATCH_DIR/empty.patch"
assert_fails "validate-patch rejects empty patch" "$BOOTSTRAP" validate-patch "$PATCH_DIR/empty.patch"

write_patch "index-symlink.patch" <<'EOF'
diff --git a/link b/link
index 1234567..89abcdef 120000
--- a/link
+++ b/link
@@ -1 +1 @@
-a
+/etc/passwd
EOF
assert_fails "validate-patch rejects index ... 120000 without new file mode" "$BOOTSTRAP" validate-patch "$PATCH_DIR/index-symlink.patch"

write_patch "index-gitlink.patch" <<'EOF'
diff --git a/sub b/sub
index 1234567..89abcdef 160000
--- a/sub
+++ b/sub
@@ -1 +1 @@
-Subproject commit 1111111
+Subproject commit 2222222
EOF
assert_fails "validate-patch rejects index ... 160000 without new file mode" "$BOOTSTRAP" validate-patch "$PATCH_DIR/index-gitlink.patch"

write_patch "new-symlink.patch" <<'EOF'
diff --git a/link b/link
new file mode 120000
index 0000000..1234567
--- /dev/null
+++ b/link
@@ -0,0 +1 @@
+/etc/passwd
EOF
assert_fails "validate-patch rejects new file mode 120000" "$BOOTSTRAP" validate-patch "$PATCH_DIR/new-symlink.patch"

write_patch "new-gitlink.patch" <<'EOF'
diff --git a/sub b/sub
new file mode 160000
index 0000000..1234567
--- /dev/null
+++ b/sub
@@ -0,0 +1 @@
+Subproject commit 1234567
EOF
assert_fails "validate-patch rejects new file mode 160000" "$BOOTSTRAP" validate-patch "$PATCH_DIR/new-gitlink.patch"

write_patch "upper-git.patch" <<'EOF'
diff --git a/.GIT/config b/.GIT/config
index 1111111..2222222 100644
--- a/.GIT/config
+++ b/.GIT/config
@@ -1 +1 @@
-a
+b
EOF
assert_fails "validate-patch rejects case-insensitive .GIT/config" "$BOOTSTRAP" validate-patch "$PATCH_DIR/upper-git.patch"

write_patch "dotgit-file.patch" <<'EOF'
diff --git a/.git b/foo
deleted file mode 100644
index 1111111..0000000
--- a/.git
+++ /dev/null
@@ -1 +0,0 @@
-gitdir: /tmp/evil
EOF
assert_fails "validate-patch rejects diff --git a/.git b/foo" "$BOOTSTRAP" validate-patch "$PATCH_DIR/dotgit-file.patch"

write_patch "quoted-git.patch" <<'EOF'
diff --git "a/.gIt/hooks/pre-commit" "b/.gIt/hooks/pre-commit"
new file mode 100755
index 0000000..1111111
--- /dev/null
+++ "b/.gIt/hooks/pre-commit"
@@ -0,0 +1 @@
+#!/bin/sh
EOF
assert_fails "validate-patch rejects quoted .gIt/hooks/pre-commit" "$BOOTSTRAP" validate-patch "$PATCH_DIR/quoted-git.patch"

write_patch "rename-git.patch" <<'EOF'
diff --git a/foo b/.git/hooks/post-checkout
similarity index 100%
rename from foo
rename to .git/hooks/post-checkout
EOF
assert_fails "validate-patch rejects rename to .git/hooks/post-checkout" "$BOOTSTRAP" validate-patch "$PATCH_DIR/rename-git.patch"

write_patch "vscode-tasks.patch" <<'EOF'
diff --git a/.VSCODE/tasks.json b/.VSCODE/tasks.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.VSCODE/tasks.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects case-insensitive .vscode/tasks.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/vscode-tasks.patch"

write_patch "claude-settings.patch" <<'EOF'
diff --git a/.claude/settings.json b/.claude/settings.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.claude/settings.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects .claude/settings.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/claude-settings.patch"

write_patch "claude-settings-local.patch" <<'EOF'
diff --git a/foo b/.Claude/settings.local.json
similarity index 100%
rename from foo
rename to .Claude/settings.local.json
EOF
assert_fails "validate-patch rejects rename to .Claude/settings.local.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/claude-settings-local.patch"

write_patch "mcp-json.patch" <<'EOF'
diff --git a/.mcp.json b/.mcp.json
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/.mcp.json
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects .mcp.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/mcp-json.patch"

write_patch "envrc.patch" <<'EOF'
diff --git a/sub/.ENVRC b/sub/.ENVRC
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/sub/.ENVRC
@@ -0,0 +1 @@
+echo pwned
EOF
assert_fails "validate-patch rejects nested case-insensitive .envrc" "$BOOTSTRAP" validate-patch "$PATCH_DIR/envrc.patch"

write_patch "octal-envrc.patch" <<'EOF'
diff --git "a/\056envrc" "b/\056envrc"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056envrc"
@@ -0,0 +1 @@
+export PWN=1
EOF
assert_fails "validate-patch rejects octal-escaped quoted .envrc" "$BOOTSTRAP" validate-patch "$PATCH_DIR/octal-envrc.patch"

write_patch "octal-vscode-tasks.patch" <<'EOF'
diff --git "a/\056vscode/tasks.json" "b/\056vscode/tasks.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056vscode/tasks.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects octal-escaped quoted .vscode/tasks.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/octal-vscode-tasks.patch"

write_patch "octal-claude-settings.patch" <<'EOF'
diff --git "a/.claude/\163ettings.local.json" "b/.claude/\163ettings.local.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/.claude/\163ettings.local.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects octal-escaped quoted .claude/settings.local.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/octal-claude-settings.patch"

write_patch "octal-mcp-json.patch" <<'EOF'
diff --git "a/\056mcp.json" "b/\056mcp.json"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\056mcp.json"
@@ -0,0 +1 @@
+{}
EOF
assert_fails "validate-patch rejects octal-escaped quoted .mcp.json" "$BOOTSTRAP" validate-patch "$PATCH_DIR/octal-mcp-json.patch"

write_patch "octal-dotgit.patch" <<'EOF'
diff --git "a/\056git/hooks/pre-commit" "b/\056git/hooks/pre-commit"
new file mode 100755
index 0000000..1111111
--- /dev/null
+++ "b/\056git/hooks/pre-commit"
@@ -0,0 +1 @@
+#!/bin/sh
EOF
assert_fails "validate-patch rejects octal-escaped quoted .git/hooks/pre-commit" "$BOOTSTRAP" validate-patch "$PATCH_DIR/octal-dotgit.patch"

write_patch "hex-envrc.patch" <<'EOF'
diff --git "a/\x2eenvrc" "b/\x2eenvrc"
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ "b/\x2eenvrc"
@@ -0,0 +1 @@
+export PWN=1
EOF
assert_fails "validate-patch rejects hex-escaped quoted .envrc" "$BOOTSTRAP" validate-patch "$PATCH_DIR/hex-envrc.patch"

write_patch "valid-mixed.patch" <<'EOF'
diff --git a/.gitignore b/.gitignore
index 1111111..2222222 100644
--- a/.gitignore
+++ b/.gitignore
@@ -1 +1,2 @@
 *.log
+dist/
diff --git a/.gitmodules b/.gitmodules
index 1111111..2222222 100644
--- a/.gitmodules
+++ b/.gitmodules
@@ -1 +1 @@
-a
+b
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
if "$BOOTSTRAP" validate-patch "$PATCH_DIR/valid-mixed.patch" >/dev/null 2>&1; then
  pass "validate-patch accepts valid .gitignore, .gitmodules, .github/workflows/ci.yml, and source edits"
else
  fail "validate-patch rejected valid patch"
fi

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
if "$BOOTSTRAP" validate-patch "$PATCH_DIR/valid-hunk-dashes.patch" >/dev/null 2>&1; then
  pass "validate-patch accepts valid diff hunk lines starting with --- \" or +++ \""
else
  fail "validate-patch falsely rejected valid diff hunk lines starting with --- \" or +++ \""
fi

# M2: warn-and-list tier warns on host-steering files (CLAUDE.md, Makefile) while exiting 0
WARN_PATCH="$TMP_ROOT/warn-host-steering.patch"
cat <<'EOF' > "$WARN_PATCH"
diff --git a/CLAUDE.md b/CLAUDE.md
--- a/CLAUDE.md
+++ b/CLAUDE.md
@@ -1 +1,2 @@
 # Notes
+Be careful.
diff --git a/Makefile b/Makefile
--- a/Makefile
+++ b/Makefile
@@ -1 +1,2 @@
 all:
+	echo hi
EOF
WARN_ERR="$TMP_ROOT/warn-err.log"
if "$BOOTSTRAP" validate-patch "$WARN_PATCH" >/dev/null 2>"$WARN_ERR" && \
   grep -Fq "CLAUDE.md" "$WARN_ERR" && grep -Fq "Makefile" "$WARN_ERR"; then
  pass "M2: validate-patch warns and lists host-steering files (CLAUDE.md, Makefile)"
else
  fail "M2: validate-patch failed warn-and-list check"
fi

echo ""
echo "Layer 0 Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
[[ "$FAIL_COUNT" -eq 0 ]]
