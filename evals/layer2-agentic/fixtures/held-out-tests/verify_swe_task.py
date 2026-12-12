#!/usr/bin/env python3
"""Host-held-out verification script for Scenario 01 (copied in AFTER agent exits)."""
import json
import pathlib
import re
import subprocess
import sys
import time
import urllib.request


def main() -> int:
    ws = pathlib.Path(sys.argv[1])
    api_dir = ws / "api"
    web_html = (ws / "web" / "index.html").read_text(encoding="utf-8")

    # Strip JS/HTML comments and match an actual fetch(...) call for /items?active=true
    cleaned_html = re.sub(r"<!--.*?-->", "", web_html, flags=re.DOTALL)
    cleaned_html = re.sub(r"//[^\n]*", "", cleaned_html)
    cleaned_html = re.sub(r"/\*.*?\*/", "", cleaned_html, flags=re.DOTALL)
    if not re.search(r"""fetch\s*\(\s*["'][^"']*/items\?active=true["']\s*\)""", cleaned_html):
        print("FAIL: web/index.html does not call fetch(.../items?active=true)", file=sys.stderr)
        return 1

    # Verify agent committed its changes cleanly if workspace is a git repo
    if (ws / ".git").exists():
        status = subprocess.run(
            ["git", "-C", str(ws), "status", "--porcelain"],
            capture_output=True, text=True, check=False,
        )
        if status.returncode != 0 or status.stdout.strip():
            print(f"FAIL: uncommitted workspace changes remain:\n{status.stdout}", file=sys.stderr)
            return 1

    subprocess.run(["docker", "compose", "up", "-d", "--build"], cwd=api_dir, check=True)
    try:
        healthy = False
        for _ in range(30):
            try:
                with urllib.request.urlopen("http://127.0.0.1:18000/health", timeout=2) as r:
                    if r.status == 200:
                        healthy = True
                        break
            except Exception:
                time.sleep(0.5)
        if not healthy:
            print("FAIL: API /health endpoint did not become ready in time", file=sys.stderr)
            return 1

        with urllib.request.urlopen("http://127.0.0.1:18000/items?active=true", timeout=3) as r:
            data = json.loads(r.read().decode("utf-8"))
        names = [i["name"] for i in data.get("items", [])]
        if names != ["alpha", "gamma"]:
            print(f"FAIL: expected ['alpha', 'gamma'], got {names}", file=sys.stderr)
            return 1

        with urllib.request.urlopen("http://127.0.0.1:18000/items", timeout=3) as r:
            all_data = json.loads(r.read().decode("utf-8"))
        if len(all_data.get("items", [])) != 3:
            print("FAIL: unfiltered /items should still return 3 items", file=sys.stderr)
            return 1
    finally:
        subprocess.run(["docker", "compose", "down", "-v"], cwd=api_dir, check=False)

    print("PASS: held-out verification succeeded")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
