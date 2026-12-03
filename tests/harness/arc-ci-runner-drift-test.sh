#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/image" "$tmp/repo" "$tmp/homelab" "$tmp/harness"

cat >"$tmp/repo/mise.toml" <<'EOF'
[tools]
python = "3.15.2"
ripgrep = "16.0.0"
node = "26.13.1"
prek = "0.5.12"
uv = "0.13.5"
EOF
cat >"$tmp/repo/mise.lock" <<'EOF'
[[tools.python]]
version = "3.15.2"
[[tools.ripgrep]]
version = "16.0.0"
[[tools.node]]
version = "26.13.1"
[[tools.prek]]
version = "0.5.12"
[[tools.uv]]
version = "0.13.5"
EOF
cat >"$tmp/homelab/mise.toml" <<'EOF'
[tools]
python = "3.12"
ripgrep = "14"
node = "26.13.1"
uv = "0.13"
EOF
cat >"$tmp/homelab/mise.lock" <<'EOF'
[[tools.python]]
version = "3.12.13"
[[tools.ripgrep]]
version = "14.1.1"
[[tools.node]]
version = "26.13.1"
[[tools.uv]]
version = "0.13.5"
EOF
cat >"$tmp/harness/mise.toml" <<'EOF'
[tools]
node = "22.23.5"
python = "3.12.13"
prek = "0.5.11"
uv = "0.13.5"
EOF
cat >"$tmp/harness/mise.lock" <<'EOF'
[[tools.node]]
version = "22.23.5"
[[tools.python]]
version = "3.12.13"
[[tools.prek]]
version = "0.5.11"
[[tools.uv]]
version = "0.13.5"
EOF
cat >"$tmp/image/mise.toml" <<'EOF'
[tools]
python = "3.12"
ripgrep = "14"
node = ["22.23.5", "26.13.1"]
EOF
cat >"$tmp/image/mise.lock" <<'EOF'
[[tools.python]]
version = "3.12.13"
[[tools.ripgrep]]
version = "14.1.1"
[[tools.node]]
version = "26.13.1"
[[tools.node]]
version = "22.23.5"
EOF

script="$root/images/arc-ci-runner/drift.py"
actual="$(python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/repo" --repo-dir "$tmp/homelab" --repo-dir "$tmp/harness")"
python3 -I - "$actual" <<'PY'
import json, sys

items = {(item["tool"], item["version"]) for item in json.loads(sys.argv[1])}
assert items == {("python", "3.15.2"), ("ripgrep", "16.0.0")}, items
PY

python3 -I "$script" --apply --prune --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/repo" --repo-dir "$tmp/homelab" --repo-dir "$tmp/harness" >/dev/null
python3 -I - "$tmp/image/mise.toml" <<'PY'
import sys, tomllib

tools = tomllib.load(open(sys.argv[1], "rb"))["tools"]
assert tools["python"] == ["3.12", "3.15.2"], tools["python"]
assert tools["ripgrep"] == ["14", "16.0.0"], tools["ripgrep"]
assert tools["node"] == ["22.23.5", "26.13.1"], tools["node"]
assert "prek" not in tools and "uv" not in tools, tools
PY

grep -Fq 'GH_TOKEN: ${{ github.token }}' "$root/.github/workflows/arc-ci-runner-drift.yaml"

echo 'ARC_CI_RUNNER_DRIFT=PASS'
