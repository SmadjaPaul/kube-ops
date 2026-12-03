#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/image" "$tmp/repo" "$tmp/homelab" "$tmp/harness" "$tmp/unrecognized"

cat >"$tmp/repo/mise.toml" <<'EOF'
[tools]
python = "3.15.2"
ripgrep = "16.0.0"
node = "26.13.1"
prek = "0.5.12"
uv = "0.13.5"
ruff = "0.8.6"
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
[[tools.ruff]]
version = "0.8.6"
EOF
cat >"$tmp/homelab/mise.toml" <<'EOF'
[tools]
python = "3.12"
ripgrep = "14"
node = "26.13.1"
uv = "0.13"
gh = "2.106.0"
talosctl = "1.14.6"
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
[[tools.gh]]
version = "2.106.0"
[[tools.talosctl]]
version = "1.14.6"
EOF
cat >"$tmp/harness/mise.toml" <<'EOF'
[tools]
node = "22.23.5"
python = "3.12.13"
prek = "0.5.11"
uv = "0.13.5"
ruff = "0.8.6"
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
[[tools.ruff]]
version = "0.8.6"
EOF
cat >"$tmp/image/mise.toml" <<'EOF'
[tools]
python = "3.12"
ripgrep = "14"
node = ["22.23.5", "26.13.1"]
gh = "2.106.0"
talosctl = "1.14.6"
prek = ["0.5.12", "0.5.11"]
uv = "0.13.5"
ruff = "0.8.6"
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
[[tools.gh]]
version = "2.106.0"
[[tools.talosctl]]
version = "1.14.6"
[[tools.prek]]
version = "0.5.12"
[[tools.prek]]
version = "0.5.11"
[[tools.uv]]
version = "0.13.5"
[[tools.ruff]]
version = "0.8.6"
EOF

script="$root/images/arc-ci-runner/drift.py"
source "$root/images/arc-ci-runner/gh-api.sh"
test "$(arc_ci_runner_gh_error_status 'gh: Not Found (HTTP 404)')" = 404
test "$(arc_ci_runner_gh_error_status 'gh: Forbidden (HTTP 403)')" = 403
test "$(arc_ci_runner_gh_error_status 'network request failed')" = 000
echo 'GITHUB_CONTENT_READ_ERRORS=PASS missing=404 incomplete=non-404-or-unknown'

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
assert tools["prek"] == ["0.5.12", "0.5.11"], tools["prek"]
assert tools["uv"] == "0.13.5", tools["uv"]
assert tools["ruff"] == "0.8.6", tools["ruff"]
assert tools["gh"] == "2.106.0", tools["gh"]
assert tools["talosctl"] == "1.14.6", tools["talosctl"]
PY

# A tool unknown to the image is reported and cannot be silently ignored.
cat >"$tmp/unrecognized/mise.toml" <<'EOF'
[tools]
not-a-real-tool = "1.11.0"
EOF
cat >"$tmp/unrecognized/mise.lock" <<'EOF'
[[tools.not-a-real-tool]]
version = "1.11.0"
EOF
unknown="$(python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/unrecognized")"
python3 -I - "$unknown" <<'PY'
import json, sys

assert json.loads(sys.argv[1]) == [{"tool": "not-a-real-tool", "version": "1.11.0"}]
PY
if python3 -I "$script" --apply --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/unrecognized" >"$tmp/unknown.out" 2>&1; then
  echo "drift applied an unsupported image tool instead of failing" >&2
  exit 1
fi
grep -q 'outil not-a-real-tool absent' "$tmp/unknown.out"

python3 -I - "$root" <<'PY'
import sys, tomllib
from pathlib import Path

root = Path(sys.argv[1])
workflow = (root / ".github/workflows/arc-ci-runner-drift.yaml").read_text()
assert 'repos/SmadjaPaul/$repo/contents' in workflow
assert 'status" != 404' in workflow
assert 'all=0' in workflow and 'suppression des versions desactivee' in workflow
dockerfile = (root / "images/arc-ci-runner/Dockerfile").read_text()
e2e_workflow = (root / ".github/workflows/e2e-static.yaml").read_text()
assert "GH_TOKEN: ${{ github.token }}" in workflow
assert "kubectl talosctl vale ruff; do" in dockerfile
assert 'expected_ruff="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- ruff --version)"' in dockerfile
assert 'test "$(ruff --version)" = "$expected_ruff"' in dockerfile
assert 'expected_prek="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- prek --version)"' in dockerfile
assert 'test "$(prek --version)" = "$expected_prek"' in dockerfile
assert "restore setup-node@v7.1.0 and plain npm commands on ARC" in e2e_workflow

declared = tomllib.loads((root / "images/arc-ci-runner/mise.toml").read_text())["tools"]["prek"]
declared_versions = declared if isinstance(declared, list) else [declared]
locked_entries = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())["tools"]["prek"]
locked_by_version = {entry["version"]: entry for entry in locked_entries}
assert set(declared_versions) == set(locked_by_version), (declared_versions, list(locked_by_version))
gh_entries = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())["tools"]["gh"]
assert [entry["version"] for entry in gh_entries] == ["2.106.0"], gh_entries
for version in declared_versions:
    for platform in ("linux-x64", "linux-arm64"):
        section = locked_by_version[version][f"platforms.{platform}"]
        assert section["checksum"].startswith("sha256:")
        assert "prek-" in section["url"] and "linux" in section["url"]
PY

# The two ARC jobs that run repository Node tests must use the lock at runtime,
# with automatic tool downloads disabled. Report other execution surfaces
# explicitly so hosted jobs are not represented as ARC evidence.
python3 -I - "$root" <<'PY'
import re, sys, tomllib
from pathlib import Path

root = Path(sys.argv[1])
lock = tomllib.loads((root / "mise.lock").read_text())
image_lock = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())
image_versions = {
    (tool, item["version"])
    for tool, entries in image_lock["tools"].items()
    for item in (entries if isinstance(entries, list) else [entries])
    if isinstance(item, dict) and "version" in item
}
repo_versions = {
    (tool, item["version"])
    for tool, entries in lock["tools"].items()
    for item in (entries if isinstance(entries, list) else [entries])
    if isinstance(item, dict) and "version" in item
}
assert repo_versions <= image_versions, sorted(repo_versions - image_versions)
print(f"IMAGE_LOCK_COVERAGE=PASS kube_ops={len(repo_versions)} image={len(image_versions)}")
node_versions = [item["version"] for item in lock["tools"]["node"]]
assert node_versions == ["26.13.1"], node_versions
assert (root / ".nvmrc").read_text().strip() == node_versions[0]

arc_node_jobs = (
    ("e2e-static.yaml", "validate-e2e"),
    ("lasuite-wopi.yaml", "scenarios"),
)
for workflow, job in arc_node_jobs:
    path = root / ".github/workflows" / workflow
    text = path.read_text()
    blocks = re.split(r"(?m)^  [A-Za-z0-9_-]+:\s*$", text)
    names = re.findall(r"(?m)^  ([A-Za-z0-9_-]+):\s*$", text)
    assert job in names, (workflow, job)
    body = blocks[names.index(job) + 1]
    assert "runs-on: kube-ops-pr-ci-arc" in body, (workflow, job)
    assert "mise exec --" in body and 'MISE_AUTO_INSTALL: "false"' in body, (workflow, job)
    assert 'MISE_EXEC_AUTO_INSTALL: "false"' in body and 'MISE_OFFLINE: "1"' in body, (workflow, job)
    assert 'MISE_LOCKED: "1"' in body, (workflow, job)
    assert "actions/setup-node" not in body, (workflow, job)
    assert "node --version" in body, (workflow, job)
    print(f"WORKFLOW_TOOLCHAIN=PASS workflow={workflow} job={job} runner=ARC node={node_versions[0]} source=mise.lock auto_install=false")

workflow_dir = root / ".github/workflows"
hosted_jobs = set()
for path in sorted(workflow_dir.glob("*.y*ml")):
    lines = path.read_text().splitlines()
    jobs_at = next((i for i, line in enumerate(lines) if line == "jobs:"), None)
    if jobs_at is None:
        continue
    starts = [i for i in range(jobs_at + 1, len(lines)) if re.fullmatch(r"  [A-Za-z0-9_-]+:\s*", lines[i])]
    for pos, start in enumerate(starts):
        job = lines[start].strip().removesuffix(":")
        end = starts[pos + 1] if pos + 1 < len(starts) else len(lines)
        body = "\n".join(lines[start:end])
        runner_match = re.search(r"(?m)^    runs-on:\s*(.+?)\s*$", body)
        if not runner_match:
            continue
        runner = runner_match.group(1).strip()
        if runner.startswith("ubuntu-"):
            hosted_jobs.add((path.name, job))
            source = "workflow-setup-node" if "actions/setup-node" in body else "host-default-or-workflow-tools"
            print(f"WORKFLOW_SCOPE=INFO workflow={path.name} job={job} runner=GitHub-hosted selection={source} (not ARC proof)")
        elif "arc" in runner:
            if "post-merge-verify" in path.name:
                assert "scripts/ci-install-tools.sh" in body, (path.name, job)
                source = "ci-install-tools.sh"
            else:
                source = "mise.lock" if "mise exec --" in body else "unqualified"
            print(f"WORKFLOW_SCOPE=INFO workflow={path.name} job={job} runner={runner} selection={source}")
assert ("v1-contract.yaml", "validate") in hosted_jobs
assert ("stateful-plan.yaml", "plan") in hosted_jobs
PY

echo 'ARC_CI_RUNNER_DRIFT=PASS'
