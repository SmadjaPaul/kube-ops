#!/usr/bin/env bash
# PLT-580 : tests hors réseau de scripts/optio/pr-gate.sh et de son workflow.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/pr-gate.sh"
workflow="$repo_root/.github/workflows/pr-scope-check.yaml"
command -v jq >/dev/null || { echo "OPTIO_PR_GATE=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_PR_GATE=FAIL $*" >&2; exit 1; }

grep -qx 'tests/harness/optio-pr-gate-test.sh' "$repo_root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed"
# Le nom du job est le contexte du check requis ; le jugement ne doit jamais lire la tête de la PR.
grep -qx '    name: pr-scope-check' "$workflow" || fail "reason=check_name"
grep -qx '  pull_request_target:' "$workflow" || fail "reason=trigger"
grep -qx '  merge_group:' "$workflow" || fail "reason=merge_group"
if grep -qE 'pull_request\.head|gh pr checkout|ref:' "$workflow"; then fail "reason=untrusted_checkout"; fi
# shellcheck disable=SC2016  # texte littéral du workflow
grep -qF -- '--reviews "$RUNNER_TEMP/reviews.json"' "$workflow" || fail "reason=reviews_not_passed"

cases=0
# check <nom> <rc> <motif attendu> <auteur> <branche> <description> <fichiers JSON> [revues JSON] [auto_merge JSON]
check() {
  local name=$1 want=$2 pattern=$3 rc=0
  local -a extra=()
  jq -n --arg a "$4" --arg b "$5" --arg body "$6" --argjson auto "${9:-null}" \
    '{user: {login: $a}, head: {ref: $b, sha: "head-2"}, body: $body, auto_merge: $auto}' >"$tmp/pull.json"
  printf '%s\n' "$7" >"$tmp/files.json"
  if [ -n "${8:-}" ]; then
    printf '%s\n' "$8" >"$tmp/reviews.json"
    extra=(--reviews "$tmp/reviews.json")
  fi
  bash "$script" --pull "$tmp/pull.json" --files "$tmp/files.json" ${extra[@]+"${extra[@]}"} >"$tmp/out" 2>&1 || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want out=$(tr '\n' ' ' <"$tmp/out")"
  grep -qF -- "$pattern" "$tmp/out" || fail "case=$name missing=$pattern"
  cases=$((cases + 1))
}

bot='homelab-optio-factory[bot]'
small='[{"filename":"docs/x.md","additions":3,"deletions":1}]'
reserved='[{"filename":".github/workflows/x.yaml","additions":1,"deletions":0}]'
renamed='[{"filename":"docs/x.yaml","previous_filename":"k8s/bootstrap/x.yaml","additions":0,"deletions":0}]'
big='[{"filename":"docs/x.md","additions":401,"deletions":0}]'

check factory-ok 0 'périmètre factory : OK' "$bot" optio/task-1 'Fixes PLT-1' "$small"
check factory-reserved 1 'chemin réservé' "$bot" optio/task-1 '' "$reserved"
check factory-renamed 1 'chemin réservé' "$bot" optio/task-1 '' "$renamed"
check factory-big 1 'diff trop gros' "$bot" optio/task-1 '' "$big"
check factory-branch-only 1 'chemin réservé' someone optio/task-1 '' "$reserved"
check factory-author-only 1 'chemin réservé' "$bot" claude/x '' "$reserved"
check renovate 0 'non applicable' 'renovate[bot]' renovate/x-1.x 'release notes' "$reserved"
check human-big 0 'non applicable' SmadjaPaul claude/x 'Fixes PLT-1' "$big"
# D-2026-11-30-05 : chemin réservé, merge réservé à Paul.
# review <login> <état> <commit> [rang]
review() {
  printf '{"user":{"login":"%s"},"state":"%s","commit_id":"%s","submitted_at":"2026-11-30T1%s:00:00Z"}' \
    "$1" "$2" "$3" "${4:-0}"
}
owner=SmadjaPaul
held='merge réservé à Paul : SmadjaPaul approuve'
ok="[$(review $owner APPROVED head-2)]"
fcheck() { check "$1" "$2" "$3" "$bot" optio/task-1 "${6:-}" "$4" "$5" "${7:-}"; }
fcheck reserved-no-review 1 "$held" "$reserved" '[]'
fcheck reserved-approved 0 'tête approuvée par SmadjaPaul' "$reserved" "$ok"
fcheck reserved-renamed-approved 0 'tête approuvée par SmadjaPaul' "$renamed" "$ok"
fcheck reserved-file-approved 0 'réservé approuvé' '[{"filename":"k8s/a/rbac.yaml","additions":1,"deletions":0}]' "$ok"
fcheck reserved-old-head 1 "$held" "$reserved" "[$(review $owner APPROVED head-1)]"
fcheck reserved-bot-approval 1 "$held" "$reserved" "[$(review "$bot" APPROVED head-2)]"
fcheck reserved-other-approval 1 "$held" "$reserved" "[$(review someone APPROVED head-2)]"
fcheck reserved-comment-only 1 "$held" "$reserved" "[$(review $owner COMMENTED head-2)]"
fcheck reserved-comment-after 0 'tête approuvée' "$reserved" "[$(review $owner APPROVED head-2 1),$(review $owner COMMENTED head-2 2)]"
fcheck reserved-withdrawn 1 "$held" "$reserved" "[$(review $owner CHANGES_REQUESTED head-2 2),$(review $owner APPROVED head-2 1)]"
fcheck reserved-dismissed 1 "$held" "$reserved" "[$(review $owner DISMISSED head-2)]"
fcheck reserved-auto-merge 1 'auto-merge activé' "$reserved" "$ok" '' '{"merge_method":"squash"}'
both='[{"filename":".github/x.yaml","additions":401,"deletions":0}]'
fcheck reserved-big-approved 1 'diff trop gros' "$both" "$ok"
fcheck big-approved 1 'diff trop gros' "$big" "$ok"
fcheck reserved-approved-no-rest 1 'sans ligne « Reste :' "$reserved" "$ok" 'Part of PLT-1'
fcheck reviews-unreadable 2 'reviews: unreadable list' "$reserved" '{}'

no_rest='sans ligne « Reste :'
check part-of-no-rest 1 "$no_rest" SmadjaPaul claude/x 'Part of PLT-1' "$small"
check part-of-bold-link 1 "$no_rest" SmadjaPaul claude/x '**Part of** [PLT-1](https://linear.app/x)' "$small"
check part-of-rest-heading 1 "$no_rest" "$bot" optio/task-1 $'Part of PLT-1\n## Reste à faire\n- x' "$small"
check part-of-rest-empty 1 "$no_rest" SmadjaPaul claude/x $'Part of PLT-1\nReste :\n' "$small"
check part-of-rest 0 'OK' SmadjaPaul claude/x $'Part of PLT-1\r\nReste : preuve RUNTIME après le sync\r\n' "$small"
check part-of-rest-nbsp 0 'OK' "$bot" optio/task-1 $'Part of PRD-1\nReste\xc2\xa0: preuve RUNTIME' "$small"
check part-of-rest-bold 0 'OK' SmadjaPaul claude/x $'Part of PLT-1\n- **Reste :** preuve RUNTIME' "$small"
check empty-body 0 'OK' SmadjaPaul claude/x '' "$small"
check factory-empty-files 2 'files: unreadable list' "$bot" optio/task-1 '' '[]'

echo "OPTIO_PR_GATE=PASS cases=$cases"
