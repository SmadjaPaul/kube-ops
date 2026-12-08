#!/usr/bin/env bash
# Contract test of scripts/post-merge-revert.sh (PLT-398): the revert COMMIT carries the trailer
# `Post-merge-revert-of: <sha>` (the loop guards read the commit on main, not the PR body). Throwaway repo,
# bare origin and fake gh: no network, no write in the repository.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/post-merge-revert-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
git init -q --bare -b main "$tmp/origin.git"
git clone -q "$tmp/origin.git" "$tmp/w" 2>/dev/null; cd "$tmp/w"
git config user.email t@t; git config user.name t; git checkout -q -b main
mkdir scripts; cp "$repo_root/scripts/post-merge-revert.sh" scripts/
echo a >f; git add -A; git commit -qm "chore: base"; git push -q origin main
echo b >>f; git commit -qam "feat(media): break it"; sha=$(git rev-parse HEAD); git push -q origin main
git fetch -q origin
cat >"$tmp/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/gh.log"
case "$1 $2" in
  "pr list") exit 0 ;;
  "api -X") [[ -z ${FX_MERGE_ERR:-} ]] || { echo "$FX_MERGE_ERR" >&2; exit 1; }; echo "$(printf 'e%.0s' {1..40})" ;;
  "api repos/{owner}/{repo}/pulls/"*) echo "${FX_BASE:-main}" ;;
  "api repos/{owner}/{repo}/compare/"*) echo "${FX_STATUS:-ahead}" ;;
  "pr create") echo "https://example.test/pull/1" ;;
esac
exit 0
SH
chmod +x "$tmp/gh"
out=$(GH_BIN="$tmp/gh" bash scripts/post-merge-revert.sh "$sha" --reason deploy_unhealthy 2>&1) || { echo "FAIL: revert script"; echo "$out"; exit 1; }
[[ $out == *"REVERT_PR=https://example.test/pull/1"* ]] || { echo "FAIL: no PR url"; echo "$out"; exit 1; }
branch="claude/post-merge-revert-${sha:0:12}"
msg=$(git -C "$tmp/origin.git" log -1 --format=%B "$branch")
grep -qx "Post-merge-revert-of: $sha" <<<"$msg" || { echo "FAIL: revert commit lacks the trailer"; echo "$msg"; exit 1; }
[[ $(git -C "$tmp/origin.git" log -1 --format=%s "$branch") == Revert* ]] || { echo "FAIL: subject of the revert commit changed"; exit 1; }
[[ $(git -C "$tmp/origin.git" show "$branch:f") == a ]] || { echo "FAIL: file not reverted"; exit 1; }
git -C "$tmp/origin.git" log "$branch" --grep="Post-merge-revert-of: $sha" --format=%H -n1 | grep -q . || { echo "FAIL: post-merge-verify grep does not match"; exit 1; }
# PLT-694: no auto-merge; the merge is pinned with `sha` on the pushed commit and keeps the loop trailer.
head=$(git -C "$tmp/origin.git" rev-parse "$branch")
[[ $out == *"REVERT_HEAD=$head"* ]] || { echo "FAIL: head of the revert not reported"; echo "$out"; exit 1; }
if grep -q -- '--auto' "$tmp/gh.log"; then echo "FAIL: auto-merge enabled"; exit 1; fi
merge() { GH_BIN="$tmp/gh" REVERT_MERGE_TRIES=2 REVERT_MERGE_WAIT=0 bash scripts/post-merge-revert.sh --merge "$sha" https://example.test/pull/1 "$head"; }
[[ $(merge) == "REVERT_MERGE=merged" ]] || { echo "FAIL: merge"; exit 1; }
grep -q -- "pulls/1/merge -f sha=$head .*commit_message=Post-merge-revert-of: $sha" "$tmp/gh.log" || { echo "FAIL: merge not pinned"; cat "$tmp/gh.log"; exit 1; }
set +e; moved=$(FX_MERGE_ERR="Head branch was modified (HTTP 409)" merge); rc=$?; late=$(FX_MERGE_ERR="Required status check (HTTP 405)" merge); rc2=$?; set -e
[[ $rc -eq 1 && $moved == "REVERT_MERGE=HEAD_MOVED" && $rc2 -eq 1 && $late == "REVERT_MERGE=TIMEOUT" ]] || { echo "FAIL: refusals $moved $late"; exit 1; }
# Base changed after creation: no merge call. Merge commit not in main: the call fails.
: >"$tmp/gh.log"
set +e; wrong=$(FX_BASE=other merge); rc=$?; set -e
[[ $rc -eq 1 && $wrong == "REVERT_MERGE=WRONG_BASE" ]] && ! grep -q -- 'api -X' "$tmp/gh.log" || { echo "FAIL: wrong base $wrong"; exit 1; }
set +e; out_of_main=$(FX_STATUS=diverged merge); rc=$?; set -e
[[ $rc -eq 1 && $out_of_main == "REVERT_MERGE=NOT_IN_MAIN" ]] || { echo "FAIL: not in main $out_of_main"; exit 1; }
grep -q -- "compare/$(printf 'e%.0s' {1..40})...main" "$tmp/gh.log" || { echo "FAIL: merge commit not checked"; exit 1; }
# Second call: refused (one attempt per commit).
git switch -q main; set +e; out=$(GH_BIN="$tmp/gh" bash scripts/post-merge-revert.sh "$sha" 2>&1); rc=$?; set -e
[[ $rc -ne 0 && $out == *"REFUSED"* ]] || { echo "FAIL: second attempt not refused"; echo "$out"; exit 1; }
echo "post-merge revert test: PASS"
