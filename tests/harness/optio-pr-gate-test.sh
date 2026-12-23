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
# Seule lecture de la tête admise : son SHA, comparé à celui de l'API, jamais extrait.
# shellcheck disable=SC2016  # texte littéral du workflow
head_line='          EVENT_HEAD_SHA: ${{ github.event.pull_request.head.sha }}'
if grep -vxF -- "$head_line" "$workflow" | grep -qE 'pull_request\.head|gh pr checkout|ref:'; then
  fail "reason=untrusted_checkout"
fi
grep -qxF -- "$head_line" "$workflow" || fail "reason=event_head_not_passed"
# Un workflow déclenché par une revue viendrait de la branche de la PR.
if grep -qE '^[[:space:]]*pull_request(_review[a-z_]*)?:' "$workflow"; then fail "reason=untrusted_trigger"; fi
for type in opened synchronize reopened ready_for_review edited converted_to_draft auto_merge_enabled auto_merge_disabled; do
  grep -qE "^    types: \[(.*, )?${type}(, .*)?\]$" "$workflow" || fail "reason=missing_type type=$type"
done
# shellcheck disable=SC2016  # texte littéral du workflow
grep -qF -- '--reviews "$RUNNER_TEMP/reviews.json"' "$workflow" || fail "reason=reviews_not_passed"
# shellcheck disable=SC2016  # texte littéral du workflow
grep -qF -- '--commits "$RUNNER_TEMP/commits.json"' "$workflow" || fail "reason=commits_not_passed"

cases=0
# check <nom> <rc> <motif attendu> <auteur> <branche> <description> <fichiers JSON> [revues JSON] [auto_merge JSON] [brouillon]
check() {
  local name=$1 want=$2 pattern=$3 rc=0
  local -a extra=()
  jq -n --arg a "$4" --arg b "$5" --arg body "$6" --argjson auto "${9:-null}" --argjson draft "${10:-false}" \
    '{user: {login: $a}, head: {ref: $b, sha: "head-2"}, body: $body, auto_merge: $auto, draft: $draft}' \
    >"$tmp/pull.json"
  printf '%s\n' "$7" >"$tmp/files.json"
  if [ -n "${8:-}" ]; then
    printf '%s\n' "$8" >"$tmp/reviews.json"
    extra=(--reviews "$tmp/reviews.json")
  fi
  if [ -n "${COMMITS:-}" ]; then
    printf '%s\n' "$COMMITS" >"$tmp/commits.json"
    extra+=(--commits "$tmp/commits.json")
  fi
  if [ -n "${CHANGED:-}" ]; then
    jq --argjson n "$CHANGED" '.changed_files = $n' "$tmp/pull.json" >"$tmp/pull2.json" && mv "$tmp/pull2.json" "$tmp/pull.json"
  fi
  bash "$script" --pull "$tmp/pull.json" --files "$tmp/files.json" ${GATE_STRICT:+--strict} ${extra[@]+"${extra[@]}"} >"$tmp/out" 2>&1 || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want out=$(tr '\n' ' ' <"$tmp/out")"
  grep -qF -- "$pattern" "$tmp/out" || fail "case=$name missing=$pattern"
  cases=$((cases + 1))
}

bot='homelab-optio-factory[bot]'
small='[{"filename":"docs/x.md","additions":3,"deletions":1}]'
reserved='[{"filename":".github/workflows/x.yaml","additions":1,"deletions":0}]'
renamed='[{"filename":"docs/x.yaml","previous_filename":"k8s/bootstrap/x.yaml","additions":0,"deletions":0}]'
big='[{"filename":"scripts/x.sh","additions":401,"deletions":0}]'
too_big='[{"filename":"scripts/x.sh","additions":1501,"deletions":0}]'
sized='sans ligne « Taille justifiée'

check factory-ok 0 'périmètre factory : OK' "$bot" optio/task-1 'Fixes PLT-1' "$small"
check factory-reserved 1 'chemin réservé' "$bot" optio/task-1 '' "$reserved"
check factory-renamed 1 'chemin réservé' "$bot" optio/task-1 '' "$renamed"
check factory-big 1 "$sized" "$bot" optio/task-1 '' "$big"
# Assouplissement : au-dessus du seuil, une justification suffit ; un avertissement la signale.
# --strict (local-review.mjs) : gros volume de documentation ou justification ne passent pas.
docs_2000='[{"filename":"docs/x.md","additions":2000,"deletions":0}]'
check factory-docs-soft 0 'périmètre factory : OK' "$bot" optio/task-1 '' "$docs_2000"
GATE_STRICT=1 check factory-docs-strict 1 'plafond dur dépassé' "$bot" optio/task-1 '' "$docs_2000"
GATE_STRICT=1 check factory-big-justified-strict 1 'plafond dur dépassé' "$bot" optio/task-1 'Taille justifiée : un seul sujet' "$big"
docs_4600='[{"filename":"docs/x.md","additions":4600,"deletions":0}]'
check factory-excluded-cap-exception 1 'merge réservé à Paul' "$bot" optio/task-1 'Exception plafond : génération — export' "$docs_4600"
GATE_STRICT=1 check factory-small-strict 0 'périmètre factory : OK' "$bot" optio/task-1 '' "$small"
check factory-big-justified 0 'périmètre factory : OK' "$bot" optio/task-1 'Taille justifiée : un seul sujet' "$big"
check factory-big-warns 0 '::warning title=pr-scope-check::au-dessus du seuil' "$bot" optio/task-1 'Taille justifiée : un seul sujet' "$big"
check factory-big-justified-empty 1 "$sized" "$bot" optio/task-1 'Taille justifiée :' "$big"
check factory-doc-big-ok 0 'périmètre factory : OK' "$bot" optio/task-1 '' '[{"filename":"docs/x.md","additions":900,"deletions":0}]'
# Plafond dur : la justification ne le lève pas ; seule l'exception déclarée ouvre la voie du propriétaire.
check factory-hard 1 'plafond dur dépassé' "$bot" optio/task-1 'Taille justifiée : x' "$too_big"
check factory-hard-exception-unapproved 1 'merge réservé à Paul' "$bot" optio/task-1 $'Taille justifiée : x\nException plafond : génération — sortie d un outil' "$too_big"
check factory-branch-only 1 'chemin réservé' someone optio/task-1 '' "$reserved"
check factory-author-only 1 'chemin réservé' "$bot" claude/x '' "$reserved"
# PLT-609 : exemption Renovate seulement si tous les commits sont de renovate[bot].
# Commit Renovate authentique : signé, vérifié par GitHub, committer renovate[bot].
reno='{"author":{"login":"renovate[bot]"},"committer":{"login":"renovate[bot]"},"commit":{"verification":{"verified":true}}}'
# Commit falsifié : git commit --author="renovate[bot] <…>", non signé (GitHub l'attribue quand même à renovate[bot]).
forged='{"author":{"login":"renovate[bot]"},"committer":{"login":"renovate[bot]"},"commit":{"verification":{"verified":false}}}'
pushed='{"author":{"login":"renovate[bot]"},"committer":{"login":"homelab-optio-factory[bot]"},"commit":{"verification":{"verified":true}}}'
COMMITS="[$reno,$reno]" check renovate 0 'non applicable' 'renovate[bot]' renovate/x-1.x 'release notes' "$reserved"
check renovate-no-commits 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS='[]' check renovate-empty-commits 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS="[$reno,{\"author\":{\"login\":\"SmadjaPaul\"}}]" \
  check renovate-foreign-commit 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS="[$reno,$forged]" check renovate-forged-unsigned 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS="[$reno,$pushed]" check renovate-other-committer 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS='[{"author":{"login":"renovate[bot]"},"committer":{"login":"renovate[bot]"}}]' \
  check renovate-no-verification 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS="[$reno,{\"author\":null}]" check renovate-unknown-author 1 'chemin réservé' 'renovate[bot]' renovate/x-1.x '' "$reserved"
COMMITS="[$reno,{\"author\":{\"login\":\"homelab-optio-factory[bot]\"}}]" \
  check renovate-foreign-small 0 'périmètre factory : OK' 'renovate[bot]' renovate/x-1.x '' "$small"
check renovate-json-reserved 1 'chemin réservé' "$bot" optio/task-1 '' '[{"filename":"renovate.json","additions":1,"deletions":0}]'
# PLT-609 : liste de fichiers plus courte que changed_files (plafond de l'API) : refus, même pour SmadjaPaul.
CHANGED=3001 check truncated-files 1 'liste de fichiers incomplète' SmadjaPaul claude/x '' "$small"
CHANGED=1 check complete-files 0 'avertissement seul) : OK' SmadjaPaul claude/x '' "$small"
# PLT-580 : l'auteur décide, jamais le nom de branche (choisi par l'auteur).
warned='::warning title=pr-scope-check::hors périmètre (merge réservé à Paul'
check owner-big 0 "$warned" SmadjaPaul claude/x 'Fixes PLT-1' "$big"
check owner-reserved 0 "$warned" SmadjaPaul claude/x '' "$reserved"
check owner-renamed 0 "$warned" SmadjaPaul claude/x '' "$renamed"
check owner-small 0 'avertissement seul) : OK' SmadjaPaul claude/x '' "$small"
check owner-empty-files 0 'aucun fichier' SmadjaPaul claude/x '' '[]'
check owner-optio-branch 1 'chemin réservé' SmadjaPaul optio/task-1 '' "$reserved"
check other-author-claude 1 'chemin réservé' someone claude/x '' "$reserved"
check other-author-any-branch 1 "$sized" someone feature/x '' "$big"
check other-app-reserved 1 'chemin réservé' 'github-actions[bot]' claude/x '' "$reserved"
check renovate-lookalike 1 'chemin réservé' 'renovate-bot' renovate/x-1.x '' "$reserved"
check other-author-approved 0 'tête approuvée par SmadjaPaul' someone claude/x '' "$reserved" \
  '[{"user":{"login":"SmadjaPaul"},"state":"APPROVED","commit_id":"head-2","submitted_at":"2026-11-30T10:00:00Z"}]'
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
fcheck reserved-file-approved 0 'réservé approuvé' '[{"filename":"k8s/a/secretstore.yaml","additions":1,"deletions":0}]' "$ok"
fcheck reserved-old-head 1 "$held" "$reserved" "[$(review $owner APPROVED head-1)]"
fcheck reserved-bot-approval 1 "$held" "$reserved" "[$(review "$bot" APPROVED head-2)]"
fcheck reserved-other-approval 1 "$held" "$reserved" "[$(review someone APPROVED head-2)]"
fcheck reserved-comment-only 1 "$held" "$reserved" "[$(review $owner COMMENTED head-2)]"
fcheck reserved-comment-after 0 'tête approuvée' "$reserved" "[$(review $owner APPROVED head-2 1),$(review $owner COMMENTED head-2 2)]"
fcheck reserved-withdrawn 1 "$held" "$reserved" "[$(review $owner CHANGES_REQUESTED head-2 2),$(review $owner APPROVED head-2 1)]"
fcheck reserved-dismissed 1 "$held" "$reserved" "[$(review $owner DISMISSED head-2)]"
fcheck reserved-auto-merge 1 'auto-merge activé' "$reserved" "$ok" '' '{"merge_method":"squash"}'
# Retrait d'accord. Un brouillon garde l'approbation : il est refusé. « Ready » après
# « Request changes » reste rouge ; avant comme après le passage en brouillon.
withdrawn="[$(review $owner APPROVED head-2 1),$(review $owner CHANGES_REQUESTED head-2 2)]"
check reserved-draft-approved 1 'PR en brouillon' "$bot" optio/task-1 '' "$reserved" "$ok" null true
check reserved-draft-withdrawn 1 "$held" "$bot" optio/task-1 '' "$reserved" "$withdrawn" null true
check reserved-ready-withdrawn 1 "$held" "$bot" optio/task-1 '' "$reserved" "$withdrawn" null false
check factory-draft-ok 0 'périmètre factory : OK' "$bot" optio/task-1 '' "$small" '[]' null true
both='[{"filename":".github/x.yaml","additions":401,"deletions":0}]'
fcheck reserved-big-approved 1 "$sized" "$both" "$ok"
fcheck big-approved 1 "$sized" "$big" "$ok"
fcheck reserved-big-justified-approved 0 'tête approuvée par SmadjaPaul' "$both" "$ok" 'Taille justifiée : un seul sujet'
fcheck hard-approved-no-exception 1 'plafond dur dépassé' "$too_big" "$ok" 'Taille justifiée : x'
fcheck hard-exception-approved 0 'réservé approuvé' "$too_big" "$ok" $'Taille justifiée : x\nException plafond : génération — sortie d un outil'
fcheck hard-exception-no-justification 1 "$sized" "$too_big" "$ok" $'Exception plafond : génération — sortie d un outil'
fcheck hard-exception-bad-type 1 'plafond dur dépassé' "$too_big" "$ok" $'Taille justifiée : x\nException plafond : refactor — gros'
fcheck reserved-approved-no-rest 1 'sans ligne « Reste :' "$reserved" "$ok" 'Part of PLT-1'
fcheck reviews-unreadable 2 'reviews: unreadable list' "$reserved" '{}'

# Le bloc « run » du workflow, joué avec un gh factice : tête de l'événement et revues illisibles.
awk '/^        run: \|$/ { on = 1; next } on && /^      - / { exit } on { sub(/^          /, ""); print }' \
  "$workflow" >"$tmp/run.sh"
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "${*: -1}" in
  */files?*) cat "$FAKE/files.json" ;;
  */reviews?*) [ -f "$FAKE/reviews.json" ] || exit 1; cat "$FAKE/reviews.json" ;;
  */commits?*) [ -f "$FAKE/commits.json" ] || exit 1; cat "$FAKE/commits.json" ;;
  *) cat "$FAKE/pull.json" ;;
esac
GH
chmod +x "$tmp/bin/gh"
# job <nom> <rc> <motif> <auteur> <branche> <fichiers> <tête de l'événement> [revues]
job() {
  local name=$1 want=$2 pattern=$3 rc=0 dir="$tmp/job-$1"
  mkdir -p "$dir/runner"
  jq -n --arg a "$4" --arg b "$5" '{user: {login: $a}, head: {ref: $b, sha: "head-2"}, body: "", auto_merge: null, draft: false}' \
    >"$dir/pull.json"
  printf '%s\n' "$6" >"$dir/files.json"
  [ -z "${8:-}" ] || printf '%s\n' "$8" >"$dir/reviews.json"
  [ -z "${COMMITS:-}" ] || printf '%s\n' "$COMMITS" >"$dir/commits.json"
  (cd "$repo_root" && FAKE="$dir" PATH="$tmp/bin:$PATH" RUNNER_TEMP="$dir/runner" GITHUB_REPOSITORY=o/r \
    PR_NUMBER=1 EVENT_HEAD_SHA="$7" bash "$tmp/run.sh") >"$tmp/out" 2>&1 || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want out=$(tr '\n' ' ' <"$tmp/out")"
  grep -qF -- "$pattern" "$tmp/out" || fail "case=$name missing=$pattern"
  cases=$((cases + 1))
}
job job-approved 0 'tête approuvée' "$bot" optio/task-1 "$reserved" head-2 "$ok"
COMMITS="[$reno]" job job-renovate-commits 0 'non applicable' 'renovate[bot]' renovate/x "$reserved" head-2 '[]'
COMMITS="[$reno,{\"author\":{\"login\":\"x\"}}]" job job-renovate-foreign 1 'chemin réservé' 'renovate[bot]' renovate/x "$reserved" head-2 '[]'
job job-renovate-commits-down 1 'chemin réservé' 'renovate[bot]' renovate/x "$reserved" head-2 '[]'
job job-moved-head 1 'la tête a changé' "$bot" optio/task-1 "$small" head-1 '[]'
job job-moved-head-human 1 'la tête a changé' SmadjaPaul claude/x "$small" head-1 '[]'
job job-empty-head 2 '--head-sha is empty' SmadjaPaul claude/x "$small" '' '[]'
job job-reviews-down-human 0 "$warned" SmadjaPaul claude/x "$reserved" head-2
job job-reviews-down-other 1 "$held" someone claude/x "$reserved" head-2
job job-reviews-down-factory-ok 0 'périmètre factory : OK' "$bot" optio/task-1 "$small" head-2
job job-reviews-down-reserved 1 "$held" "$bot" optio/task-1 "$reserved" head-2

# PLT-609 (verrou étroit) : garde-fous d'agents toujours réservés sans approbation.
for guard in scripts/optio/pr-gate.sh scripts/optio/pr-scope-check.sh scripts/optio/pi-merge-policy.json \
  .claude/settings.json .optio/setup.sh renovate.json k8s/applications/platform/optio/networkpolicy.yaml \
  k8s/infrastructure/security/optio-agents/pi-image.yaml k8s/bootstrap/argocd-root/x.yaml \
  k8s/infrastructure/auth/x.yaml k8s/a/rbac.yaml k8s/clusters/oracle-a1/guardrails/x.yaml \
  k8s/clusters/oracle-a1/agent-token-renewer/x.yaml k8s/applications/platform/optio/argocd-app.yaml \
  k8s/applications/platform/optio/values.yaml scripts/optio/review-job-render.sh \
  scripts/optio/review-bundle-render.sh renovate.json5 .renovaterc.json AGENTS.md CLAUDE.md \
  k8s/applications/platform/agentgateway/resources.yaml k8s/infrastructure/security/kyverno/x.yaml \
  scripts/optio/dispatch.sh scripts/optio/triage.py docs/operations/optio-intake.md; do
  fcheck "guard-${guard##*/}" 1 "$held" "[{\"filename\":\"$guard\",\"additions\":1,\"deletions\":0}]" '[]'
done
# PLT-609 : chemins ordinaires, réservés avant le 02/12, libres sans approbation.
for open_path in scripts/optio/select-actions.sh docs/operations/optio-dispatch.md tests/harness/optio-pr-gate-test.sh \
  docs/AGENTS.md k8s/infrastructure/security/falco/x.yaml k8s/clusters/oracle-a1/media/x.yaml; do
  fcheck "open-${open_path##*/}" 0 'périmètre factory : OK' "[{\"filename\":\"$open_path\",\"additions\":1,\"deletions\":0,\"patch\":\"@@ -1 +1 @@\\n-a: 1\\n+a: 2\"}]" '[]'
done

# PLT-609 : RBAC par contenu, quel que soit le nom du fichier ; patch absent : réservé.
rbac_patch() { printf '[{"filename":"%s","additions":3,"deletions":0,"patch":"@@ -0,0 +1,3 @@\\n+apiVersion: rbac.authorization.k8s.io/v1\\n+kind: %s\\n+metadata: {}"}]' "$1" "$2"; }
for kind in Role ClusterRole RoleBinding ClusterRoleBinding; do
  fcheck "rbac-content-$kind" 1 'rbac par contenu' "$(rbac_patch k8s/applications/x/app.yaml "$kind")" '[]'
done
fcheck rbac-content-json 1 'rbac par contenu' "$(rbac_patch k8s/applications/x/app.json ClusterRole)" '[]'
fcheck rbac-content-approved 0 'tête approuvée' "$(rbac_patch k8s/applications/x/app.yaml ClusterRoleBinding)" "$ok"
fcheck rbac-content-other-kind 0 'périmètre factory : OK' "$(rbac_patch k8s/applications/x/app.yaml ServiceAccount)" '[]'
fcheck rbac-content-rolename 0 'périmètre factory : OK' "$(rbac_patch k8s/applications/x/app.yaml RoleSomething)" '[]'
fcheck rbac-no-patch 1 'patch absent' '[{"filename":"k8s/applications/x/app.yaml","additions":1,"deletions":0}]' '[]'
fcheck rbac-no-patch-markdown 0 'périmètre factory : OK' '[{"filename":"docs/x.md","additions":1,"deletions":0}]' '[]'
# Dernière passe PLT-609 : guillemets, !!str, casse de l'extension, kustomizations.
patch1() { jq -nc --arg f "$1" --arg p "$2" '[{filename: $f, additions: 1, deletions: 0, patch: $p}]'; }
fcheck rbac-double-quotes 1 'rbac par contenu' "$(patch1 k8s/x/app.yaml $'@@ -0,0 +1 @@\n+kind: "ClusterRole"')" '[]'
fcheck rbac-single-quotes 1 'rbac par contenu' "$(patch1 k8s/x/app.yaml $'@@ -0,0 +1 @@\n+kind: \'RoleBinding\'')" '[]'
fcheck rbac-str-tag 1 'rbac par contenu' "$(patch1 k8s/x/app.yaml $'@@ -0,0 +1 @@\n+kind: !!str ClusterRoleBinding')" '[]'
fcheck rbac-json-quoted 1 'rbac par contenu' "$(patch1 k8s/x/app.json $'@@ -0,0 +1 @@\n+{"kind":"Role","apiVersion":"v1"}')" '[]'
fcheck rbac-upper-ext 1 'rbac par contenu' "$(patch1 k8s/x/APP.YAML $'@@ -0,0 +1 @@\n+kind: Role')" '[]'
fcheck rbac-mixed-ext 1 'patch absent' '[{"filename":"k8s/x/app.Yml","additions":1,"deletions":0}]' '[]'
fcheck kustomize-remote-url 1 'ressource distante' \
  "$(patch1 k8s/x/kustomization.yaml $'@@ -1 +1,2 @@\n resources:\n+  - https://example.com/rbac.yaml')" '[]'
fcheck kustomize-remote-ref 1 'ressource distante' \
  "$(patch1 k8s/x/kustomization.yaml $'@@ -1 +1,2 @@\n resources:\n+  - github.com/o/r//base?ref=v1')" '[]'
fcheck kustomize-foreign-file 1 'non YAML' \
  "$(patch1 k8s/x/Kustomization.yml $'@@ -1 +1,2 @@\n resources:\n+  - "gen.sh"')" '[]'
fcheck kustomize-local-yaml 0 'périmètre factory : OK' \
  "$(patch1 k8s/x/kustomization.yaml $'@@ -1 +1,3 @@\n resources:\n+  - deployment.yaml\n+  - ../base')" '[]'
fcheck kustomize-removed-remote 0 'périmètre factory : OK' \
  "$(patch1 k8s/x/kustomization.yaml $'@@ -1,2 +1 @@\n resources:\n-  - https://example.com/x.yaml')" '[]'
check rbac-content-owner 0 'rbac par contenu' SmadjaPaul claude/x '' "$(rbac_patch k8s/applications/x/app.yaml Role)"
COMMITS="[$reno]" check rbac-content-renovate 0 'non applicable' 'renovate[bot]' renovate/x '' "$(rbac_patch k8s/a/app.yaml Role)"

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
