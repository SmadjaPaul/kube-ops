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

cases=0
# check <nom> <rc> <motif attendu> <auteur> <branche> <description> <fichiers JSON>
check() {
  local name=$1 want=$2 pattern=$3 rc=0
  jq -n --arg a "$4" --arg b "$5" --arg body "$6" '{user: {login: $a}, head: {ref: $b}, body: $body}' >"$tmp/pull.json"
  printf '%s\n' "$7" >"$tmp/files.json"
  bash "$script" --pull "$tmp/pull.json" --files "$tmp/files.json" >"$tmp/out" 2>&1 || rc=$?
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
