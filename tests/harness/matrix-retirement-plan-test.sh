#!/usr/bin/env bash
# PLT-730 : répétition à blanc de la procédure d'export et de retrait de Matrix.
#
# Le plan est un manifeste (docs/operations/matrix-retirement-manifest.json), la procédure
# est docs/operations/matrix-export-retirement.md. Ce test relit le plan à blanc sur un
# inventaire synthétique : phases et portes ne s'exigent pas en cercle, refus hors
# périmètre, cascade du Namespace, objet protégé, inventaire incomplet, export incomplet
# ou non vérifié (somme de contrôle, taille), et n'autorise jamais l'exécution.
# Aucun cluster, aucun réseau, aucun secret.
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
has() { grep -Fq "$1" "$2" || fail "reason=$3 needle=$1"; }
lacks() { ! grep -Eqi "$1" "$2" || fail "reason=$3"; }
for file in "$manifest" "$procedure" "$fixture"; do
  [[ -f "$file" ]] || fail "reason=missing_file path=${file#"$root"/}"
done

# --- le moteur du plan à blanc : lecture seule (inventaire candidat, manifeste), -
# refus hors périmètre, cascade, objet protégé, inventaire incomplet, export non vérifié.
cat >"$tmp/plan.jq" <<'JQ'
def key: "\(.kind)/\(.namespace)/\(.name)";
def flat: [.[] | .kind as $k | .namespace as $ns | .names[] | {kind:$k, namespace:$ns, name:.}];
def count($e): [.[] | select(.effect == $e) | .names | length] | add // 0;
def artifact_defect: if . == null then "missing" elif (.complete // false) != true then "complete"
  elif (.sha256 | type) != "string" then "sha256" elif ((.sha256 | test("^[0-9a-f]{64}$")) | not) then "sha256"
  elif (.bytes | type) != "number" then "bytes" elif .bytes <= 0 then "bytes" else null end;
$inv[0] as $inv | $man[0] as $m
| ($m.steps | flat) as $scope | ($scope | map(key)) as $keys
| ($inv.removals | flat) as $removals | ($removals | map(key)) as $rkeys
| ($m.protected_namespaces) as $pns | ($m.protected_objects) as $po
| ([$removals[] as $r | select($r.kind == "Namespace") | select([$pns[] | select(.name == $r.name)] | length > 0) | $r]) as $ns
| ([$removals[] as $r | select([$po[] | select(.kind == $r.kind and .namespace == $r.namespace and .name == $r.name)] | length > 0) | $r]) as $pohit
| ([$removals[] | select(. as $r | ($keys | index($r | key)) == null)]) as $oos
| ([$scope[] | select(. as $s | ($rkeys | index($s | key)) == null)]) as $unc
| ($m.export_artifacts) as $req | ($inv.export.artifacts // []) as $arts
| ([$req[] | . as $id | ($arts | map(select(.id == $id)) | .[0]) as $a | {id: $id, defect: ($a | artifact_defect)} | select(.defect != null)]) as $bad
| ([$po[] | select(. as $p | ($ns | map(.name) | index($p.namespace)) != null)]) as $casc
| if ($ns | length) > 0 then {status: "REFUSED", reason: "namespace_cascade", resources: ($ns | map(key)), cascade: ($casc | map(key))}
  elif ($pohit | length) > 0 then {status: "REFUSED", reason: "protected_object", resources: ($pohit | map(key))}
  elif ($oos | length) > 0 then {status: "REFUSED", reason: "out_of_scope", resources: ($oos | map(key))}
  elif ($unc | length) > 0 then {status: "REFUSED", reason: "inventory_incomplete", resources: ($unc | map(key))}
  elif ($bad | length) > 0 then {status: "REFUSED", reason: "export_incomplete", artifacts: $bad}
  else {status: "DRY_RUN", execution: "forbidden", resources: ($removals | length),
     pruned: ($m.steps | count("prune-unprotected")), released: (($m.steps | count("blueprint-absent")) + ($m.steps | count("removed-application"))),
     deleted: ($m.steps | count("explicit-deletion")), kept: ($m.steps | count("kept-until-proven")),
     phases: ($m.phases | sort_by(.order) | map({order, id, gates_before, gates_produced})),
     steps: ($m.steps | sort_by(.order) | map({order, id, phase, action, class, effect}))}
  end
| if .status == "REFUSED" then
    "MATRIX_RETIREMENT_PLAN=REFUSED reason=\(.reason)",
    ((.resources // [])[] | "MATRIX_RETIREMENT_REFUSED resource=\(.)"),
    ((.cascade // [])[] | "MATRIX_RETIREMENT_CASCADE victim=\(.)"),
    ((.artifacts // [])[] | "MATRIX_RETIREMENT_REFUSED artifact=\(.id) defect=\(.defect)")
  else
    "MATRIX_RETIREMENT_PLAN=\(.status) execution=\(.execution) resources=\(.resources) pruned=\(.pruned) released=\(.released) deleted=\(.deleted) kept=\(.kept)",
    (.phases[] | "PHASE \(.order) \(.id) gates_before=\(.gates_before | join("|")) gates_produced=\(.gates_produced | join("|"))"),
    (.steps[] | "STEP \(.order) \(.id) phase=\(.phase) action=\(.action) class=\(.class) effect=\(.effect)")
  end
JQ

plan() { jq -nr --slurpfile inv "$1" --slurpfile man "$manifest" -f "$tmp/plan.jq"; }

# --- contrat du manifeste : schéma, portes, phases, dépendances ----------------
[[ "$(jq -r '.schemaVersion' "$manifest")" == "kube-ops/matrix-retirement-plan/v1" ]] || fail "reason=bad_schema"
[[ "$(jq -r '[.gates[].id] | sort | join(",")' "$manifest")" == "destructive-authorization,portable-export-complete,restorable-backup,usage-decision" ]] || fail "reason=bad_gates"
[[ "$(jq -r '.phases | length' "$manifest")" -eq 5 && "$(jq -r '.steps | length' "$manifest")" -ge 1 ]] || fail "reason=bad_shape"

# Un plan cohérent : ordres uniques, phases et dépendances connues et
# antérieures, et aucune porte exigée avant la phase qui la produit.
problems="$(jq -r '
  . as $m
  | ($m.steps | map({key: .id, value: .order}) | from_entries) as $o
  | ($m.phases | map({key: .id, value: .order}) | from_entries) as $po
  | ($m.phases | map(.id)) as $ph
  | ($m.gates | map({key: .id, value: .produced_by}) | from_entries) as $prod
  | (if ($m.steps | map(.order) | length) == ($m.steps | map(.order) | unique | length) then [] else [{problem: "duplicate_order"}] end)
  + [ $m.steps[] as $s | select(($ph | index($s.phase)) == null) | {problem: "unknown_phase", step: $s.id} ]
  + [ $m.steps[] as $s | $s.depends_on[] as $d | select($o[$d] == null or $o[$d] >= $s.order) | {problem: (if $o[$d] == null then "unknown_dependency" else "dependency_not_earlier" end), step: $s.id, dependency: $d} ]
  + [ $m.phases[] as $p | $p.gates_before[] as $g | select($prod[$g] == null or $po[$prod[$g]] >= $p.order) | {problem: (if $prod[$g] == null then "unknown_gate" else "circular_gate" end), phase: $p.id, gate: $g} ]
  + [ $m.phases[] as $p | select([$p.gates_before[] | select(. as $g | ($p.gates_produced | index($g)) != null)] | length > 0) | {problem: "self_produced_gate", phase: $p.id} ]
  | .[] | "\(.problem) \(.step // .phase // "-") \(.dependency // .gate // "-")"
' "$manifest")"
[[ -z "$problems" ]] || fail "reason=inconsistent_plan problems=$problems"

# --- séparation des portes : l'export ne dépend pas de la décision -------------
# decommission retire la sauvegarde, R2 et les credentials : elle exige la décision
# d'usage en propre, dans le manifeste comme dans la procédure.
gates_report="$(jq -r '
  . as $m
  | ($m.phases | map({key: .id, value: .order}) | from_entries) as $po
  | ($m.phases | sort_by(.order)) as $ps
  | {prepare_gates: ($m.phases[] | select(.id=="prepare") | .gates_before | length),
     decommission_gates: ($m.phases[] | select(.id=="decommission") | .gates_before),
     artifacts_ok: (($m.export_artifacts | sort) == ([$m.preparation[].produces[]] | sort)),
     ungated_steps: ([ $m.steps[] as $s | ($po[$s.phase]) as $o
         | ([$ps[] | select(.order <= $o) | .gates_before[]] | unique) as $g
         | select(($g | index("usage-decision")) == null or ($g | index("destructive-authorization")) == null)
         | $s.id ] | join(","))}
' "$manifest")"
[[ "$(jq -r '.prepare_gates' <<<"$gates_report")" == "0" ]] || fail "reason=prepare_phase_gated"
[[ "$(jq -r '.decommission_gates | index("usage-decision") != null' <<<"$gates_report")" == "true" ]] || fail "reason=decommission_without_usage_decision"
grep -qE '^\| 5 `decommission`.*`usage-decision`' "$procedure" || fail "reason=procedure_decommission_without_usage_decision"
[[ "$(jq -r '.artifacts_ok' <<<"$gates_report")" == "true" ]] || fail "reason=artifacts_not_produced_by_preparation"
[[ -z "$(jq -r '.ungated_steps' <<<"$gates_report")" ]] || fail "reason=missing_gate"

# --- le Namespace matrix n'est jamais supprimé, ses objets sont protégés --------
[[ "$(jq -r '[.steps[] | select(.kind == "Namespace")] | length' "$manifest")" == "0" ]] || fail "reason=namespace_deletion_in_plan"
[[ "$(jq -r '.protected_namespaces | map(.name) | join(",")' "$manifest")" == "matrix" ]] || fail "reason=namespace_not_protected"
[[ "$(jq -r '.protected_objects | map(select(.kind=="Secret" and .namespace=="matrix" and .name=="matrix-generated")) | length' "$manifest")" == "1" ]] || fail "reason=generated_secret_not_protected"

# --- le périmètre couvre chaque fichier déclaré par l'app et par l'infrastructure
mapfile -t app_files < <(grep -E '^[[:space:]]+- .*\.yaml$' "$root/k8s/applications/platform/matrix/kustomization.yaml" | sed -E 's/^[[:space:]]+- //')
scope_files=(); for file in "${app_files[@]}"; do scope_files+=("k8s/applications/platform/matrix/$file"); done
scope_files+=(k8s/applications/platform/kustomization.yaml scripts/affected-tests.conf k8s/infrastructure/auth/authentik/extra/blueprints/apps-matrix-mas.yaml k8s/infrastructure/auth/authentik/extra/matrix-mas-oidc-externalsecret.yaml k8s/infrastructure/controllers/velero/schedules/daily-matrix.yaml k8s/infrastructure/network/policies/clusterwide/allow-matrix-mas-oidc-egress.yaml)
for path in "${scope_files[@]}"; do
  jq -e --arg p "$path" '[.steps[].source[]] | index($p) != null' "$manifest" >/dev/null || fail "reason=declared_file_not_in_scope path=$path"
done
for path in $(jq -r '.steps[].source[], .preparation[].runbook' "$manifest" | sort -u); do
  git -C "$root" ls-files --error-unmatch "$path" >/dev/null 2>&1 || fail "reason=source_not_tracked path=$path"
done

# L'inventaire synthétique couvre exactement le périmètre déclaré.
diff <(jq -r '.removals[] | .kind as $k | .namespace as $ns | .names[] | "\($k)/\($ns)/\(.)"' "$fixture" | sort) \
  <(jq -r '.steps[] | .kind as $k | .namespace as $ns | .names[] | "\($k)/\($ns)/\(.)"' "$manifest" | sort) \
  >"$tmp/scope.diff" || fail "reason=fixture_scope_mismatch detail=$(tr '\n' ' ' <"$tmp/scope.diff")"

# --- le plan à blanc, export complet ------------------------------------------
plan "$fixture" >"$tmp/out"
has "MATRIX_RETIREMENT_PLAN=DRY_RUN execution=forbidden" "$tmp/out" no_dry_run
lacks "MATRIX_RETIREMENT_PLAN=REFUSED" "$tmp/out" unexpected_refusal
# La fixture positive est complète : SHA-256 valide et taille non nulle par artefact.
[[ "$(jq -r '[.export.artifacts[] | select((.complete == true) and ((.sha256 | test("^[0-9a-f]{64}$")) and (.bytes > 0)))] | length' "$fixture")" == "$(jq -r '.export_artifacts | length' "$manifest")" ]] || fail "reason=positive_fixture_incomplete"
lacks 'autoris|authorized' "$tmp/out" plan_authorizes_execution
read -r resources pruned released deleted kept <<<"$(sed -n '1s/.* resources=\([0-9]*\) pruned=\([0-9]*\) released=\([0-9]*\) deleted=\([0-9]*\) kept=\([0-9]*\).*/\1 \2 \3 \4 \5/p' "$tmp/out")"
[[ "$((pruned + released + deleted + kept))" == "$resources" ]] || fail "reason=unclassified_resources pruned=$pruned released=$released deleted=$deleted kept=$kept resources=$resources"
[[ "$kept" -ge 1 ]] || fail "reason=no_kept_backup_mechanism"
[[ "$deleted" -ge 1 ]] || fail "reason=no_authorized_deletion"
rendered="$(grep -E '^(STEP|PHASE) ' "$tmp/out" | awk '{print $1, $2, $3}' | paste -sd'|' -)"
expected="$(jq -r '((.phases | sort_by(.order) | map("PHASE \(.order) \(.id)")) + (.steps | sort_by(.order) | map("STEP \(.order) \(.id)"))) | join("|")' "$manifest")"
[[ "$rendered" == "$expected" ]] || fail "reason=plan_order_mismatch rendered=$rendered expected=$expected"

# --- les six refus (fixtures dérivées, export non vérifié inclus, aucune mutation)
refusal() { # <nom> <filtre jq> <raison attendue> <ligne attendue> [ligne attendue 2]
  jq "$2" "$fixture" >"$tmp/case.json"
  plan "$tmp/case.json" >"$tmp/out"
  has "MATRIX_RETIREMENT_PLAN=REFUSED reason=$3" "$tmp/out" "$1_not_refused"
  has "$4" "$tmp/out" "$1_not_named"; [[ $# -lt 5 ]] || has "$5" "$tmp/out" "$1_not_named"
  lacks "MATRIX_RETIREMENT_PLAN=DRY_RUN" "$tmp/out" "$1_after_refusal"
}
refusal out_of_scope '.removals += [{"kind":"Cluster","names":["pg-shared-homelab"],"namespace":"homelab"}]' out_of_scope "MATRIX_RETIREMENT_REFUSED resource=Cluster/homelab/pg-shared-homelab"
refusal namespace_cascade '.removals += [{"kind":"Namespace","names":["matrix"],"namespace":""}]' namespace_cascade "MATRIX_RETIREMENT_CASCADE victim=Secret/matrix/matrix-generated" "MATRIX_RETIREMENT_CASCADE victim=ConfigMap/matrix/matrix-markers"
refusal protected_object '.removals += [{"kind":"Secret","names":["matrix-generated"],"namespace":"matrix"}]' protected_object "MATRIX_RETIREMENT_REFUSED resource=Secret/matrix/matrix-generated"
refusal inventory_incomplete '.removals = (.removals | map(select(.kind != "Application")))' inventory_incomplete "MATRIX_RETIREMENT_REFUSED resource=Application/argocd/app-matrix"
refusal export_incomplete 'del(.export.artifacts[2])' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=missing"
refusal export_partial '.export.artifacts[2].complete=false' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=complete"
refusal export_sha_missing 'del(.export.artifacts[2].sha256)' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=sha256"
refusal export_sha_short '.export.artifacts[2].sha256="abc123"' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=sha256"
refusal export_sha_nonhex '.export.artifacts[2].sha256 |= sub("^f";"g")' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=sha256"
refusal export_bytes_missing 'del(.export.artifacts[2].bytes)' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=bytes"
refusal export_bytes_zero '.export.artifacts[2].bytes=0' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=bytes"
refusal export_bytes_negative '.export.artifacts[2].bytes=-1' export_incomplete "MATRIX_RETIREMENT_REFUSED artifact=media-archive defect=bytes"

# --- la procédure déclare les trois notions, les refus, les portes, le retour ----
for needle in "Sauvegarde restaurable" "Export portable" "Contrôle de complétude" "Retour arrière" "Refus hors périmètre" \
  "Refus cascade namespace" "Refus objet protégé" "Refus inventaire incomplet" "Refus export incomplet" \
  "n'exécute aucun export" "PLT-269" "PLT-717" "matrix-usage-report.sh" "matrix-retirement-manifest.json" \
  "usage-decision" "destructive-authorization" "ni l'un ni l'autre" "prepare" "decide" "authorize" "withdraw" "decommission"; do
  has "$needle" "$procedure" missing_procedure_content
done
[[ "$(grep -c 'NOT_PROVEN' "$procedure")" -ge 4 ]] || fail "reason=gate_state_not_declared"
lacks 'export effectué|suppression effectuée|retrait effectué|restauration réussie' "$procedure" procedure_claims_execution
lacks 'puis du Namespace|et du Namespace|supprimer le Namespace' "$procedure" procedure_plans_namespace_deletion

# --- garde-fous ------------------------------------------------------------------
grep -qx 'tests/harness/matrix-retirement-plan-test.sh' "$bash_list" || fail "reason=not_listed file=scripts/check-bash-tests.list"
for inert in "$manifest" "$fixture"; do
  if grep -qE '\b(curl|wget|kubectl|ssh|rsync|rclone|mc)\b' "$inert"; then fail "reason=network_or_cluster_call_detected file=${inert#"$root"/}"; fi
done

echo "MATRIX_RETIREMENT=PASS cases=52"
