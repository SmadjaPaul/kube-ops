#!/usr/bin/env bash
# PLT-523 : tests de scripts/optio/pr-scope-check.sh.
#
# Le script est le contrôle déterministe du périmètre d'une PR (chemins réservés,
# taille du diff, nombre de fichiers) : il lit une liste de fichiers et refuse la PR
# hors périmètre. Ce test joue sa vraie ligne de commande sur des listes écrites dans
# un dossier temporaire, puis vérifie le code de retour et les raisons affichées.
#
# Cas couverts : PR documentaire acceptée ; un fichier sous chacun de deux préfixes
# réservés ; rbac et store de secrets ; politique de taille (seuils, justification, plafond
# dur, exception, générés, sensible, documentation, configuration valide et invalide) ; usage invalide ; sortie stable ; liste
# des chemins réservés alignée sur la consigne REVUE de docs/operations/optio-intake.md.
#
# Lecture seule, aucun appel réseau, aucun accès cluster. Autonome : mktemp, aucune
# écriture dans le dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/pr-scope-check.sh"
test_file="$repo_root/tests/harness/optio-pr-scope-check-test.sh"
bash_list="$repo_root/scripts/check-bash-tests.list"
intake="$repo_root/docs/operations/optio-intake.md"

command -v jq >/dev/null || { echo "OPTIO_PR_SCOPE_CHECK=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "OPTIO_PR_SCOPE_CHECK=FAIL $*" >&2
  exit 1
}

[[ -f "$script" ]] || fail "reason=missing_script path=$script"
[[ -r "$intake" ]] || fail "reason=missing_intake path=$intake"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/optio-pr-scope-check-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Aucun appel réseau : le script juge le fichier fourni, il ne lit pas GitHub.
source_text=$(cat -- "$script") || fail "reason=script_read_failed"
forbidden_call=0
while IFS= read -r source_line; do
  [[ "$source_line" =~ ^[[:space:]]*# ]] && continue
  if [[ "$source_line" =~ (^|[^[:alnum:]_])(curl|wget|nc|ncat|ssh|scp)([^[:alnum:]_]|$)|https?:// ]]; then
    forbidden_call=1
    break
  fi
done <<<"$source_text"
if ((forbidden_call)); then
  fail "reason=network_call_detected"
fi

RC=0
OUT=""
ERR=""

# run_case <nom> <json> [arguments...] : joue le script et remplit RC, OUT et ERR.
run_case() {
  local name=$1
  local json=$2
  shift 2
  local dir="$tmp/$name"
  mkdir -p "$dir"
  printf '%s\n' "$json" >"$dir/files.json"
  RC=0
  bash "$script" --files "$dir/files.json" "$@" >"$dir/out" 2>"$dir/err" || RC=$?
  OUT="$(cat "$dir/out")"
  ERR="$(cat "$dir/err")"
}

expect_rc() {
  local want=$1
  local name=$2
  [[ "$RC" == "$want" ]] ||
    fail "reason=unexpected_rc case=$name want=$want got=$RC out=$OUT err=$ERR"
}

expect_out() {
  local needle=$1
  local name=$2
  grep -Fq -- "$needle" <<<"$OUT" ||
    fail "reason=missing_output case=$name needle=$needle out=$OUT"
}

expect_no_out() {
  local needle=$1
  local name=$2
  if grep -Fq -- "$needle" <<<"$OUT"; then
    fail "reason=unexpected_output case=$name needle=$needle out=$OUT"
  fi
}

cases=0

# 1. PR documentaire : dans le périmètre, sortie OK.
run_case doc-pr '[
  {"path":"docs/operations/notes-review.md","additions":12,"deletions":3},
  {"path":"docs/operations/notes-intake.md","additions":1,"deletions":0}
]'
expect_rc 0 doc-pr
expect_out "OK" doc-pr
expect_no_out "FAIL" doc-pr
cases=$((cases + 1))

# 1 bis. Les garde-fous d'agents restent réservés (MANDAT 42, point 3 ; verrou étroit PLT-609).
for guard in k8s/infrastructure/security/kyverno/values.yaml scripts/gitleaks-scan.sh tests/harness/gitleaks-scan-test.sh scripts/optio/pr-gate.sh scripts/optio/pr-scope-check.sh scripts/optio/pi-merge.sh \
  scripts/optio/pi-merge-policy.json scripts/optio/pi-release.json scripts/optio/pi-breaker.sh \
  scripts/optio/pi-breaker-policy.json scripts/optio/pi-breaker-lifts.json scripts/optio/review-verdict-check.mjs \
  scripts/optio/role-envelope.mjs scripts/optio/factory-review-publish.mjs scripts/optio/factory-review-run.mjs scripts/optio/factory-review-gate.mjs scripts/optio/factory-merge.mjs scripts/optio/factory-merge-decide.mjs docs/operations/factory-merge.md k8s/optional/factory-review/gate-cronjob.yaml scripts/optio/review-runner.mjs scripts/optio/review-runner-lib.mjs \
  docs/operations/optio-review.md .claude/settings.json .claude/settings.local.json .optio/setup.sh renovate.json \
  renovate.json5 .renovaterc .renovaterc.json k8s/clusters/oracle-a1/agent-token-renewer/x.yaml \
  k8s/applications/platform/optio/argocd-app.yaml k8s/applications/platform/optio/values.yaml \
  scripts/optio/review-job-render.sh scripts/optio/review-bundle-render.sh \
  k8s/applications/platform/optio/networkpolicy.yaml k8s/applications/platform/optio/kustomization.yaml \
  k8s/infrastructure/security/optio-agents/pi-image.yaml k8s/infrastructure/security/agent-operator/scope.tsv k8s/infrastructure/security/rhdh-readonly/kustomization.yaml \
  k8s/bootstrap/argocd-root/x.yaml k8s/infrastructure/auth/authentik/values.yaml \
  k8s/infrastructure/controllers/external-secrets/x.yaml k8s/infrastructure/controllers/argocd/values.yaml \
  k8s/infrastructure/controllers/argocd/http-route.yaml k8s/clusters/oracle-a1/bootstrap/x.yaml \
  k8s/clusters/oracle-a1/argocd-root/x.yaml k8s/clusters/oracle-a1/agent-operator/x.yaml \
  k8s/clusters/oracle-a1/external-secrets/x.yaml k8s/clusters/oracle-a1/guardrails/x.yaml \
  k8s/infrastructure/security/policies/eso-k8s-store-guard.yaml policy/static/repo-contract.yaml \
  k8s/infrastructure/kustomization.yaml k8s/infrastructure/controllers/kustomization.yaml \
  k8s/infrastructure/security/kustomization.yaml k8s/infrastructure/security/policies/kustomization.yaml \
  AGENTS.md CLAUDE.md k8s/applications/platform/agentgateway/resources.yaml \
  k8s/applications/platform/agentgateway/kustomization.yaml \
  k8s/applications/platform/mcp-gateway/config.yaml \
  tests/harness/factory-review-publish-test.sh tests/harness/factory-merge-decide.mjs \
  tests/harness/optio-pr-scope-check-test.sh tests/harness/local-review-sign-test.sh \
  tests/agent-guard/secret-helpers-test.sh \
  tests/harness/optio-pi-merge-test.sh tests/harness/optio-pi-breaker-test.sh \
  tests/harness/optio-pr-scope-preflight-test.sh \
  tests/policies/externalsecret-contract/x.yaml \
  policy/baseline.tsv policy/app-test-baseline.tsv k8s/infrastructure/security/policies/platform-baseline.yaml \
  k8s/infrastructure/previews/admission-policy.yaml \
  k8s/infrastructure/controllers/velero-ha-restore-drill/admission.yaml package.json scripts/policy-check.sh \
  scripts/app-test.sh scripts/app-test-changed.sh scripts/plan/plan_diff.py scripts/plan/roots.txt \
  scripts/check-v1-active-contract.sh scripts/check-supply-chain.mjs scripts/check-bash-tests.exemptions.tsv \
  scripts/argo-project-namespaces.baseline.tsv scripts/backup-static-contract.sh scripts/backup-offsite-contract.py \
  scripts/backup-coverage-static.py scripts/select-v1-contract-roots.sh scripts/run-checks-parallel.mjs \
  scripts/lib/render-cache.sh tests/plan/test_plan_diff.py tests/harness/app-test-contract-test.sh \
  tests/harness/argo-app-descriptors-contract-test.sh tests/harness/argo-project-namespaces-contract-test.sh \
  tests/harness/check-supply-chain.test.mjs tests/harness/harness-test-registration-test.sh \
  tests/harness/plan-replay-retry-test.sh tests/harness/render-cache-retry-test.sh \
  tests/harness/run-checks-parallel-test.sh tests/harness/v1-contract-scope-test.sh \
  scripts/optio/dispatch.sh scripts/optio/triage.py docs/operations/optio-intake.md; do
  run_case "guard-${guard##*/}" "[{\"path\":\"$guard\",\"additions\":1,\"deletions\":0}]"
  expect_rc 1 "guard-${guard##*/}"
  expect_out "chemin réservé" "guard-${guard##*/}"
  cases=$((cases + 1))
done

# 1 ter. Exceptions et politiques d'admission à côté des applications (PLT-1064) : refus par le nom de fichier.
for exception in k8s/applications/ai/opencode/policy-exception.yaml k8s/applications/x/policyexception-y.yml \
  k8s/applications/x/validatingadmissionpolicy.yaml k8s/applications/x/app-test.yaml \
  k8s/applications/x/validating-admission-policy.yaml k8s/applications/x/mutating-admission-policy.yml \
  k8s/applications/x/admission_policy.yaml k8s/applications/x/policy_exception.yml \
  k8s/applications/x/review-job-admission.yaml k8s/applications/x/pod-admission.yml k8s/applications/x/app-test.yml \
  k8s/applications/x/Policy-Exception.yaml k8s/applications/x/ValidatingAdmissionPolicy.yaml k8s/applications/x/policyexception-z.YAML \
  k8s/applications/x/exception.yaml k8s/applications/x/PolicyException.yaml k8s/applications/x/kyverno-exception.YAML; do
  run_case "exception-${exception##*/}" "[{\"path\":\"$exception\",\"additions\":1,\"deletions\":0}]"
  expect_rc 1 "exception-${exception##*/}"
  expect_out "fichier réservé" "exception-${exception##*/}"
  cases=$((cases + 1))
done

# bash 3.2 (/bin/bash sur macOS) : le script n'emploie pas d'expansion de casse propre à bash 4, et le refus par
# nom tient avec le bash du système.
if grep -nE '\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(,,?|\^\^?)\}' <<<"$source_text" >&2; then
  fail "reason=bash4_case_expansion"
fi
cases=$((cases + 1))
printf '%s\n' '[{"path":"k8s/applications/x/PolicyException.yaml","additions":1,"deletions":0}]' >"$tmp/bash-system.json"
RC=0
OUT="$(/bin/bash "$script" --files "$tmp/bash-system.json" 2>"$tmp/bash-system.err")" || RC=$?
ERR="$(cat "$tmp/bash-system.err")"
expect_rc 1 bash-system
expect_out "fichier réservé" bash-system
cases=$((cases + 1))

# 1 quater. Verrou étroit (PLT-609) : chemins réservés avant le 02/12, désormais libres. Les contrôles du dépôt
#           sont de nouveau réservés (PLT-1064, décision de Paul du 22/12/2026).
for open_path in scripts/optio/select-actions.sh docs/operations/optio-dispatch.md tests/harness/optio-pr-gate-test.sh \
  tests/fixtures/optio-select/x.json .claude/skills/x/SKILL.md .justfile docs/AGENTS.md tests/harness/x-test.sh \
  CODEOWNERS policies/x.yaml golden-paths/x.md docs/decisions.md \
  k8s/clusters/oracle-a1/media/x.yaml k8s/clusters/oracle-a1/README.md k8s/charts/platform-app/values.yaml \
  k8s/infrastructure/security/falco/x.yaml k8s/infrastructure/network/x.yaml k8s/infrastructure/controllers/keda/kustomization.yaml; do
  run_case "open-${open_path//\//-}" "[{\"path\":\"$open_path\",\"additions\":1,\"deletions\":0}]"
  expect_rc 0 "open-${open_path//\//-}"
  expect_out "OK" "open-${open_path//\//-}"
  cases=$((cases + 1))
done

# 2. Un fichier sous un préfixe réservé (.github/) : refus.
run_case reserved-github '[
  {"path":".github/workflows/v1-contract.yaml","additions":4,"deletions":0}
]'
expect_rc 1 reserved-github
expect_out "FAIL" reserved-github
expect_out ".github/" reserved-github
expect_out ".github/workflows/v1-contract.yaml" reserved-github
cases=$((cases + 1))

# 3. Un fichier sous un autre préfixe réservé (k8s/infrastructure/auth/) : refus.
run_case reserved-auth '[
  {"path":"k8s/infrastructure/auth/authentik/values.yaml","additions":2,"deletions":1}
]'
expect_rc 1 reserved-auth
expect_out "k8s/infrastructure/auth/" reserved-auth
expect_out "k8s/infrastructure/auth/authentik/values.yaml" reserved-auth
cases=$((cases + 1))

# 4 bis. RBAC hors préfixe réservé : refus par le motif de nom (Role, ClusterRole, bindings).
for rbac in k8s/applications/platform/example/rbac.yaml k8s/applications/platform/example/rolebindings.yaml \
  k8s/applications/x/clusterrole.yaml k8s/applications/x/clusterrolebinding.yml; do
  run_case "rbac-${rbac##*/}" "[{\"path\":\"$rbac\",\"additions\":1,\"deletions\":0}]"
  expect_rc 1 "rbac-${rbac##*/}"
  expect_out "fichier réservé" "rbac-${rbac##*/}"
  cases=$((cases + 1))
done

# 4. Store de secrets hors préfixe réservé : refus par le motif de nom.
run_case secretstore-anywhere '[
  {"path":"k8s/applications/platform/example/cluster-secret-store.yaml","additions":6,"deletions":0}
]'
expect_rc 1 secretstore-anywhere
expect_out "secret-store" secretstore-anywhere
expect_out "k8s/applications/platform/example/cluster-secret-store.yaml" secretstore-anywhere
cases=$((cases + 1))

# 12. Usage invalide : code 2, pas de verdict.
expect_usage() {
  local name=$1
  shift
  local rc=0
  bash "$script" "$@" >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "2" ]] || fail "reason=unexpected_rc case=$name want=2 got=$rc"
}
# Politique de taille assouplie : seuils 400 lignes / 15 fichiers (WARN + « Taille justifiée : »),
# plafond dur 1500 / 50 (FAIL, exception contrôlée), exclusions explicites, signalements.
run_body() {
  local name=$1 json=$2 body=$3
  shift 3
  mkdir -p "$tmp/$name"
  printf '%s\n' "$body" >"$tmp/$name/body.txt"
  run_case "$name" "$json" --body "$tmp/$name/body.txt" "$@"
}
code_file='[{"path":"scripts/demo/x.sh","additions":450,"deletions":0}]'
code_hard='[{"path":"scripts/demo/x.sh","additions":1501,"deletions":0}]'

# 5. Au-dessus de 400 lignes sans justification : refus ; sans description : refus aussi.
run_case diff-too-large "$code_file"
expect_rc 1 diff-too-large
expect_out "WARN: au-dessus du seuil" diff-too-large
expect_out "sans ligne « Taille justifiée" diff-too-large
expect_out "450" diff-too-large
run_body diff-empty-justification "$code_file" 'Taille justifiée :'
expect_rc 1 diff-empty-justification
expect_out "sans ligne « Taille justifiée" diff-empty-justification
cases=$((cases + 2))

# 5 bis. Au-dessus de 400 lignes avec justification : avertissement visible, check non rouge.
run_body diff-justified "$code_file" $'Fixes PLT-1\nTaille justifiée : un seul sujet, indivisible'
expect_rc 0 diff-justified
expect_out "WARN: au-dessus du seuil" diff-justified
expect_out "INFO: taille justifiée" diff-justified
expect_out "OK" diff-justified
expect_no_out "FAIL" diff-justified
run_body diff-justified-bold "$code_file" '- **Taille justifiée :** un seul sujet'
expect_rc 0 diff-justified-bold
cases=$((cases + 2))

# 6. Plus de 15 fichiers : même règle (avertissement, justification exigée).
too_many_json="$(jq -nc '[range(0;16) as $i | {path: ("scripts/demo/f" + ($i | tostring) + ".sh"), additions: 1, deletions: 0}]')"
run_case too-many-files "$too_many_json"
expect_rc 1 too-many-files
expect_out "au-dessus du seuil" too-many-files
expect_out "16" too-many-files
run_body too-many-files-justified "$too_many_json" 'Taille justifiée : 16 renommages mécaniques'
expect_rc 0 too-many-files-justified
cases=$((cases + 2))

# 7. Sous les seuils (exactement 15 fichiers, 400 lignes) : OK, sans avertissement de taille.
at_limits_json="$(jq -nc '[range(0;15) as $i | {path: ("scripts/demo/f" + ($i | tostring) + ".sh"), additions: (if $i == 0 then 36 else 26 end), deletions: 0}]')"
run_case at-limits "$at_limits_json"
expect_rc 0 at-limits
expect_out "OK" at-limits
expect_no_out "WARN" at-limits
expect_out "compté 400 lignes / 15 fichiers" at-limits
cases=$((cases + 1))

# 7 bis. Plafond dur : refus même avec justification ; aucune échappatoire générale.
run_body hard-justified "$code_hard" 'Taille justifiée : tout est lié'
expect_rc 1 hard-justified
expect_out "FAIL: plafond dur dépassé" hard-justified
expect_out "1501" hard-justified
hard_files_json="$(jq -nc '[range(0;51) as $i | {path: ("scripts/demo/f" + ($i | tostring) + ".sh"), additions: 1, deletions: 0}]')"
run_body hard-files "$hard_files_json" 'Taille justifiée : tout est lié'
expect_rc 1 hard-files
expect_out "FAIL: plafond dur dépassé" hard-files
# Exactement au plafond : accepté avec justification.
run_body at-hard "[{\"path\":\"scripts/demo/x.sh\",\"additions\":1500,\"deletions\":0}]" 'Taille justifiée : lot unique'
expect_rc 0 at-hard
cases=$((cases + 3))

# 7 ter. Exception contrôlée : type fermé et raison non vide ; le refus reste, désigné pour
#        l'approbation du propriétaire (pr-gate.sh). Un autre type ou une raison vide : sans effet.
for kind in génération migration vendoring; do
  run_body "exception-$kind" "$code_hard" $'Taille justifiée : x\nException plafond : '"$kind"$' — sortie d\'un outil'
  expect_rc 1 "exception-$kind"
  expect_out "plafond dur avec exception réservée ($kind : approbation du propriétaire requise)" "exception-$kind"
  cases=$((cases + 1))
done
run_body exception-bad-type "$code_hard" $'Taille justifiée : x\nException plafond : refactor — gros'
expect_rc 1 exception-bad-type
expect_out "plafond dur dépassé" exception-bad-type
expect_no_out "exception réservée" exception-bad-type
run_body exception-no-reason "$code_hard" $'Taille justifiée : x\nException plafond : génération —'
expect_out "plafond dur dépassé" exception-no-reason
expect_no_out "exception réservée" exception-no-reason
run_body exception-unused "$code_file" $'Taille justifiée : x\nException plafond : génération — inutile'
expect_rc 0 exception-unused
expect_out "WARN: ligne « Exception plafond » sans effet" exception-unused
cases=$((cases + 3))

# 7 quater. Fichiers générés : exclus par motif explicite, volume total, exclu et raison affichés.
gen_json='[
  {"path":"package-lock.json","additions":2500,"deletions":300},
  {"path":"tests/fixtures/optio-select/big.json","additions":900,"deletions":0},
  {"path":"scripts/demo/x.sh","additions":20,"deletions":0}
]'
run_case generated-excluded "$gen_json"
expect_rc 0 generated-excluded
expect_out "volume total 3720 lignes / 3 fichiers" generated-excluded
expect_out "exclu 3700 lignes / 2 fichiers" generated-excluded
expect_out "verrou de dépendances package-lock.json" generated-excluded
expect_out "fixture tests/fixtures/optio-select/big.json" generated-excluded
expect_out "compté 20 lignes / 1 fichiers" generated-excluded
expect_no_out "WARN" generated-excluded
# Générés mal identifiés : un fichier volumineux qui ne correspond à aucun motif compte en entier.
run_case generated-unrecognized '[
  {"path":"k8s/applications/x/rendered-manifests.yaml","additions":3000,"deletions":0},
  {"path":"package-lock.json.bak","additions":3000,"deletions":0}
]'
expect_rc 1 generated-unrecognized
expect_out "exclu 0 lignes / 0 fichiers (aucun)" generated-unrecognized
expect_out "plafond dur dépassé" generated-unrecognized
expect_out "6000" generated-unrecognized
# Un fichier réservé n'est jamais exclu, même sous un nom de fichier généré.
run_case generated-reserved '[{"path":".github/fixtures/x.yaml","additions":500,"deletions":0}]'
expect_rc 1 generated-reserved
expect_out "chemin réservé" generated-reserved
expect_out "compté 500 lignes / 1 fichiers" generated-reserved
cases=$((cases + 3))

# 7 quinquies. Changement sensible à faible volume : signalé (revue renforcée), sans refus.
for sensitive in "k8s/applications/x/networkpolicy-db.yaml:réseau" "k8s/applications/x/backup-schedule.yaml:sauvegardes" \
  "k8s/applications/x/pvc-data.yaml:stockage" "k8s/applications/x/serviceaccount.yaml:permissions" \
  "k8s/infrastructure/security/falco/x.yaml:sécurité" "k8s/applications/x/oidc-client.yaml:identité"; do
  path=${sensitive%%:*}
  category=${sensitive##*:}
  run_case "sensitive-${path##*/}" "[{\"path\":\"$path\",\"additions\":2,\"deletions\":1}]"
  expect_rc 0 "sensitive-${path##*/}"
  expect_out "WARN: changement sensible ($category) : revue renforcée requise" "sensitive-${path##*/}"
  expect_out "OK" "sensitive-${path##*/}"
  cases=$((cases + 1))
done

# 7 sexies. Documentation volumineuse : avertissement seul, hors volume compté.
run_case doc-big '[{"path":"docs/operations/notes-review.md","additions":900,"deletions":200}]'
expect_rc 0 doc-big
expect_out "WARN: documentation volumineuse (1100 lignes" doc-big
expect_out "compté 0 lignes / 0 fichiers" doc-big
expect_no_out "FAIL" doc-big
cases=$((cases + 1))

# 8. Configuration personnalisée (options) : les deux raisons de seuil ; plafond personnalisé.
three_json='[
  {"path":"scripts/demo/a.sh","additions":20,"deletions":0},
  {"path":"scripts/demo/b.sh","additions":20,"deletions":0},
  {"path":"scripts/demo/c.sh","additions":20,"deletions":0}
]'
run_case custom-limits "$three_json" --max-lines 30 --max-files 2
expect_rc 1 custom-limits
expect_out "seuils 30 / 2" custom-limits
expect_out "au-dessus du seuil de recommandation (60 lignes / 3 fichiers pour 30 / 2)" custom-limits
run_body custom-justified "$three_json" 'Taille justifiée : trois fichiers liés' --max-lines 30 --max-files 2
expect_rc 0 custom-justified
run_body custom-hard "$three_json" 'Taille justifiée : trois fichiers liés' --max-lines 30 --max-files 2 --hard-max-lines 50 --hard-max-files 10
expect_rc 1 custom-hard
expect_out "plafond dur dépassé : 60 lignes, 3 fichiers (plafond 50 / 10)" custom-hard
# Variables d'environnement documentées ; l'option l'emporte.
RC=0
PR_SCOPE_MAX_LINES=10 PR_SCOPE_HARD_MAX_LINES=40 bash "$script" --files "$tmp/custom-limits/files.json" >"$tmp/env.out" 2>&1 || RC=$?
OUT="$(cat "$tmp/env.out")"
expect_rc 1 env-config
expect_out "plafond dur dépassé : 60 lignes, 3 fichiers (plafond 40 / 50)" env-config
RC=0
PR_SCOPE_MAX_LINES=10 bash "$script" --files "$tmp/custom-limits/files.json" --max-lines 1000 >"$tmp/env.out" 2>&1 || RC=$?
OUT="$(cat "$tmp/env.out")"
expect_rc 0 env-overridden-by-option
cases=$((cases + 6))

# 8 bis. Configuration invalide : code 2, rien n'est jugé (fail-closed), y compris par variable.
expect_usage hard-below-soft --files "$tmp/custom-limits/files.json" --max-lines 500 --hard-max-lines 100
expect_usage hard-files-below-soft --files "$tmp/custom-limits/files.json" --max-files 20 --hard-max-files 10
expect_usage bad-hard-lines --files "$tmp/custom-limits/files.json" --hard-max-lines abc
expect_usage negative-hard-files --files "$tmp/custom-limits/files.json" --hard-max-files -1
for bad_env in PR_SCOPE_MAX_LINES PR_SCOPE_MAX_FILES PR_SCOPE_HARD_MAX_LINES PR_SCOPE_HARD_MAX_FILES; do
  for bad_value in abc '' 1.5; do
    RC=0
    env "$bad_env=$bad_value" bash "$script" --files "$tmp/custom-limits/files.json" >"$tmp/env.out" 2>&1 || RC=$?
    [[ "$RC" == "2" ]] || fail "reason=invalid_env_not_closed var=$bad_env value=$bad_value rc=$RC"
    if grep -qE '^(OK|FAIL|WARN|INFO)' "$tmp/env.out"; then fail "reason=invalid_env_judged var=$bad_env"; fi
  done
done
RC=0
bash "$script" --files "$tmp/custom-limits/files.json" --body "$tmp/absent.txt" >/dev/null 2>&1 || RC=$?
[[ "$RC" == "2" ]] || fail "reason=unreadable_body_not_closed rc=$RC"
cases=$((cases + 5))

# 8 ter. --strict (merges automatiques pi-merge.sh et factory-merge) : ancienne politique, aucune
#        exclusion, aucun refus levé par une justification ou une exception.
run_body strict-justified "$code_file" $'Taille justifiée : x\nException plafond : génération — x' --strict
expect_rc 1 strict-justified
expect_out "plafond dur dépassé : 450 lignes" strict-justified
run_case strict-doc '[{"path":"docs/operations/notes-review.md","additions":450,"deletions":0}]' --strict
expect_rc 1 strict-doc
run_case strict-lock '[{"path":"package-lock.json","additions":450,"deletions":0}]' --strict
expect_rc 1 strict-lock
expect_out "exclu 0 lignes / 0 fichiers (aucun)" strict-lock
run_case strict-ok "$at_limits_json" --strict
expect_rc 0 strict-ok
cases=$((cases + 4))

# 9. Les autres entrées de la liste réservée : nom de fichier exact, motif et
#    catégorie store de secrets.
run_case reserved-exact '[{"path":"scripts/optio/pi-release.json","additions":1,"deletions":0}]'
expect_rc 1 reserved-exact
expect_out "scripts/optio/pi-release.json" reserved-exact
run_case reserved-glob '[{"path":".claude/settings.local.json","additions":1,"deletions":0}]'
expect_rc 1 reserved-glob
expect_out ".claude/settings*" reserved-glob
run_case secretstore-file '[{"path":"k8s/applications/platform/example/secretstore.yaml","additions":1,"deletions":0}]'
expect_rc 1 secretstore-file
expect_out "secretstore" secretstore-file
cases=$((cases + 3))

# 10. Un nom de fichier qui contient un mot réservé sans être un manifest Kubernetes
#     n'est pas refusé : la catégorie porte sur les objets, pas sur la prose.
run_case not-a-manifest '[{"path":"docs/operations/secrets-drill-d1-pg-shared-role.md","additions":1,"deletions":0}]'
expect_rc 0 not-a-manifest
expect_out "OK" not-a-manifest
cases=$((cases + 1))

# 11. Entrées tolérées : tableau JSON nu, additions ou suppressions absentes,
#     chemin contenant un espace.
run_case bare-array '[{"path":"docs/operations/notes-review.md","additions":1,"deletions":0}]'
expect_rc 0 bare-array
run_case missing-counts '[{"path":"docs/operations/notes-review.md"}]'
expect_rc 0 missing-counts
run_case spaced-path '[{"path":"docs/operations/une note.md","additions":2,"deletions":0}]'
expect_rc 0 spaced-path
expect_out "OK" spaced-path
cases=$((cases + 3))

printf '%s\n' '{"files":[]}' >"$tmp/empty.json"
printf '%s\n' 'pas du json' >"$tmp/broken.json"
printf '%s\n' '{"files":[{"additions":1,"deletions":0}]}' >"$tmp/empty-path.json"
expect_usage missing-files --max-lines 10
expect_usage unknown-flag --files "$tmp/empty.json" --unknown
expect_usage bad-max-lines --files "$tmp/empty.json" --max-lines abc
expect_usage negative-max-files --files "$tmp/empty.json" --max-files -1
expect_usage unreadable-file --files "$tmp/absent.json"
expect_usage broken-json --files "$tmp/broken.json"
expect_usage empty-path --files "$tmp/empty-path.json"
cases=$((cases + 7))

# 13. Sortie stable : deux exécutions donnent le même octet.
run_case stable '[{"path":"k8s/infrastructure/auth/x.yaml","additions":3,"deletions":0}]'
first_rc=$RC
bash "$script" --files "$tmp/stable/files.json" >"$tmp/stable/out2" 2>/dev/null || true
cmp -s "$tmp/stable/out" "$tmp/stable/out2" || fail "reason=unstable_output case=stable"
[[ "$first_rc" == "1" ]] || fail "reason=unexpected_rc case=stable want=1 got=$first_rc"
cases=$((cases + 1))

# 13 bis. Sans `tr`, ou avec un `tr` en échec, le script s'arrête en erreur : il ne laisse rien passer.
mkdir -p "$tmp/bin-no-tr" "$tmp/bin-bad-tr"
for tool in bash jq cat sed grep head; do
  tool_path=$(command -v "$tool") || fail "reason=tool_missing tool=$tool"
  ln -s "$tool_path" "$tmp/bin-no-tr/$tool"
done
printf '#!/bin/sh\nexit 1\n' >"$tmp/bin-bad-tr/tr"
chmod +x "$tmp/bin-bad-tr/tr"
printf '%s\n' '[{"path":"k8s/applications/x/ClusterRole.yaml","additions":1,"deletions":0}]' >"$tmp/tr.json"
for tr_path in "$tmp/bin-no-tr" "$tmp/bin-bad-tr:$PATH"; do
  RC=0
  PATH="$tr_path" bash "$script" --files "$tmp/tr.json" >"$tmp/tr.out" 2>&1 || RC=$?
  OUT=$(cat "$tmp/tr.out")
  ERR=$OUT
  expect_rc 2 "tr-unusable"
  expect_out "tr indisponible" "tr-unusable"
  cases=$((cases + 1))
done

# 13 ter. Contrôle statique du dépôt : la règle de nom ne lit pas le contenu. Tout manifeste suivi sous k8s/
#         qui déclare un des objets ci-dessous (apiVersion et kind au même niveau) doit être réservé par son
#         chemin ou son nom. Une référence (roleRef, secretStoreRef, subjects) ne déclare rien. Fermé par défaut :
#         un manifeste dont une clé kind ne porte pas un identifiant simple sur sa ligne doit l'être aussi.
guarded_kinds='ValidatingAdmissionPolicy|ValidatingAdmissionPolicyBinding|MutatingAdmissionPolicy|MutatingAdmissionPolicyBinding'
guarded_kinds+='|ValidatingWebhookConfiguration|MutatingWebhookConfiguration|ValidatingPolicy|MutatingPolicy|ClusterPolicy'
guarded_kinds+='|PolicyException|Role|ClusterRole|RoleBinding|ClusterRoleBinding|SecretStore|ClusterSecretStore'
cat >"$tmp/declares.awk" <<'AWK'
function reset(   k) { for (k in api) delete api[k]; for (k in seen) delete seen[k] }
function close_from(n,   k) {
  for (k in api) if (k + 0 >= n) delete api[k]
  for (k in seen) if (k + 0 >= n) delete seen[k]
}
function hit() { print FILENAME; found = 1 }
function braces(s,   t) { t = s; return gsub(/[{[]/, "", t) - gsub(/[]}]/, "", t) }
# YAML : vrai si la ligne porte une forme que la lecture par type ne sait pas suivre.
function irregular(s,   rest, v, kindkey) {
  if (s ~ /\r/) return 1
  if (s ~ /^---[[:space:]]+[^#[:space:]]/) return 1
  if (s ~ /^[[:space:]]*(-[[:space:]]+)*\?([[:space:]]*$|[[:space:]]+([&!*|>[{]|["\047]?(kind|apiVersion)|"[^"]*\\([xuU]|$)))/) return 1
  if (s ~ /(^[[:space:]]*(-[[:space:]]+)*|[{,][[:space:]]*)"[^"]*\\[xuU][0-9A-Fa-f][^"]*"[[:space:]]*:/) return 1
  if (s ~ /(^[[:space:]]*(-[[:space:]]+)*|[{,][[:space:]]*)[&!][^[:space:]]*[[:space:]]+["\047]?(kind|apiVersion)["\047]?[[:space:]]*:/) return 1
  if (s ~ /^[[:space:]]*(-[[:space:]]+)*<<[[:space:]]*:/) return 1
  kindkey = 0; rest = s
  while (match(rest, /(^|[[:space:]{[,?"\047-])kind["\047]?[[:space:]]*:/)) {
    v = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH); kindkey = 1
    if (v ~ /["\047][[:space:]]*:$/ || v ~ /[[:space:]]:$/) return 1
    if (rest !~ /^[[:space:]]+["\047]?[A-Za-z][A-Za-z0-9._-]*["\047]?[[:space:]]*([,}\]].*|[[:space:]]#.*)?$/) return 1
  }
  if (depth > 0) { depth += braces(s); if (kindkey) return 1 }
  else if (s ~ /^[[:space:]]*(-[[:space:]]+)*([^[:space:]#"\047][^:]*:[[:space:]]+)?([&!][^[:space:]]*[[:space:]]+)*[{[]/) {
    depth = braces(s); if (depth > 0 && kindkey) return 1
  }
  return 0
}
# JSON : clé échappée, valeur de kind échappée ou hors de sa ligne.
function irregular_json(s) {
  if (s ~ /"[^"]*\\u[^"]*"[[:space:]]*:/) return 1
  if (s ~ /"kind"[[:space:]]*:[[:space:]]*("[^"]*\\|$)/) return 1
  return s ~ /"kind"[[:space:]]*$/
}
FNR == 1 { reset(); found = 0; depth = 0 }
found { next }
{
  line = $0; sub(/\r$/, "", line); sub(/^\357\273\277/, "", line)
  if (line ~ /^[[:space:]]*(#|$)/) next
  if (line ~ /^---/) depth = 0
  if ((tolower(FILENAME) ~ /\.json$/) ? irregular_json(line) : irregular(line)) { hit(); next }
  gsub(/["\047]/, "", line)
  if (line ~ /^---/) { reset(); next }
  if (line ~ /^[[:space:]]*(#|$)/) next
  match(line, /^[[:space:]]*(-[[:space:]]+)*/); n = RLENGTH; item = (substr(line, 1, n) ~ /-/)
  body = substr(line, n + 1)
  close_from(item ? n : n + 1)
  k = (body ~ ("(^|[{,][[:space:]]*)kind:[[:space:]]*(" kinds ")[[:space:]]*([,}#]|$)"))
  a = (body ~ /(^|[{,][[:space:]]*)apiVersion[[:space:]]*:/)
  if (body ~ /^[{[]/) { if (k && a) hit(); next }
  if (a) api[n] = 1
  if (k) seen[n] = 1
  if ((n in api) && (n in seen)) hit()
}
AWK
# Liste, sur la sortie, les fichiers (chemins relatifs lus sur l'entrée, séparés par NUL) non réservés.
unreserved_declarations() {
  local root=$1 path
  (cd "$root" && LC_ALL=C xargs -0 awk -v kinds="$guarded_kinds" -f "$tmp/declares.awk") >"$tmp/declaring" ||
    fail "reason=declaration_scan_failed"
  [[ -s "$tmp/declaring" ]] || fail "reason=declaration_scan_empty"
  jq -Rn '[inputs | {path: ., additions: 0, deletions: 0}]' <"$tmp/declaring" >"$tmp/declaring.json"
  bash "$script" --files "$tmp/declaring.json" >"$tmp/declaring.out" 2>&1 || true
  while IFS= read -r path; do
    grep -E '^FAIL: (chemin|fichier) réservé ' "$tmp/declaring.out" | grep -F " : $path" >/dev/null ||
      printf '%s\n' "$path"
  done <"$tmp/declaring"
}

# Contre-exemples : formes à voir (indentation, guillemets, liste, flux, JSON) et références à ignorer.
fixtures="$tmp/fixtures"
mkdir -p "$fixtures"
printf 'apiVersion: v1\nkind: ServiceAccount\n---\napiVersion: rbac.authorization.k8s.io/v1\nkind: Role\n' >"$fixtures/second-doc.yaml"
printf 'kind: List\nitems:\n  - kind: "ClusterRoleBinding"\n    metadata:\n      name: x\n    apiVersion: rbac.authorization.k8s.io/v1\n' >"$fixtures/list.yaml"
printf "  'apiVersion': admissionregistration.k8s.io/v1\n  'kind': 'ValidatingWebhookConfiguration' # x\n" >"$fixtures/indented.yaml"
printf -- '- {apiVersion: external-secrets.io/v1, kind: ClusterSecretStore}\n' >"$fixtures/flow.yaml"
printf '{\n  "apiVersion": "v1",\n  "kind": "PolicyException"\n}\n' >"$fixtures/object.json"
printf 'apiVersion : rbac.authorization.k8s.io/v1\nkind: Role\n' >"$fixtures/spaced-api.yaml"
printf '\357\273\277apiVersion: rbac.authorization.k8s.io/v1\nkind: Role\n' >"$fixtures/bom.yaml"
printf 'kind: Deployment\nx: {group: "a", kind: Secret}\ny: "kind: z" # x\nz:\n  - kind: "Service" # |\n' >"$fixtures/plain.yaml"
printf '{\n  "kind": "Deployment",\n  "a": "\\u00e9"\n}\n' >"$fixtures/plain.json"
printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\nspec:\n  secretStoreRef:\n    kind: ClusterSecretStore\nroleRef:\n  kind: Role\nsubjects:\n- kind: Role\n' >"$fixtures/references.yaml"
seen_fixtures=$(printf '%s\0' second-doc.yaml list.yaml indented.yaml flow.yaml object.json spaced-api.yaml bom.yaml references.yaml plain.yaml plain.json |
  unreserved_declarations "$fixtures")
[[ "$seen_fixtures" == $'second-doc.yaml\nlist.yaml\nindented.yaml\nflow.yaml\nobject.json\nspaced-api.yaml\nbom.yaml' ]] ||
  fail "reason=declaration_scan_fixtures seen=${seen_fixtures//$'\n'/,}"
cases=$((cases + 1))

# Formes que le contrôle ne sait pas lire : réservées par défaut, sans regarder le type déclaré.
irregular=()
irregular_case() {  # name, printf format
  # shellcheck disable=SC2059  # le format est le contenu du cas
  printf -- "$2" >"$fixtures/$1"
  irregular+=("$1")
}
irregular_case anchor.yaml 'kind: &a ClusterRole\n'
irregular_case alias.yaml 'kind: *a\n'
irregular_case type-tag.yaml 'kind: !!str ClusterRole\n'
irregular_case literal.yaml 'kind: |-\n  ClusterRole\n'
irregular_case folded.yaml 'kind: >-\n  ClusterRole\n'
irregular_case escaped-value.yaml 'kind: "Cluster\\x52ole"\n'
irregular_case next-line.yaml 'kind:\n  ClusterRole\n'
irregular_case flow-lines.yaml 'x: {name: a,\n  kind: ClusterRole}\n'
irregular_case flow-open.yaml '- {kind: ClusterRole,\n   name: a}\n'
irregular_case spaced.yaml 'kind : ClusterRole\n'
irregular_case quoted-key.yaml '"kind": ClusterRole\n'
irregular_case marker-line.yaml '--- {kind: ClusterRole}\n'
irregular_case complex-key.yaml '? kind\n: ClusterRole\n'
irregular_case escaped-key.yaml '"k\\x69nd": ClusterRole\n'
irregular_case complex-escaped.yaml '? "k\\x69nd"\n: ClusterRole\n'
irregular_case merge-key.yaml 'x:\n  <<: *base\n'
irregular_case tagged-key.yaml '!!str apiVersion: v1\n'
irregular_case lone-cr.yaml 'a: 1\rkind: ClusterRole\n'
irregular_case escaped-key.json '{\n  "k\\u0069nd": "ClusterRole"\n}\n'
irregular_case escaped-value.json '{\n  "kind": "Cluster\\u0052ole"\n}\n'
irregular_case value-next-line.json '{\n  "kind":\n  "ClusterRole"\n}\n'
irregular_case colon-next-line.json '{\n  "kind"\n  : "ClusterRole"\n}\n'
seen_fixtures=$(printf '%s\0' "${irregular[@]}" | unreserved_declarations "$fixtures")
[[ "$seen_fixtures" == "$(printf '%s\n' "${irregular[@]}")" ]] ||
  fail "reason=irregular_form_missed seen=${seen_fixtures//$'\n'/,}"
cases=$((cases + ${#irregular[@]}))

# Manifestes suivis, extension sans égard à la casse.
manifest_files() {
  git -C "$1" ls-files -z -- ':(icase)k8s/*.yaml' ':(icase)k8s/*.yml' ':(icase)k8s/*.json'
}
cased="$tmp/cased"
mkdir -p "$cased/k8s"
for name in a.YAML b.Yml d.yaml; do printf 'kind : x\n' >"$cased/k8s/$name"; done
printf '{"kind":\n"x"}\n' >"$cased/k8s/c.JSON"
printf '{"kind": "x"}\n' >"$cased/k8s/e.JSON"
(
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  git -C "$cased" init -q && git -C "$cased" add k8s
  manifest_files "$cased" | unreserved_declarations "$cased"
) >"$tmp/cased.out" || fail "reason=cased_scan_failed"
[[ "$(<"$tmp/cased.out")" == $'k8s/a.YAML\nk8s/b.Yml\nk8s/c.JSON\nk8s/d.yaml' ]] ||
  fail "reason=cased_extension_missed seen=$(tr '\n' , <"$tmp/cased.out")"
cases=$((cases + 1))

open_declarations=$(manifest_files "$repo_root" | unreserved_declarations "$repo_root")
[[ -z "$open_declarations" ]] ||
  fail "reason=declaration_not_reserved paths=${open_declarations//$'\n'/,}"
cases=$((cases + 1))

# 13 quater. Les listes de tests bash décident de ce que la CI joue. Ajouter des lignes reste libre ; une ligne
#            retirée ou modifiée, un renommage, une suppression ou un diff illisible rendent la PR réservée.
for test_list in scripts/check-bash-tests.list scripts/check-bash-tests-ci.list; do
  entry="{\"path\":\"$test_list\""
  run_case "list-add-${test_list##*/}" "[$entry,\"additions\":2,\"deletions\":0}]"
  expect_rc 0 "list-add-${test_list##*/}"
  cases=$((cases + 1))
  # retrait, modification, suppression du fichier ; renommage (l’ancien chemin arrive à 0/0) ; compteurs absents.
  for change in ',"additions":0,"deletions":1' ',"additions":1,"deletions":1' ',"additions":0,"deletions":180' \
    ',"additions":0,"deletions":0' '' ',"additions":2' ',"additions":2,"deletions":null'; do
    run_case "list-change-$cases" "[$entry$change}]"
    expect_rc 1 "list-change-$cases"
    expect_out "chemin réservé ($test_list" "list-change-$cases"
    cases=$((cases + 1))
  done
done

# 14. La liste des chemins réservés du script est celle de l'étape 7
#     (docs/operations/optio-intake.md, étape 7). Les deux listes doivent rester
#     identiques : le test échoue si l'une change sans l'autre.
reserved_block="$(awk '
  index($0, "(.github/") && !started { started = 1 }
  started { print }
  started && index($0, "secret store file)") { exit }
' "$intake")"
[[ -n "$reserved_block" ]] ||
  fail "reason=consigne_list_not_found file=docs/operations/optio-intake.md"
normalized="$(printf '%s' "$reserved_block" | tr '\n' ' ' | tr -s ' ')"
path_part="${normalized%%any *}"
tail_part="${normalized#*any }"
tail_part="${tail_part%%;*}"
doc_paths="$(printf '%s' "$path_part" | tr ',' '\n' |
  sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '1s/^(//' | grep -v '^$' || true)"
script_paths="$(sed -n '/^readonly RESERVED_PATHS=(/,/^)/p' "$script" |
  grep -o "'[^']*'" | tr -d "'")"
[[ -n "$doc_paths" ]] || fail "reason=consigne_paths_empty"
[[ -n "$script_paths" ]] || fail "reason=script_paths_empty"
if ! diff -u <(printf '%s\n' "$doc_paths" | sort) <(printf '%s\n' "$script_paths" | sort) \
  >"$tmp/reserved.diff" 2>&1; then
  cat "$tmp/reserved.diff" >&2
  fail "reason=reserved_list_out_of_sync file=docs/operations/optio-intake.md"
fi
# CODEOWNERS porte les mêmes chemins (PLT-1064) ; il reste sans effet tant qu'aucun ruleset ne l'exige.
while IFS= read -r reserved; do
  grep -Fxq -- "/$reserved @SmadjaPaul" "$repo_root/.github/CODEOWNERS" ||
    fail "reason=reserved_path_missing_in_codeowners path=$reserved"
done <<<"$script_paths"
# PLT-915 : la consigne CORRECTION (seconde copie de la liste) est retirée avec les tâches
# [CORRIGE] ; la liste de l'étape 7 reste la seule copie vérifiée.
for keyword in rbac role rolebinding 'policy exception' 'admission policy' app-test.yaml 'secret store'; do
  grep -Fq -- "$keyword" <<<"$tail_part" ||
    fail "reason=consigne_category_missing keyword=$keyword"
done
for pattern in rbac role secretstore secret-store exception policy-exception policyexception policy_exception \
  admissionpolicy admission-policy admission_policy -admission. app-test.yaml app-test.yml; do
  grep -Fq -- "'$pattern'" "$script" ||
    fail "reason=reserved_file_pattern_missing pattern=$pattern"
done
cases=$((cases + 1))

# 8 quater. Revue adverse : --strict ignore les variables et options de seuil ; documentation restreinte ;
# plafond du volume exclu ; stats invalides ; gabarit non rempli ; voies de merge automatique en --strict.
docs_big='[{"path":"docs/x.md","additions":2000,"deletions":0}]'
PR_SCOPE_MAX_LINES=100000 PR_SCOPE_HARD_MAX_LINES=100000 run_case strict-env "$docs_big" --strict
expect_rc 1 strict-env
expect_out "plafond dur dépassé" strict-env
run_case strict-opts "$code_file" --strict --max-lines 100000 --hard-max-lines 100000
expect_rc 1 strict-opts
PR_SCOPE_MAX_LINES=100000 PR_SCOPE_HARD_MAX_LINES=100000 run_case strict-env-code "$code_hard" --strict
expect_rc 1 strict-env-code
expect_out "seuils 400/15" strict-env-code
cases=$((cases + 4))
for doc_counted in docs/run.sh .claude/agents/reviewer.md scripts/optio/prompts/x.md app/README.md app/fixtures/x.yaml tests/../app/testdata/x.json; do
  run_case "counted-${doc_counted//\//_}" "[{\"path\":\"$doc_counted\",\"additions\":450,\"deletions\":0}]"
  expect_rc 1 "counted-${doc_counted//\//_}"
  expect_out "exclu 0 lignes / 0 fichiers (aucun)" "counted-${doc_counted//\//_}"
  cases=$((cases + 1))
done
for doc_excluded in README.md docs/a/b/c.md tests/fixtures/x.json tests/e2e/testdata/x.json; do
  run_case "excluded-${doc_excluded//\//_}" "[{\"path\":\"$doc_excluded\",\"additions\":450,\"deletions\":0}]"
  expect_rc 0 "excluded-${doc_excluded//\//_}"
  cases=$((cases + 1))
done
run_case excluded-cap '[{"path":"docs/x.md","additions":4501,"deletions":0}]'
expect_rc 1 excluded-cap
expect_out "volume exclu (générés + documentation) trop gros" excluded-cap
run_body excluded-cap-exception '[{"path":"docs/x.md","additions":4501,"deletions":0}]' 'Exception plafond : génération — export'
expect_rc 1 excluded-cap-exception
expect_out "volume exclu au-dessus du plafond avec exception réservée" excluded-cap-exception
run_case excluded-cap-ok '[{"path":"docs/x.md","additions":4500,"deletions":0}]'
expect_rc 0 excluded-cap-ok
cases=$((cases + 3))
run_case negative-stats '[{"path":"scripts/x.sh","additions":-500,"deletions":10}]'
expect_rc 2 negative-stats
run_case fractional-stats '[{"path":"scripts/x.sh","additions":1.5,"deletions":0}]'
expect_rc 2 fractional-stats
run_case text-stats '[{"path":"scripts/x.sh","additions":"many","deletions":0}]'
expect_rc 2 text-stats
run_case huge-stats-1e300 '[{"path":"scripts/x.sh","additions":1e300,"deletions":0}]'
expect_rc 2 huge-stats-1e300
run_case huge-stats-int64 '[{"path":"scripts/x.sh","additions":9223372036854775807,"deletions":0}]'
expect_rc 2 huge-stats-int64
cases=$((cases + 5))
run_body template-justified "$code_file" 'Taille justifiée : <explication>'
expect_rc 1 template-justified
run_body template-justified-bold "$code_file" '**Taille justifiée :** <explication>'
expect_rc 1 template-justified-bold
run_body real-justified "$code_file" 'Taille justifiée : un seul sujet <explication> comprise'
expect_rc 0 real-justified
cases=$((cases + 3))
# Le mergeur factory passe par pr-gate.sh, qui transmet --strict à pr-scope-check.sh.
grep -qF -- 'pr-scope-check.sh" --strict' "$repo_root/scripts/optio/pi-merge.sh" || fail "reason=merge_lane_not_strict file=pi-merge.sh"
grep -qF -- 'GATE, "--strict"' "$repo_root/scripts/optio/factory-merge-decide.mjs" || fail "reason=merge_lane_not_strict file=factory-merge-decide.mjs"
grep -qF -- '"--strict", "--pull"' "$repo_root/scripts/optio/local-review.mjs" || fail "reason=local_review_not_strict"
cases=$((cases + 1))

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "$test_file" || fail "reason=shellcheck_failed"
fi

echo "OPTIO_PR_SCOPE_CHECK=PASS cases=$cases"
