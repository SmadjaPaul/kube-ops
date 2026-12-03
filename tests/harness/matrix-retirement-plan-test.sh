#!/usr/bin/env bash
# PLT-730 : répétition à blanc de la procédure d'export et de retrait de Matrix.
#
# Le lot PLT-730 est documentaire : le plan de retrait est un manifeste
# (docs/operations/matrix-retirement-manifest.json), la procédure est
# docs/operations/matrix-export-retirement.md. Ce test relit le plan à blanc sur
# un inventaire synthétique : le périmètre couvre les ressources déclarées en
# Git, l'ordre et les dépendances sont cohérents, le plan refuse un retrait
# hors périmètre et un export incomplet. Aucun cluster, aucun réseau, aucun
# secret, aucune donnée personnelle : rien n'est exécuté.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifest="$root/docs/operations/matrix-retirement-manifest.json"
procedure="$root/docs/operations/matrix-export-retirement.md"
fixture="$root/tests/fixtures/matrix-retirement/inventory-complete.json"
bash_list="$root/scripts/check-bash-tests.list"

command -v jq >/dev/null || { echo "MATRIX_RETIREMENT=BLOCKED reason=jq_required"; exit 2; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "MATRIX_RETIREMENT=FAIL $*" >&2; exit 1; }
for file in "$manifest" "$procedure" "$fixture"; do
  [[ -f "$file" ]] || fail "reason=missing_file path=${file#"$root"/}"
done

# --- le moteur du plan à blanc -------------------------------------------------
# Lecture seule : un inventaire candidat et le manifeste. Le plan refuse hors
# périmètre et export incomplet ; il n'autorise jamais l'exécution.
cat >"$tmp/plan.jq" <<'JQ'
def key: "\(.kind)/\(.namespace)/\(.name)";
def flat: [.[] | .kind as $k | .namespace as $ns | .names[] | {kind:$k, namespace:$ns, name:.}];
$inv[0] as $inv | $man[0] as $m
| ($m.steps | flat) as $scope | ($scope | map(key)) as $keys
| ($inv.removals | flat) as $removals
| ([$removals[] | select(. as $r | ($keys | index($r | key)) == null)]) as $oos
| ($m.export_artifacts) as $req | ($inv.export.artifacts // []) as $arts
| ([$req[] | select(. as $id | ($arts | map(select(.id == $id and .complete == true)) | length) == 0)]) as $missing
| if ($oos | length) > 0 then
    {status: "REFUSED", reason: "out_of_scope", resources: ($oos | map(key))}
  elif ($missing | length) > 0 then
    {status: "REFUSED", reason: "export_incomplete", artifacts: $missing}
  else
    {status: "DRY_RUN", execution: "forbidden", resources: ($removals | length),
     pruned: ([$m.steps[] | select(.effect == "prune-unprotected") | .names | length] | add // 0), kept: ([$m.steps[] | select(.effect == "kept-prune-false-delete-false") | .names | length] | add // 0), released: ([$m.steps[] | select(.effect == "blueprint-absent" or .effect == "removed-application") | .names | length] | add // 0),
     steps: ($m.steps | sort_by(.order) | map({order, id, action, class, effect}))}
  end
| if .status == "REFUSED" then
    "MATRIX_RETIREMENT_PLAN=REFUSED reason=\(.reason)",
    ((.resources // [])[] | "MATRIX_RETIREMENT_REFUSED resource=\(.)"),
    ((.artifacts // [])[] | "MATRIX_RETIREMENT_REFUSED artifact=\(.)")
  else
    "MATRIX_RETIREMENT_PLAN=\(.status) execution=\(.execution) resources=\(.resources) pruned=\(.pruned) kept=\(.kept) released=\(.released)",
    (.steps[] | "STEP \(.order) \(.id) action=\(.action) class=\(.class) effect=\(.effect)")
  end
JQ

plan() { # <inventaire> : rend le plan à blanc, n'exécute rien
  jq -nr --slurpfile inv "$1" --slurpfile man "$manifest" -f "$tmp/plan.jq"
}

# --- contrat du manifeste ------------------------------------------------------
schema="$(jq -r '.schemaVersion' "$manifest")"
[[ "$schema" == "kube-ops/matrix-retirement-plan/v1" ]] || fail "reason=bad_schema schema=$schema"
gates="$(jq -r '[.gates[].id] | sort | join(",")' "$manifest")"
[[ "$gates" == "portable-export-complete,restorable-backup,usage-decision" ]] ||
  fail "reason=bad_gates gates=$gates"
[[ "$(jq -r '.steps | length' "$manifest")" -ge 1 ]] || fail "reason=no_steps"

# Ordres uniques et dépendances connues, toutes antérieures à l'étape.
problems="$(jq -r '
  . as $m | ($m.steps | map({key: .id, value: .order}) | from_entries) as $o
  | ($m.gates | map(.id)) as $g
  | (if ($m.steps | map(.order) | length) == ($m.steps | map(.order) | unique | length) then [] else [{problem: "duplicate_order"}] end)
  + [ $m.steps[] as $s | $s.depends_on[] as $d
      | select($o[$d] == null and ($g | index($d)) == null)
      | {problem: "unknown_dependency", step: $s.id, dependency: $d} ]
  + [ $m.steps[] as $s | $s.depends_on[] as $d
      | select($o[$d] != null and $o[$d] >= $s.order)
      | {problem: "dependency_not_earlier", step: $s.id, dependency: $d} ]
  | .[] | "\(.problem) \(.step // "-") \(.dependency // "-")"
' "$manifest")"
[[ -z "$problems" ]] || fail "reason=inconsistent_plan problems=$problems"

# Le périmètre couvre chaque fichier déclaré par l'app et par l'infrastructure.
mapfile -t app_files < <(grep -E '^[[:space:]]+- .*\.yaml$' "$root/k8s/applications/platform/matrix/kustomization.yaml" | sed -E 's/^[[:space:]]+- //')
scope_files=()
for file in "${app_files[@]}"; do scope_files+=("k8s/applications/platform/matrix/$file"); done
scope_files+=(
  k8s/applications/platform/matrix/values.yaml k8s/applications/platform/matrix/argocd-app.yaml
  k8s/applications/platform/kustomization.yaml scripts/affected-tests.conf
  k8s/infrastructure/auth/authentik/extra/blueprints/apps-matrix-mas.yaml
  k8s/infrastructure/auth/authentik/extra/matrix-mas-oidc-externalsecret.yaml
  k8s/infrastructure/controllers/velero/schedules/daily-matrix.yaml
  k8s/infrastructure/network/policies/clusterwide/allow-matrix-mas-oidc-egress.yaml)
for path in "${scope_files[@]}"; do
  jq -e --arg p "$path" '[.steps[].source[]] | index($p) != null' "$manifest" >/dev/null ||
    fail "reason=declared_file_not_in_scope path=$path"
done
while IFS= read -r path; do
  git -C "$root" ls-files --error-unmatch "$path" >/dev/null 2>&1 ||
    fail "reason=source_not_tracked path=$path"
done < <(jq -r '.steps[].source[]' "$manifest" | sort -u)

# L'inventaire synthétique couvre exactement le périmètre déclaré.
diff <(jq -r '.removals[] | .kind as $k | .namespace as $ns | .names[] | "\($k)/\($ns)/\(.)"' "$fixture" | sort) \
  <(jq -r '.steps[] | .kind as $k | .namespace as $ns | .names[] | "\($k)/\($ns)/\(.)"' "$manifest" | sort) \
  >"$tmp/scope.diff" || fail "reason=fixture_scope_mismatch detail=$(tr '\n' ' ' <"$tmp/scope.diff")"

# --- le plan à blanc, export complet ------------------------------------------
plan "$fixture" >"$tmp/out"
grep -Fq "MATRIX_RETIREMENT_PLAN=DRY_RUN execution=forbidden" "$tmp/out" || fail "reason=no_dry_run"
if grep -Fq "MATRIX_RETIREMENT_PLAN=REFUSED" "$tmp/out"; then fail "reason=unexpected_refusal"; fi
if grep -Eqi 'autoris|authorized' "$tmp/out"; then fail "reason=plan_authorizes_execution"; fi
read -r resources pruned kept released <<<"$(sed -n '1s/.* resources=\([0-9]*\) pruned=\([0-9]*\) kept=\([0-9]*\) released=\([0-9]*\).*/\1 \2 \3 \4/p' "$tmp/out")"
[[ "$((pruned + kept + released))" == "$resources" ]] ||
  fail "reason=unclassified_resources pruned=$pruned kept=$kept released=$released resources=$resources"
[[ "$kept" -ge 1 ]] || fail "reason=no_protected_state_in_plan"
orders="$(grep -o '^STEP [0-9]*' "$tmp/out" | awk '{print $2}' | paste -sd, -)"
expected="$(jq -r '[.steps[].order] | sort | map(tostring) | join(",")' "$manifest")"
[[ "$orders" == "$expected" ]] || fail "reason=plan_order_mismatch orders=$orders expected=$expected"

# --- refus 1 : retrait hors périmètre ------------------------------------------
jq '.removals += [{"kind":"Cluster","names":["pg-shared-homelab"],"namespace":"homelab"}]' \
  "$fixture" >"$tmp/out-of-scope.json"
plan "$tmp/out-of-scope.json" >"$tmp/out"
grep -Fq "MATRIX_RETIREMENT_PLAN=REFUSED reason=out_of_scope" "$tmp/out" ||
  fail "reason=out_of_scope_not_refused"
grep -Fq "MATRIX_RETIREMENT_REFUSED resource=Cluster/homelab/pg-shared-homelab" "$tmp/out" ||
  fail "reason=out_of_scope_resource_not_named"
if grep -Fq "MATRIX_RETIREMENT_PLAN=DRY_RUN" "$tmp/out"; then fail "reason=plan_after_refusal"; fi

# --- refus 2 : export incomplet -------------------------------------------------
jq 'del(.export.artifacts[2])' "$fixture" >"$tmp/export-missing.json"
plan "$tmp/export-missing.json" >"$tmp/out"
grep -Fq "MATRIX_RETIREMENT_PLAN=REFUSED reason=export_incomplete" "$tmp/out" ||
  fail "reason=missing_export_artifact_not_refused"
grep -Fq "MATRIX_RETIREMENT_REFUSED artifact=media-archive" "$tmp/out" ||
  fail "reason=missing_artifact_not_named"
jq '.export.artifacts[2].complete=false' "$fixture" >"$tmp/export-partial.json"
plan "$tmp/export-partial.json" >"$tmp/out"
grep -Fq "MATRIX_RETIREMENT_PLAN=REFUSED reason=export_incomplete" "$tmp/out" ||
  fail "reason=partial_export_not_refused"

# --- la procedure declare les trois notions, les refus et le retour arriere -----
for needle in "Sauvegarde restaurable" "Export portable" "Contrôle de complétude" \
  "Refus hors périmètre" "Refus export incomplet" "Retour arrière" \
  "n'exécute aucun export" "PLT-269" "PLT-717" "matrix-usage-report.sh" \
  "matrix-retirement-manifest.json"; do
  grep -Fq "$needle" "$procedure" || fail "reason=missing_procedure_content needle=$needle"
done
[[ "$(grep -c 'NOT_PROVEN' "$procedure")" -ge 3 ]] || fail "reason=gate_state_not_declared"
if grep -Eqi 'export effectué|suppression effectuée|retrait effectué|restauration réussie' "$procedure"; then
  fail "reason=procedure_claims_execution"
fi

# --- garde-fous ------------------------------------------------------------------
grep -qx 'tests/harness/matrix-retirement-plan-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"
for inert in "$manifest" "$fixture"; do
  if grep -qE '\b(curl|wget|kubectl|ssh|rsync|rclone|mc)\b' "$inert"; then
    fail "reason=network_or_cluster_call_detected file=${inert#"$root"/}"
  fi
done

echo "MATRIX_RETIREMENT=PASS cases=29"
