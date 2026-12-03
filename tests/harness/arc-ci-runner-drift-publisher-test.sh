#!/usr/bin/env bash
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/work/images/arc-ci-runner"
git init --bare "$tmp/remote.git" >/dev/null
git -C "$tmp/work" init -b main >/dev/null
git -C "$tmp/work" config user.name test
git -C "$tmp/work" config user.email test@example.invalid
printf 'python = "3.12.1"\n' > "$tmp/work/images/arc-ci-runner/mise.toml"
printf 'lock = 1\n' > "$tmp/work/images/arc-ci-runner/mise.lock"
git -C "$tmp/work" add .
git -C "$tmp/work" commit -m base >/dev/null
git -C "$tmp/work" remote add origin "$tmp/remote.git"
git -C "$tmp/work" push -u origin main >/dev/null 2>&1
printf 'python = "3.12.2"\n' > "$tmp/work/images/arc-ci-runner/mise.toml"

cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  'auth setup-git') exit 0 ;;
  *'pr list'*'--state all'*)
    if [[ -f "$GH_PR_STATE" ]]; then printf '[{"number":17,"state":"OPEN","url":"https://example.invalid/pr/17"}]\n'; else printf '[]\n'; fi
    ;;
  *'pr create'*) touch "$GH_PR_STATE"; printf 'https://example.invalid/pr/17\n' ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"
export RUNNER_TEMP="$tmp/artifacts"
export GITHUB_OUTPUT="$tmp/output"
export GITHUB_STEP_SUMMARY="$tmp/summary"
export GH_PR_STATE="$tmp/pr-state"

# Without a dedicated publisher, preserve the patch and make no remote write.
(cd "$tmp/work" && env -u PUBLISH_TOKEN GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh")
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
test "$(git --git-dir="$tmp/remote.git" for-each-ref --format='%(refname)' refs/heads | wc -l | tr -d ' ')" = 1
grep -q '^status=artifact-only$' "$GITHUB_OUTPUT"

# With the dedicated token, publish a content-addressed branch and one PR.
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh")
test -f "$GH_PR_STATE"
branch="$(git --git-dir="$tmp/remote.git" for-each-ref --format='%(refname:short)' refs/heads/codex/arc-ci-runner-drift-*)"
test -n "$branch"
grep -q '^status=created$' "$GITHUB_OUTPUT"

# Repeated identical drift from a fresh main checkout reuses the open PR.
git -C "$tmp/work" switch main >/dev/null
printf 'python = "3.12.2"\n' > "$tmp/work/images/arc-ci-runner/mise.toml"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh")
grep -q '^status=existing$' "$GITHUB_OUTPUT"

workflow="$root/.github/workflows/arc-ci-runner-drift.yaml"
if grep -Eq 'git push .*--force|^  pull-requests: write$' "$workflow"; then exit 1; fi
grep -q 'contents: read' "$workflow"
grep -q 'permission-pull-requests: write' "$workflow"
grep -q 'actions/upload-artifact@' "$workflow"
printf 'ARC_DRIFT_PUBLISHER=PASS artifact_only=PASS app_token=PASS dedupe=PASS force_push=absent\n'
