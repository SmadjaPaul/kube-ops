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

cat >"$tmp/image-before.toml" <<'EOF'
[tools]
kubectl = ["1.37.2", "1.37.3"]
ripgrep = ["14.1.1", "16.0.0"]
EOF
cat >"$tmp/image-after.toml" <<'EOF'
[tools]
kubectl = "1.37.3"
ripgrep = ["14.1.1", "16.0.0"]
EOF
changed_tools="$(python3 -I "$script" --changed-tools --before-toml "$tmp/image-before.toml" --image-toml "$tmp/image-after.toml")"
test "$changed_tools" = kubectl
echo 'LOCK_REFRESH_SCOPE=PASS changed_tools=kubectl unchanged_tools=ripgrep'

# Exercise the exact inventory reader with a fake gh client. A 404 for an
# individual absent version file is safe; authorization, rate-limit, server,
# and network errors must fail closed. Every file read must use the pinned SHA.
mkdir -p "$tmp/fake-bin" "$tmp/fake-repo"
cat >"$tmp/fake-bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
printf '%s\n' "$args" >> "$GH_FAKE_LOG"
if [[ "$args" == *"--jq .default_branch"* ]]; then
  echo main
elif [[ "$args" == *"/commits/main"* ]]; then
  echo 0123456789abcdef0123456789abcdef01234567
elif [[ "$args" == *"contents?ref=0123456789abcdef0123456789abcdef01234567"* ]]; then
  exit 0
elif [[ "$args" == *"contents/.node-version?ref=0123456789abcdef0123456789abcdef01234567"* ]]; then
  case "${GH_FAKE_MODE:-404}" in
    404) echo 'gh: Not Found (HTTP 404)' >&2; exit 1 ;;
    403) echo 'gh: Forbidden (HTTP 403)' >&2; exit 1 ;;
    429) echo 'gh: API rate limit exceeded (HTTP 429)' >&2; exit 1 ;;
    500) echo 'gh: Internal Server Error (HTTP 500)' >&2; exit 1 ;;
    network) echo 'network request failed' >&2; exit 1 ;;
  esac
elif [[ "$args" == *"contents/.github/workflows?ref="* && "${GH_FAKE_WORKFLOWS:-404}" == ok ]]; then
  printf '%s\n' .github/workflows/ci.yml .github/workflows/README.md '.github/workflows/../x.yml'
elif [[ "$args" == *"contents/.github/workflows?ref="* && "${GH_FAKE_WORKFLOWS:-404}" == 500 ]]; then
  echo 'gh: Internal Server Error (HTTP 500)' >&2
  exit 1
elif [[ "$args" == *"contents/.github/workflows/ci.yml?ref="* ]]; then
  printf '          python-version: "3.15.9"\n'
elif [[ "$args" == *"contents/scripts/agent-iac.sh?ref="* && "${GH_FAKE_WORKFLOWS:-404}" == ok ]]; then
  printf 'opentofu:*)\n  tool=tofu\n  version=1.13.9\n  ;;\n'
elif [[ "$args" == *"contents/scripts/visual/playwright-version.txt?ref="* && "${GH_FAKE_WORKFLOWS:-404}" == ok ]]; then
  echo 1.99.0
elif [[ "$args" == *"contents/"* ]]; then
  echo 'gh: Not Found (HTTP 404)' >&2
  exit 1
else
  echo "unexpected fake gh call: $args" >&2
  exit 2
fi
FAKE_GH
chmod +x "$tmp/fake-bin/gh"
export PATH="$tmp/fake-bin:$PATH"
export GH_FAKE_LOG="$tmp/fake-gh.log"
if ! arc_ci_runner_read_repository kube-ops "$tmp/fake-repo"; then
  echo 'legitimate per-file 404 marked inventory incomplete' >&2
  exit 1
fi
if grep -v 'ref=0123456789abcdef0123456789abcdef01234567' "$tmp/fake-gh.log" | grep 'contents/' >/dev/null; then
  echo 'version files were read from different/unpinned revisions' >&2
  exit 1
fi
for file in config.toml mise.lock; do
  grep -q "contents/.config/mise/$file?ref=" "$tmp/fake-gh.log" ||
    { echo "shared template file not read: $file" >&2; exit 1; }
done
for mode in 403 429 500 network; do
  rm -rf "$tmp/fake-repo" && mkdir "$tmp/fake-repo"
  if GH_FAKE_MODE="$mode" arc_ci_runner_read_repository kube-ops "$tmp/fake-repo" >/dev/null; then
    echo "incomplete GitHub read $mode allowed inventory/pruning" >&2
    exit 1
  fi
done
if GH_FAKE_WORKFLOWS=500 arc_ci_runner_read_repository kube-ops "$tmp/fake-repo" >/dev/null; then
  echo 'unreadable workflow list allowed inventory/pruning' >&2
  exit 1
fi
# Workflow, script and Playwright pins read from GitHub reach the drift result.
: >"$tmp/fake-gh.log"
mkdir -p "$tmp/fake-pins" "$tmp/fake-image"
printf '[tools]\npython = "3.15.3"\n' >"$tmp/fake-image/mise.toml"
GH_FAKE_WORKFLOWS=ok arc_ci_runner_read_repository website "$tmp/fake-pins"
if grep -E 'README\.md|\.\./x\.yml' "$tmp/fake-gh.log" >/dev/null; then
  echo 'a file that is not a plain workflow name was read' >&2
  exit 1
fi
python3 -I "$script" --image-toml "$tmp/fake-image/mise.toml" --repo-dir "$tmp/fake-pins" --json >"$tmp/fake-pins.json"
python3 -I - "$tmp/fake-pins.json" <<'PY'
import json, sys

items = {(item["tool"], item["version"]) for item in json.load(open(sys.argv[1]))}
assert items == {("python", "3.15.9"), ("opentofu", "1.13.9"), ("playwright", "1.99.0")}, items
PY
echo 'GITHUB_CONTENT_READ_ERRORS=PASS fake_gh=404,403,429,500,network snapshot=pinned-sha'

actual="$(python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/repo" --repo-dir "$tmp/homelab" --repo-dir "$tmp/harness")"
python3 -I - "$actual" <<'PY'
import json, sys

items = {(item["tool"], item["version"]) for item in json.loads(sys.argv[1])}
assert items == {("python", "3.15.2"), ("ripgrep", "16.0.0")}, items
PY

mkdir -p "$tmp/playwright-source/scripts/visual" "$tmp/playwright-image"
printf '1.58.2\n' >"$tmp/playwright-source/scripts/visual/playwright-version.txt"
printf '[env]\nPLAYWRIGHT_VERSION = "1.57.0"\n' >"$tmp/playwright-image/mise.toml"
python3 -I "$script" --apply --image-toml "$tmp/playwright-image/mise.toml" --repo-dir "$tmp/playwright-source" >/dev/null
grep -qx 'PLAYWRIGHT_VERSION = "1.58.2"' "$tmp/playwright-image/mise.toml"
mkdir -p "$tmp/old-image"
printf '[tools]\n' >"$tmp/old-image/mise.toml"
printf 'ARG PLAYWRIGHT_VERSION=1.58.2\n' >"$tmp/old-image/Dockerfile"
old_playwright="$(python3 -I "$script" --image-toml "$tmp/old-image/mise.toml" --repo-dir "$tmp/playwright-source")"
[[ "$old_playwright" == '[]' ]]
printf '[env]\nPLAYWRIGHT_VERSION = "1.57.0"\n' >"$tmp/old-image/mise.toml"
old_playwright_missing="$(python3 -I "$script" --image-toml "$tmp/old-image/mise.toml" --repo-dir "$tmp/playwright-source")"
[[ "$old_playwright_missing" == '[{"tool": "playwright", "version": "1.58.2"}]' ]]

# Un elagage retire le bloc entier du lock, plateformes non visees par
# `mise lock --platform` comprises ; verify-install.py installe chaque entree.
mkdir -p "$tmp/stale-source" "$tmp/stale-image"
printf '[tools]\nuv = "0.14.0"\n' >"$tmp/stale-source/mise.toml"
printf '[tools]\nuv = ["0.13.5", "0.14.0"]\n' >"$tmp/stale-image/mise.toml"
cat >"$tmp/stale-image/mise.lock" <<'EOF'
[[tools.uv]]
version = "0.13.5"

[tools.uv."platforms.linux-x64-musl"]
checksum = "sha256:old"

[[tools.uv]]
version = "0.14.0"

[tools.uv."platforms.linux-x64-musl"]
checksum = "sha256:new"
EOF
python3 -I "$script" --apply --prune --image-toml "$tmp/stale-image/mise.toml" --repo-dir "$tmp/stale-source" >/dev/null
diff "$tmp/stale-image/mise.lock" - <<'EOF'
[[tools.uv]]
version = "0.14.0"

[tools.uv."platforms.linux-x64-musl"]
checksum = "sha256:new"
EOF

# Alias : mise.toml dit nodejs, le lock dit node. La version demandee reste, le
# bloc canonique de la version retiree part du lock.
mkdir -p "$tmp/alias-source" "$tmp/alias-image"
printf '[tools]\nnode = "24.22.3"\n' >"$tmp/alias-source/mise.toml"
printf '[tools]\nnodejs = ["24.22.3", "26.15.1"]\n' >"$tmp/alias-image/mise.toml"
printf '[[tools.node]]\nversion = "24.22.3"\n\n[[tools.node]]\nversion = "26.15.1"\n' >"$tmp/alias-image/mise.lock"
python3 -I "$script" --apply --prune --image-toml "$tmp/alias-image/mise.toml" --repo-dir "$tmp/alias-source" >/dev/null
grep -qx 'nodejs = "24.22.3"' "$tmp/alias-image/mise.toml"
diff "$tmp/alias-image/mise.lock" - <<'EOF'
[[tools.node]]
version = "24.22.3"

EOF

# Real execution pins from workflows/scripts are deduplicated against root locks.
# uv's app-created Python environment is intentionally not promoted as a shared
# image runtime; uv itself remains a shared mise-managed tool.
mkdir -p "$tmp/executed/scripts/agent-iac.sh.dummy" "$tmp/executed/workflows" "$tmp/executed/scripts/visual" "$tmp/executed-image"
printf '[tools]\n' >"$tmp/executed-image/mise.toml"
cat >"$tmp/executed/workflows/ci.yml" <<'EOF'
with:
  node-version: 26.13.1
  python-version: 3.15.3
  terraform_version: "1.17.3"
run: uv venv --python 3.14
EOF
cat >"$tmp/executed/scripts/agent-iac.sh" <<'EOF'
case "$engine:$root_name" in
  opentofu:*)
    tool=tofu
    version=1.13.1
    ;;
  terraform:stripe)
    tool=terraform
    version=1.17.1
    ;;
  terraform:*)
    tool=terraform
    version=1.12.2
    ;;
esac
EOF
printf '1.58.2\n' >"$tmp/executed/scripts/visual/playwright-version.txt"
cat >"$tmp/executed/mise.lock" <<'EOF'
[[tools.uv]]
version = "0.13.5"
EOF
executed="$(python3 -I "$script" --image-toml "$tmp/executed-image/mise.toml" --repo-dir "$tmp/executed")"
python3 -I - "$executed" <<'PY'
import json, sys
items = {(item["tool"], item["version"]) for item in json.loads(sys.argv[1])}
assert items == {
    ("node", "26.13.1"), ("python", "3.15.3"), ("terraform", "1.17.3"),
    ("opentofu", "1.13.1"), ("terraform", "1.17.1"),
    ("terraform", "1.12.2"), ("playwright", "1.58.2"), ("uv", "0.13.5"),
}, items
assert ("python", "3.14.0") not in items
PY
mkdir -p "$tmp/mismatch"
cat >"$tmp/mismatch/mise.toml" <<'EOF'
[tools]
node = "26.13.1"
EOF
cat >"$tmp/mismatch/mise.lock" <<'EOF'
[[tools.node]]
version = "26.12.0"
EOF
printf '{"node":[{"version":"26.13.1"}]}\n' >"$tmp/image/tools.json"
if python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/mismatch" >"$tmp/mismatch.out" 2>&1; then
  echo 'mise.toml/lock mismatch was not rejected' >&2
  exit 1
fi
grep -q 'mise.toml/lock divergent' "$tmp/mismatch.out"
if ! python3 -I "$script" --local "$tmp/mismatch" --manifest "$tmp/image/tools.json" >"$tmp/local-mismatch.out" 2>&1; then
  echo 'local mode must remain fail-open on mise.toml/lock mismatch' >&2
  exit 1
fi
grep -q 'drift: ignore (mise.toml/lock divergent' "$tmp/local-mismatch.out"
# An arm closed by `;;` at the end of a line must not lend its engine to the next
# arm's version; the last arm may have no `;;`.
mkdir -p "$tmp/arms/scripts"
cat >"$tmp/arms/scripts/agent-iac.sh" <<'EOF'
case "$engine:$root_name" in
  opentofu:legacy)
    tool=tofu
    version="$LEGACY" ;;
  terraform:*)
    tool=terraform
    version=1.12.2
    ;;
  terraform:last)
    tool=terraform
    version=1.17.1
esac
EOF
arms="$(python3 -I "$script" --image-toml "$tmp/executed-image/mise.toml" --repo-dir "$tmp/arms")"
test "$arms" = '[{"tool": "terraform", "version": "1.12.2"}, {"tool": "terraform", "version": "1.17.1"}]' ||
  { echo "agent-iac arms: $arms" >&2; exit 1; }
# The shared template lives in .config/mise. A tool declared at the root replaces
# the template's version, so the replaced version is not a requirement.
mkdir -p "$tmp/template/.config/mise"
printf '[tools]\nruff = "0.8.6"\n' >"$tmp/template/mise.toml"
printf '[[tools.ruff]]\nversion = "0.8.6"\n' >"$tmp/template/mise.lock"
printf '[tools]\nruff = "0.17.8"\npython = "3.15.2"\n' >"$tmp/template/.config/mise/config.toml"
printf '[[tools.ruff]]\nversion = "0.17.8"\n[[tools.python]]\nversion = "3.15.2"\n' >"$tmp/template/.config/mise/mise.lock"
template="$(python3 -I "$script" --image-toml "$tmp/executed-image/mise.toml" --repo-dir "$tmp/template")"
test "$template" = '[{"tool": "python", "version": "3.15.2"}, {"tool": "ruff", "version": "0.8.6"}]' ||
  { echo "shared template: $template" >&2; exit 1; }
# --prune keeps an image version that only the template still asks for.
printf '[tools]\npython = ["3.15.2", "3.12.13"]\n' >"$tmp/template/image.toml"
python3 -I "$script" --apply --prune --image-toml "$tmp/template/image.toml" --repo-dir "$tmp/template" >/dev/null 2>&1
grep -qx 'python = "3.15.2"' "$tmp/template/image.toml"
printf '[[tools.python]]\nversion = "3.12.13"\n' >"$tmp/template/.config/mise/mise.lock"
if python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/template" >/dev/null 2>&1; then
  echo 'template config/lock mismatch was not rejected' >&2
  exit 1
fi
# Two lock keys with the same short name (pnpm, npm:pnpm) are both legitimate.
mkdir -p "$tmp/shortname"
printf '[tools]\n"npm:pnpm" = "10.34.9"\npnpm = "10.34.10"\n' >"$tmp/shortname/mise.toml"
printf '[[tools."npm:pnpm"]]\nversion = "10.34.9"\n[[tools.pnpm]]\nversion = "10.34.10"\n' >"$tmp/shortname/mise.lock"
python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/shortname" >/dev/null
# mise aliases (nodejs, tofu) lock under the canonical name.
mkdir -p "$tmp/alias"
printf '[tools]\nnodejs = "26.13.1"\ntofu = "1.13.1"\n' >"$tmp/alias/mise.toml"
printf '[[tools.node]]\nversion = "26.13.1"\n[[tools.opentofu]]\nversion = "1.13.1"\n' >"$tmp/alias/mise.lock"
python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/alias" >/dev/null
# Quoted tool= and version= in agent-iac.sh are the same pins.
mkdir -p "$tmp/quoted/scripts"
cat >"$tmp/quoted/scripts/agent-iac.sh" <<'SH'
case x in
  opentofu:*)
    tool="tofu"
    version="1.13.1"
    ;;
  terraform:*)
    tool='terraform'
    version='1.12.2'
    ;;
esac
SH
quoted="$(python3 -I "$script" --image-toml "$tmp/executed-image/mise.toml" --repo-dir "$tmp/quoted")"
test "$quoted" = '[{"tool": "opentofu", "version": "1.13.1"}, {"tool": "terraform", "version": "1.12.2"}]' ||
  { echo "quoted agent-iac pins: $quoted" >&2; exit 1; }
# Text inside a `run: |` block is not a workflow input; `engine:` may open a list item.
mkdir -p "$tmp/context/workflows"
cat >"$tmp/context/workflows/ci.yml" <<'YML'
steps:
  - run: |
      cat >x.yml <<X
      python-version: 3.14.0

      X
  - with:
      node-version: 26.13.1
include:
  - engine: opentofu
    terraform_version: "1.13.1"
  - root: b
    terraform_version: "1.12.2"
    engine: terraform
  - root: a
    terraform_version: "1.17.3"
  - engine: opentofu
YML
context="$(python3 -I "$script" --image-toml "$tmp/executed-image/mise.toml" --repo-dir "$tmp/context")"
test "$context" = '[{"tool": "node", "version": "26.13.1"}, {"tool": "opentofu", "version": "1.13.1"}, {"tool": "terraform", "version": "1.12.2"}, {"tool": "terraform", "version": "1.17.3"}]' ||
  { echo "workflow context: $context" >&2; exit 1; }
echo 'EXECUTED_TOOL_PINS=PASS workflow=deduplicated script-exceptions=retained app-python=excluded playwright=tracked uv=shared'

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

# packageManager est le pnpm execute (PLT-705) : un mise.toml en avance ne le retire pas,
# et une seule version reste une chaine, lue telle quelle par le Dockerfile.
mkdir -p "$tmp/web" "$tmp/web-image"
printf '{"packageManager":"pnpm@10.17.1+sha512.abc"}\n' >"$tmp/web/package.json"
printf '[tools]\n"npm:pnpm" = "10.34.9"\n' >"$tmp/web/mise.toml"
printf '[tools]\n"npm:pnpm" = "10.17.1"\n' >"$tmp/web-image/mise.toml"
python3 -I "$script" --apply --prune --image-toml "$tmp/web-image/mise.toml" --repo-dir "$tmp/web" >/dev/null
grep -qx '"npm:pnpm" = \["10.17.1", "10.34.9"\]' "$tmp/web-image/mise.toml"
# Le controle du Dockerfile lit les deux formes et attend la premiere version (celle que mise lie).
read_pnpm="$(grep -oE "sed -n 's/\^\"npm:pnpm\"[^']*'" "$root/images/arc-ci-runner/Dockerfile")"
[[ -n "$read_pnpm" ]]
[[ "$(eval "$read_pnpm \"$tmp/web-image/mise.toml\"")" == 10.17.1 ]]
printf '"npm:pnpm" = "10.34.9"\n' >"$tmp/pnpm-scalar.toml"
[[ "$(eval "$read_pnpm \"$tmp/pnpm-scalar.toml\"")" == 10.34.9 ]]
printf '{"packageManager":"pnpm@10.34.9"}\n' >"$tmp/web/package.json"
python3 -I "$script" --apply --prune --image-toml "$tmp/web-image/mise.toml" --repo-dir "$tmp/web" >/dev/null
grep -qx '"npm:pnpm" = "10.34.9"' "$tmp/web-image/mise.toml"
# Sans version a retirer, aucune reecriture : sinon le workflow voit une derive.
printf '[tools]\n"npm:pnpm" = ["10.34.9"]\n' >"$tmp/web-image/mise.toml"
python3 -I "$script" --apply --prune --image-toml "$tmp/web-image/mise.toml" --repo-dir "$tmp/web" >/dev/null
grep -qx '"npm:pnpm" = \["10.34.9"\]' "$tmp/web-image/mise.toml"

# A tool unknown to the image is reported, never added, and does not block the
# other updates.
cat >"$tmp/unrecognized/mise.toml" <<'EOF'
[tools]
not-a-real-tool = "1.11.0"
EOF
cat >"$tmp/unrecognized/mise.lock" <<'EOF'
[[tools.not-a-real-tool]]
version = "1.11.0"
[[tools.ripgrep]]
version = "16.0.0"
EOF
printf 'ripgrep = "16.0.0"\n' >>"$tmp/unrecognized/mise.toml"
unknown="$(python3 -I "$script" --image-toml "$tmp/image/mise.toml" --repo-dir "$tmp/unrecognized")"
python3 -I - "$unknown" <<'PY'
import json, sys

items = json.loads(sys.argv[1])
assert {"tool": "not-a-real-tool", "version": "1.11.0"} in items, items
PY
printf '[tools]\nripgrep = "14.1.1"\n' >"$tmp/skip-image.toml"
applied="$(python3 -I "$script" --apply --image-toml "$tmp/skip-image.toml" --repo-dir "$tmp/unrecognized" 2>"$tmp/unknown.out")"
test "$applied" = '[{"tool": "ripgrep", "version": "16.0.0"}]'
grep -q 'ARC_DRIFT_HORS_IMAGE.*not-a-real-tool 1.11.0' "$tmp/unknown.out"
grep -qx 'ripgrep = \["14.1.1", "16.0.0"\]' "$tmp/skip-image.toml"
if grep -q not-a-real-tool "$tmp/skip-image.toml"; then
  echo "drift added an unsupported image tool" >&2
  exit 1
fi

# The shared IaC workflow passes `terraform_version` for both engines.
mkdir -p "$tmp/engines/workflows"
cat >"$tmp/engines/workflows/plan.yml" <<'EOF'
jobs:
  tofu:
    with:
      root: terraform/a
      engine: opentofu
      terraform_version: "1.13.1"
  tofu-after:
    with:
      terraform_version: "1.13.2"
      # comment between siblings
      engine: opentofu
  terraform:
    with:
      engine: terraform
      terraform_version: "1.12.2"
  setup:
    with:
      terraform_version: "1.17.3"
EOF
engines="$(python3 -I "$script" --image-toml "$tmp/skip-image.toml" --repo-dir "$tmp/engines")"
test "$engines" = '[{"tool": "opentofu", "version": "1.13.1"}, {"tool": "opentofu", "version": "1.13.2"}, {"tool": "terraform", "version": "1.12.2"}, {"tool": "terraform", "version": "1.17.3"}]'
echo 'UNSUPPORTED_TOOL_AND_ENGINE=PASS skipped=reported engine=honoured' 

python3 -I - "$root" <<'PY'
import os, re, subprocess, sys, tempfile, textwrap, tomllib
from pathlib import Path

root = Path(sys.argv[1])
workflow = (root / ".github/workflows/arc-ci-runner-drift.yaml").read_text()
assert 'arc_ci_runner_read_repository "$repo" "$d"' in workflow
assert 'all=0' in workflow and 'continue' in workflow
reader = (root / "images/arc-ci-runner/gh-api.sh").read_text()
assert 'contents/$file?ref=$commit' in reader
assert 'status" != 404' in reader
assert '--changed-tools' in workflow and 'mise lock --platform linux-x64,linux-arm64 "${lock_tools[@]}"' in workflow
# The only mise pin of this workflow is on its jdx/mise-action step, and Renovate
# moves it there: one step, one `version:`, one exact release (no range, `latest`).
steps = re.findall(r"(?m)^      - uses: jdx/mise-action@[0-9a-f]{40} # v[0-9.]+\n(?:        if: .*\n)?        with:\n          version: (.*)$", workflow)
pins = re.findall(r"(?m)^[ \t]*version:[ \t]*(.*)$", workflow)
assert workflow.count("jdx/mise-action@") == 1 and pins == steps and len(steps) == 1, (pins, steps)
assert re.fullmatch(r"20\d\d\.\d{1,2}\.\d+", steps[0]), steps
dockerfile = (root / "images/arc-ci-runner/Dockerfile").read_text()
e2e_workflow = (root / ".github/workflows/e2e-static.yaml").read_text()
assert "contents: read" in workflow
assert "\n  pull-requests: write" not in workflow
assert "permission-pull-requests: write" in workflow
assert "git push --force" not in workflow
assert "persist-credentials: false" in workflow
assert "publish-drift-pr.sh" in workflow
# PLT-442 : --local lit l'image deployee, sur le scale set sans jeton et sans secret.
local_job = re.split(r"(?m)^  [A-Za-z0-9_-]+:\s*$", workflow.split("\n  local:\n", 1)[1])[0]
assert "runs-on: kube-ops-pr-ci-arc" in local_job
assert "secrets." not in local_job and "permissions:" not in local_job
assert not re.search(r"(?m)^\s*(?:- )?['\"]?(?:if|continue-on-error)['\"]?\s*:", local_job), "the local job must always run and be able to fail"
# Run the real block: only the two image paths are replaced.
assert local_job.count("run:") == 1 and "        shell: bash\n        run: |\n" in local_job
block = textwrap.dedent(local_job.split("        run: |\n", 1)[1])
real = (root / "images/arc-ci-runner/drift.py").read_text()
tools = '{"node": [{"version": "26.13.1"}]}'
cases = (
    ("no-drift", "", tools, True),
    ("drift", "print('- vale 3.32.0: outil telecharge')", tools, False),
    ("ignored", "print('drift: ignore (x)')", tools, False),
    ("crash", "raise SystemExit(3)", tools, False),
    ("real-empty-manifest", real, "{}", False),
    ("real-unreadable-manifest", real, "", False),
)
with tempfile.TemporaryDirectory() as directory:
    fake, manifest = Path(directory, "drift.py"), Path(directory, "tools.json")
    for path, replacement in (("/usr/local/share/arc-ci-runner/drift.py", fake), ("/etc/arc-ci-runner/tools.json", manifest)):
        assert block.count(path) == 1, path
        block = block.replace(path, str(replacement))
    env = {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}
    for case, script, content, green in cases:
        fake.write_text(script)
        manifest.write_text(content)
        run = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", block], cwd=root, env=env, capture_output=True, text=True)
        detail = (case, run.returncode, run.stdout, run.stderr)
        assert (run.returncode == 0) == green, detail
        assert ("::error title=ARC_DRIFT_LOCAL::" in run.stdout) != green, detail
        assert ("ARC_DRIFT_LOCAL=PASS aucune derive, depot compare aux 1 outils" in run.stdout) == green, detail
print("LOCAL_JOB_BLOCK=PASS no-drift=green drift,ignored,crash,empty-manifest,unreadable-manifest=red")
assert "kubectl talosctl vale ruff; do" in dockerfile
assert 'expected_ruff="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- ruff --version)"' in dockerfile
assert 'test "$(ruff --version)" = "$expected_ruff"' in dockerfile
assert 'expected_prek="$(MISE_OFFLINE=1 MISE_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false mise exec -- prek --version)"' in dockerfile
assert 'test "$(prek --version)" = "$expected_prek"' in dockerfile
assert "runs-on: ubuntu-latest" in e2e_workflow and "node-version-file: .nvmrc" in e2e_workflow
assert "arc" not in "".join(re.findall(r"runs-on:.*", e2e_workflow)) and "secrets." not in e2e_workflow

declared = tomllib.loads((root / "images/arc-ci-runner/mise.toml").read_text())["tools"]["prek"]
declared_versions = declared if isinstance(declared, list) else [declared]
locked_entries = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())["tools"]["prek"]
locked_by_version = {entry["version"]: entry for entry in locked_entries}
assert set(declared_versions) == set(locked_by_version), (declared_versions, list(locked_by_version))
gh_entries = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())["tools"]["gh"]
assert [entry["version"] for entry in gh_entries] == ["2.108.0"], gh_entries
# Several [[tools.X]] blocks are the mise format for several versions, kept during
# the transition: each declared version is locked exactly once, nothing else.
image_tools = tomllib.loads((root / "images/arc-ci-runner/mise.toml").read_text())["tools"]
image_lock = tomllib.loads((root / "images/arc-ci-runner/mise.lock").read_text())["tools"]
for tool in ("gh", "node", "npm:pnpm"):
    locked = [entry["version"] for entry in image_lock[tool]]
    assert sorted(image_tools[tool]) == sorted(locked), (tool, image_tools[tool], locked)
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
# PLT-929 : l image runner ARC doit installer les versions que le depot declare.
# La couverture des locks ne le voit pas : le lock de l image peut porter une
# version que son mise.toml ne declare pas, et l outil manque alors sur le runner.
image_declared = tomllib.loads((root / "images/arc-ci-runner/mise.toml").read_text())["tools"]
repo_declared = tomllib.loads((root / "mise.toml").read_text())["tools"]
for tool, versions in repo_declared.items():
    if tool not in image_declared:
        continue
    wanted = versions if isinstance(versions, list) else [versions]
    have = image_declared[tool]
    have = have if isinstance(have, list) else [have]
    missing = [version for version in wanted if version not in have]
    assert not missing, (tool, missing, have)
# PLT-929 : le hook pre-commit vale et le pin mise du depot avancent ensemble.
# Le hook lit une version que le depot n execute pas : meme outil, deux versions.
precommit = (root / ".pre-commit-config.yaml").read_text()
hook = re.search(r"(?m)- repo: https://github\.com/errata-ai/vale\n\s*rev:\s*v?([0-9][0-9.]*)", precommit)
assert hook, "hook vale absent de .pre-commit-config.yaml"
vale_pin = repo_declared.get("vale")
assert vale_pin, "vale absent du mise.toml du depot"
vale_pin = vale_pin if isinstance(vale_pin, list) else [vale_pin]
assert hook.group(1) in vale_pin, (hook.group(1), vale_pin)
assert repo_versions <= image_versions, sorted(repo_versions - image_versions)
print(f"IMAGE_LOCK_COVERAGE=PASS kube_ops={len(repo_versions)} image={len(image_versions)}")
node_versions = [item["version"] for item in lock["tools"]["node"]]
assert node_versions == ["26.15.1"], node_versions
assert (root / ".nvmrc").read_text().strip() == node_versions[0]

arc_node_jobs = (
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
assert ("e2e-static.yaml", "validate-e2e") in hosted_jobs
PY

echo 'ARC_CI_RUNNER_DRIFT=PASS'
