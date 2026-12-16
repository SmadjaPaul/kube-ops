#!/usr/bin/env bash
# PLT-738 : préflight local de taille avant push et ouverture de PR.
# Politique assouplie : 400 lignes / 15 fichiers avertissent (code 0), 1500 lignes / 50 fichiers échouent.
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
for n in $(seq 1 52); do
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
  pr_scope_preflight >"$tmp/preflight.out" && action=1 || rc=$?
  cd - >/dev/null
  printf '%s %s\n' "$action" "$rc"
}
[[ "$(case_diff 200 1)" == '1 0' ]] || fail 'reason=400_lines_should_pass'
grep -q '^PR_SCOPE=PASS' "$tmp/preflight.out" || fail 'reason=400_lines_should_be_pass_verdict'
# Au-dessus de 400 lignes : avertissement, l'opération n'est plus abandonnée.
[[ "$(case_diff 201 1)" == '1 0' ]] || fail 'reason=401_lines_should_warn_not_fail'
grep -q '^PR_SCOPE=WARN lines=401' "$tmp/preflight.out" || fail 'reason=401_lines_should_warn'
grep -q 'taille_justifiee' "$tmp/preflight.out" || fail 'reason=warn_should_ask_for_justification'
# Per-file changes let the file-count limit be tested independently of line count.
[[ "$(case_diff 0 15)" == '1 0' ]] || fail 'reason=15_files_should_pass'
grep -q '^PR_SCOPE=PASS' "$tmp/preflight.out" || fail 'reason=15_files_should_be_pass_verdict'
[[ "$(case_diff 0 16)" == '1 0' ]] || fail 'reason=16_files_should_warn_not_fail'
grep -q '^PR_SCOPE=WARN' "$tmp/preflight.out" || fail 'reason=16_files_should_warn'
# Plafond dur : 1500 lignes ou 50 fichiers passent, au-delà échouent et suppriment l'opération.
[[ "$(case_diff 1300 1)" == '1 0' ]] || fail 'reason=1500_lines_should_warn'
[[ "$(case_diff 1301 1)" == '0 1' ]] || fail 'reason=1501_lines_should_fail'
grep -q '^PR_SCOPE=FAIL .*hard_max=1500/50' "$tmp/preflight.out" || fail 'reason=hard_cap_message'
[[ "$(case_diff 0 50)" == '1 0' ]] || fail 'reason=50_files_should_warn'
[[ "$(case_diff 0 51)" == '0 1' ]] || fail 'reason=51_files_should_fail'
# Fichiers générés et documentation : exclus du compte, par motif explicite seulement.
git -C "$repo" reset --hard -q origin/main
git -C "$repo" clean -fdq
for _ in $(seq 1 3000); do printf 'x\n'; done >"$repo/package-lock.json"
for _ in $(seq 1 1000); do printf 'x\n'; done >"$repo/NOTES.md"
git -C "$repo" add package-lock.json NOTES.md
git -C "$repo" commit -qm generated
cd "$repo"
action=0 rc=0
pr_scope_preflight >"$tmp/preflight.out" && action=1 || rc=$?
cd - >/dev/null
[[ "$action $rc" == '1 0' ]] || fail "reason=generated_should_be_excluded action=$action rc=$rc"
grep -q '^PR_SCOPE=PASS lines=0 files=0 excluded_generated=4000' "$tmp/preflight.out" || fail "reason=generated_verdict out=$(cat "$tmp/preflight.out")"
# Volume exclu plafonné : plus de 4500 lignes exclues échouent.
git -C "$repo" reset --hard -q origin/main
git -C "$repo" clean -fdq
for _ in $(seq 1 4600); do printf 'x\n'; done >"$repo/package-lock.json"
git -C "$repo" add package-lock.json
git -C "$repo" commit -qm excluded-cap
cd "$repo"
action=0 rc=0
pr_scope_preflight >"$tmp/preflight.out" && action=1 || rc=$?
cd - >/dev/null
[[ "$action $rc" == '0 1' ]] || fail "reason=excluded_cap_should_fail action=$action rc=$rc"
grep -q 'hard_max_excluded=4500' "$tmp/preflight.out" || fail 'reason=excluded_cap_message'
# Consignes d'agents, docs/run.sh et fixtures hors tests/ : comptés en entier.
git -C "$repo" reset --hard -q origin/main
git -C "$repo" clean -fdq
mkdir -p "$repo/.claude/agents" "$repo/scripts/optio/prompts" "$repo/docs" "$repo/app/fixtures"
for _ in $(seq 1 200); do printf 'x\n'; done | tee "$repo/.claude/agents/a.md" >"$repo/docs/run.sh"
for _ in $(seq 1 200); do printf 'x\n'; done | tee "$repo/scripts/optio/prompts/p.md" >"$repo/app/fixtures/f.yaml"
git -C "$repo" add -A
git -C "$repo" commit -qm counted
cd "$repo"
action=0 rc=0
pr_scope_preflight >"$tmp/preflight.out" && action=1 || rc=$?
cd - >/dev/null
grep -q '^PR_SCOPE=WARN lines=800 files=4 ' "$tmp/preflight.out" || fail "reason=agent_prompts_should_count out=$(cat "$tmp/preflight.out")"
# Générés mal identifiés : un gros fichier hors motif compte en entier.
git -C "$repo" reset --hard -q origin/main
git -C "$repo" clean -fdq
for _ in $(seq 1 3000); do printf 'x\n'; done >"$repo/rendered.yaml"
git -C "$repo" add rendered.yaml
git -C "$repo" commit -qm unrecognized
cd "$repo"
action=0 rc=0
pr_scope_preflight >"$tmp/preflight.out" && action=1 || rc=$?
cd - >/dev/null
[[ "$action $rc" == '0 1' ]] || fail "reason=unrecognized_generated_should_count action=$action rc=$rc"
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
echo 'OPTIO_PR_SCOPE_PREFLIGHT=PASS cases=16 prompts=3 binary=closed'
