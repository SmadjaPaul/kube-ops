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
real_git="$(command -v git)"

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

# Prepare before any publisher authentication. This is the artifact retained if
# the App-token action itself fails and all later success()-guarded steps skip.
(cd "$tmp/work" && GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" prepare)
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
test -s "$RUNNER_TEMP/arc-ci-runner-drift.paths"
test "$(git --git-dir="$tmp/remote.git" for-each-ref --format='%(refname)' refs/heads | wc -l | tr -d ' ')" = 1
grep -q '^status=prepared$' "$GITHUB_OUTPUT"

# The protected publisher starts from a clean checkout and replays the patch.
git -C "$tmp/work" restore --source HEAD --staged --worktree images/arc-ci-runner/mise.toml
(cd "$tmp/work" && env -u PUBLISH_TOKEN bash "$root/images/arc-ci-runner/publish-drift-pr.sh" restore)
grep -q '^status=restored$' "$GITHUB_OUTPUT"
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && env -u PUBLISH_TOKEN GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=artifact-only$' "$GITHUB_OUTPUT"

# With the dedicated token, publish a content-addressed branch and one PR.
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=created$' "$GITHUB_OUTPUT"
test -f "$GH_PR_STATE"
branch="$(git --git-dir="$tmp/remote.git" for-each-ref --format='%(refname:short)' refs/heads/codex/arc-ci-runner-drift-*)"
test -n "$branch"

# Repeated identical drift from a fresh main checkout reuses the open PR.
git -C "$tmp/work" switch main >/dev/null
printf 'python = "3.12.2"\n' > "$tmp/work/images/arc-ci-runner/mise.toml"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" prepare)
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=existing$' "$GITHUB_OUTPUT"

# Race: the remote branch appears while push is being attempted. Its two lock
# files match the patch but an extra human file must make recovery fail closed.
rm -f "$GH_PR_STATE"
printf 'lock = 2\n' > "$tmp/work/images/arc-ci-runner/mise.lock"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" prepare)
mkdir -p "$tmp/race-bin"
cat > "$tmp/race-bin/git" <<'RACE_GIT'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${DRIFT_FAKE_RACE:-}" == 1 && "${1:-}" == push ]]; then
  branch="${!#}"
  competitor="$RACE_DIR/competitor"
  "$REAL_GIT" clone "$RACE_REMOTE" "$competitor" >/dev/null 2>&1
  "$REAL_GIT" -C "$competitor" switch --create "$branch" origin/main >/dev/null
  printf 'python = "3.12.2"\n' > "$competitor/images/arc-ci-runner/mise.toml"
  printf 'lock = 2\n' > "$competitor/images/arc-ci-runner/mise.lock"
  printf 'human work\n' > "$competitor/unexpected.txt"
  "$REAL_GIT" -C "$competitor" add images/arc-ci-runner/mise.toml images/arc-ci-runner/mise.lock unexpected.txt
  "$REAL_GIT" -C "$competitor" -c user.name=human -c user.email=human@example.invalid commit -m concurrent-human-change >/dev/null
  "$REAL_GIT" -C "$competitor" push origin "$branch" >/dev/null 2>&1
  exit 1
fi
exec "$REAL_GIT" "$@"
RACE_GIT
chmod +x "$tmp/race-bin/git"
export REAL_GIT="$real_git"
export RACE_REMOTE="$tmp/remote.git"
export RACE_DIR="$tmp"
(cd "$tmp/work" && PATH="$tmp/race-bin:$PATH" DRIFT_FAKE_RACE=1 PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
grep -q '^status=branch-collision$' "$GITHUB_OUTPUT"
test ! -e "$GH_PR_STATE"

workflow="$root/.github/workflows/arc-ci-runner-drift.yaml"
if grep -Eq 'git push .*--force|^  pull-requests: write$' "$workflow"; then exit 1; fi
grep -q 'contents: read' "$workflow"
grep -q 'permission-pull-requests: write' "$workflow"
grep -q 'actions/upload-artifact@' "$workflow"
python3 - "$workflow" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert text.index("Prepare drift patch before publisher authentication") < text.index("Check dedicated publisher configuration") < text.index("Create narrowly scoped publisher token")
assert "if: always() && steps.apply.outputs.changed == 'true'" in text
assert "publish-drift-pr.sh prepare" in text and "publish-drift-pr.sh publish" in text
trusted = "github.ref == 'refs/heads/main' && github.repository == 'SmadjaPaul/kube-ops'"
drift, publisher = text.split("\n  publish:\n", 1)
assert trusted in publisher and trusted not in drift
assert "ARC_DRIFT_PUBLISHER_PRIVATE_KEY" not in drift
assert "environment: arc-drift-publisher" in publisher
assert "actions/download-artifact@" in publisher
assert publisher.index("publish-drift-pr.sh restore") < publisher.index("Create narrowly scoped publisher token")
assert 'git rev-parse origin/main' in publisher
assert "if: steps.baseline.outputs.current == 'true'" in publisher
def trusted_context(ref, repository):
    return ref == "refs/heads/main" and repository == "SmadjaPaul/kube-ops"
assert trusted_context("refs/heads/main", "SmadjaPaul/kube-ops")
assert not trusted_context("refs/heads/codex/untrusted-dispatch", "SmadjaPaul/kube-ops")
assert not trusted_context("refs/heads/main", "attacker/fork")
PY
printf 'ARC_DRIFT_PUBLISHER=PASS prepare_before_auth=PASS artifact_after_token_failure=PASS strict_push_race=PASS dedupe=PASS trusted_manual_context=PASS force_push=absent\n'
grep -q 'python = "3.12.2"' "$tmp/work/images/arc-ci-runner/mise.toml"
# Reject unexpected paths even if the declared path list looks legitimate.
cp "$RUNNER_TEMP/arc-ci-runner-drift.patch" "$tmp/good.patch"
printf 'unexpected\n' >"$tmp/work/extra.txt"
git -C "$tmp/work" add extra.txt
git -C "$tmp/work" diff --binary HEAD >"$RUNNER_TEMP/arc-ci-runner-drift.patch"
git -C "$tmp/work" restore --source HEAD --staged --worktree images/arc-ci-runner/mise.toml
git -C "$tmp/work" rm -f extra.txt >/dev/null
if (cd "$tmp/work" && env -u PUBLISH_TOKEN bash "$root/images/arc-ci-runner/publish-drift-pr.sh" restore); then
  echo "unexpected path accepted" >&2; exit 1
fi
git -C "$tmp/work" switch --discard-changes main >/dev/null
git -C "$tmp/work" rm -f extra.txt >/dev/null 2>&1 || true
cp "$tmp/good.patch" "$RUNNER_TEMP/arc-ci-runner-drift.patch"
(cd "$tmp/work" && env -u PUBLISH_TOKEN bash "$root/images/arc-ci-runner/publish-drift-pr.sh" restore)
# Simulate publisher-token creation failing: the already-created patch remains.
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && env -u PUBLISH_TOKEN GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=artifact-only$' "$GITHUB_OUTPUT"

# With a token, the collided branch remains fail-closed; do not overwrite it.
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=branch-collision$' "$GITHUB_OUTPUT"
test ! -e "$GH_PR_STATE"
branch="$(git --git-dir="$tmp/remote.git" for-each-ref --format='%(refname:short)' refs/heads/codex/arc-ci-runner-drift-*)"
test -n "$branch"

# Repeated identical drift from a fresh main checkout reuses the open PR.
git -C "$tmp/work" switch --discard-changes main >/dev/null
touch "$GH_PR_STATE"
printf 'python = "3.12.2"\n' > "$tmp/work/images/arc-ci-runner/mise.toml"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" prepare)
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
grep -q '^status=existing$' "$GITHUB_OUTPUT"

# Race: the remote branch appears while push is being attempted. Its two lock
# files match the patch but an extra human file must make recovery fail closed.
rm -f "$GH_PR_STATE"
printf 'lock = 2\n' > "$tmp/work/images/arc-ci-runner/mise.lock"
: > "$GITHUB_OUTPUT"
(cd "$tmp/work" && GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" prepare)
mkdir -p "$tmp/race-bin"
cat > "$tmp/race-bin/git" <<'RACE_GIT'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${DRIFT_FAKE_RACE:-}" == 1 && "${1:-}" == push ]]; then
  branch="${!#}"
  competitor="$RACE_DIR/competitor"
  "$REAL_GIT" clone "$RACE_REMOTE" "$competitor" >/dev/null 2>&1
  "$REAL_GIT" -C "$competitor" switch --create "$branch" origin/main >/dev/null
  printf 'python = "3.12.2"\n' > "$competitor/images/arc-ci-runner/mise.toml"
  printf 'lock = 2\n' > "$competitor/images/arc-ci-runner/mise.lock"
  printf 'human work\n' > "$competitor/unexpected.txt"
  "$REAL_GIT" -C "$competitor" add images/arc-ci-runner/mise.toml images/arc-ci-runner/mise.lock unexpected.txt
  "$REAL_GIT" -C "$competitor" -c user.name=human -c user.email=human@example.invalid commit -m concurrent-human-change >/dev/null
  "$REAL_GIT" -C "$competitor" push origin "$branch" >/dev/null 2>&1
  exit 1
fi
exec "$REAL_GIT" "$@"
RACE_GIT
chmod +x "$tmp/race-bin/git"
export REAL_GIT="$real_git"
export RACE_REMOTE="$tmp/remote.git"
export RACE_DIR="$tmp"
(cd "$tmp/work" && PATH="$tmp/race-bin:$PATH" DRIFT_FAKE_RACE=1 PUBLISH_TOKEN=fake GITHUB_REPOSITORY=SmadjaPaul/kube-ops bash "$root/images/arc-ci-runner/publish-drift-pr.sh" publish)
test -s "$RUNNER_TEMP/arc-ci-runner-drift.patch"
grep -q '^status=branch-collision$' "$GITHUB_OUTPUT"
test ! -e "$GH_PR_STATE"

workflow="$root/.github/workflows/arc-ci-runner-drift.yaml"
if grep -Eq 'git push .*--force|^  pull-requests: write$' "$workflow"; then exit 1; fi
grep -q 'contents: read' "$workflow"
grep -q 'permission-pull-requests: write' "$workflow"
grep -q 'actions/upload-artifact@' "$workflow"
python3 - "$workflow" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
assert text.index("Prepare drift patch before publisher authentication") < text.index("Check dedicated publisher configuration") < text.index("Create narrowly scoped publisher token")
assert "if: always() && steps.apply.outputs.changed == 'true'" in text
assert "publish-drift-pr.sh prepare" in text and "publish-drift-pr.sh publish" in text
trusted = "github.ref == 'refs/heads/main' && github.repository == 'SmadjaPaul/kube-ops'"
publisher = text.split("\n  publish:\n", 1)[1]
assert text.count(trusted) == 1 and trusted in publisher, "publisher job must be restricted to trusted main"
def trusted_context(ref, repository):
    return ref == "refs/heads/main" and repository == "SmadjaPaul/kube-ops"
assert trusted_context("refs/heads/main", "SmadjaPaul/kube-ops")
assert not trusted_context("refs/heads/codex/untrusted-dispatch", "SmadjaPaul/kube-ops")
assert not trusted_context("refs/heads/main", "attacker/fork")
PY
printf 'ARC_DRIFT_PUBLISHER=PASS prepare_before_auth=PASS artifact_after_token_failure=PASS strict_push_race=PASS dedupe=PASS trusted_manual_context=PASS force_push=absent\n'
