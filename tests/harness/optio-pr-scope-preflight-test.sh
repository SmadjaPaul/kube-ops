#!/usr/bin/env bash
# PLT-738 : préflight local de taille avant push et ouverture de PR.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
intake="$repo_root/docs/operations/optio-intake.md"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_PR_SCOPE_PREFLIGHT=FAIL $*" >&2; exit 1; }
mapfile -t functions < <(grep -oE 'pr_scope_preflight\(\) \{.*\}' "$intake")
[[ "${#functions[@]}" == 3 ]] || fail "reason=expected_three_prompts got=${#functions[@]}"
[[ "${functions[0]}" == "${functions[1]}" && "${functions[1]}" == "${functions[2]}" ]] ||
  fail "reason=prompt_functions_differ"
eval "${functions[0]}"
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name test
printf '\0old' >"$repo/binary.bin"
for n in $(seq 1 16); do
  if [[ "$n" == 1 ]]; then for _ in $(seq 1 200); do printf 'old\n'; done >"$repo/file-$n";
  else printf 'old\n' >"$repo/file-$n"; fi
done
git -C "$repo" add .
git -C "$repo" commit -qm base
git -C "$repo" update-ref refs/remotes/origin/main HEAD
# Writes a fresh candidate diff and invokes the same wrapper used by workers.
case_diff() {
  local added=$1 files=$2 i
  git -C "$repo" reset --hard -q origin/main
  git -C "$repo" clean -fdq
  for ((i=1; i<=files; i++)); do
    if [[ "$i" == 1 ]]; then
      if (( added == 0 )); then : >"$repo/file-$i";
      else for _ in $(seq 1 "$added"); do printf 'new\n'; done >"$repo/file-$i"; fi
    else
      printf 'changed-%s\n' "$i" >"$repo/file-$i"
    fi
    git -C "$repo" add "file-$i"
  done
  git -C "$repo" commit -qm candidate
  cd "$repo"
  local action=0 rc=0
  pr_scope_preflight >/dev/null && action=1 || rc=$?
  cd - >/dev/null
  printf '%s %s\n' "$action" "$rc"
}
[[ "$(case_diff 200 1)" == '1 0' ]] || fail 'reason=400_lines_should_pass'
[[ "$(case_diff 201 1)" == '0 1' ]] || fail 'reason=401_lines_should_fail'
# Per-file changes let the file-count limit be tested independently of line count.
[[ "$(case_diff 0 15)" == '1 0' ]] || fail 'reason=15_files_should_pass'
[[ "$(case_diff 0 16)" == '0 1' ]] || fail 'reason=16_files_should_fail'
# Binary numstat has '-' counts; fail closed and suppress the protected action.
git -C "$repo" reset --hard -q origin/main
git -C "$repo" clean -fdq
printf '\0new' >"$repo/binary.bin"
git -C "$repo" add binary.bin
git -C "$repo" commit -qm binary
cd "$repo"
action=0 rc=0
pr_scope_preflight >/dev/null && action=1 || rc=$?
cd - >/dev/null
[[ "$action $rc" == '0 2' ]] || fail "reason=binary_should_fail_closed action=$action rc=$rc"
echo 'OPTIO_PR_SCOPE_PREFLIGHT=PASS cases=5 prompts=3 binary=closed'
