#!/usr/bin/env bash
# PLT-737 : contrat du plan de retrait réversible d'Invoice Ninja.
#
# Le plan documente l'inventaire (GitOps, MCP, intégrations, accès, sauvegardes,
# conservation) et le retrait par phases avec rollback. Ce contrat garde le plan
# aligné sur le dépôt : chaque dépendant hors arbre porte une phase unique
# (route et DNS à P3, exclusion Alloy à P6), l'empreinte annoncée vaut celle
# des manifestes listés, l'export final suit le gel des écritures et fixe
# l'empreinte et la taille de chaque artefact, chaque voie d'écriture est
# rouverte par son rollback, chaque identité a un gate de révocation, et le
# plan ne porte ni donnée personnelle ni valeur de secret. Statique : aucun
# réseau, aucun cluster, aucune écriture.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
plan="docs/operations/invoice-ninja-retirement-plan.md"
app="k8s/applications/business/invoice-ninja"

fail() { echo "INVOICE_NINJA_PLAN=FAIL $*" >&2; exit 1; }

# section <numero> : le corps de la section "## <numero>. ..." du plan.
section() {
  awk -v marker="## $1." 'index($0, marker) == 1 { keep = 1; next } /^## / { keep = 0 } keep' "$plan"
}

# last_cell : dernière colonne d'une ligne de tableau markdown (la phase).
last_cell() { awk -F'|' '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "", $(NF-1)); print $(NF-1) }'; }

# phase_of <mot> : le numéro de la phase dont l'objet contient le mot.
phase_of() {
  grep -E '^\| P[0-6] \|' <<<"$phases" | grep -i -- "$1" | head -1 | grep -Eo 'P[0-6]' | head -1 | tr -d 'P'
}

[[ -s "$plan" ]] || fail "reason=missing_plan path=$plan"
# --- 1. le plan couvre chaque dépendant GitOps hors arbre, phase unique ------
# Racines couvertes : état desired, contrat de rendu du dépôt, ratchet Kyverno,
# image dormante et documentation utilisateur. L'inscription du plan dans la
# liste des tests n'est pas un dépendant.
mapfile -t dependents < <(
  grep -rl -e "invoice-ninja" -e "facture.smadja.dev" \
    k8s/ scripts/ policy/ images/ website/docs/ 2>/dev/null |
    grep -v "^$app/" | grep -v "^scripts/check-bash-tests" | sort
)
((${#dependents[@]} >= 20)) || fail "reason=dependents_scan_too_small count=${#dependents[@]}"
inventory="$(section 2)"
[[ -n "$inventory" ]] || fail "reason=no_dependents_section"
for dep in "${dependents[@]}"; do
  row="$(grep -F -- "\`$dep\`" <<<"$inventory" | head -1)"
  [[ -n "$row" ]] || fail "reason=uncovered_dependent path=$dep"
  cell="$(last_cell <<<"$row")"
  [[ "$(grep -Eo 'P[0-6]' <<<"$cell" | wc -l)" -eq 1 ]] ||
    fail "reason=dependent_without_single_phase path=$dep phase=$cell"
done
# --- 2. phases figées : route et DNS à P3, exclusion Alloy à P6 --------------
# La route part au gel (P3) ; l'exclusion de namespace d'Alloy tient jusqu'à la
# fin de la conservation (P6), jamais avant.
route_row="$(grep -F -- "\`scripts/check-v1-active-contract.sh\`" <<<"$inventory" | head -1)"
alloy_row="$(grep -F -- "\`k8s/infrastructure/monitoring/alloy/values.yaml\`" <<<"$inventory" | head -1)"
[[ "$(last_cell <<<"$route_row")" == "P3" ]] || fail "reason=route_not_retired_at_p3"
[[ "$(last_cell <<<"$alloy_row")" == "P6" ]] || fail "reason=alloy_exclusion_not_at_conservation_end"
# --- 3. l'empreinte annoncée vaut l'empreinte des manifestes listés ---------
footprint="$(python3 - "$app" <<'PY'
import os, sys, yaml
def scaled(value, factors, default):
    text = str(value)
    for suffix, factor in factors:
        if text.endswith(suffix):
            head = text[: -len(suffix)] if suffix else text
            return float(head) * factor
    return float(text) * default
CPU = (("m", 1),)
MEM = (("Gi", 1024), ("Mi", 1))
GIB = (("Gi", 1), ("Mi", 1 / 1024))

totals = {"cr": 0, "cl": 0, "mr": 0, "ml": 0}
declared, templated = {}, {}
for name in yaml.safe_load(open(os.path.join(sys.argv[1], "kustomization.yaml")))["resources"]:
    for document in yaml.safe_load_all(open(os.path.join(sys.argv[1], name))):
        kind = document.get("kind") if isinstance(document, dict) else None
        if kind in ("Deployment", "StatefulSet"):
            for container in document["spec"]["template"]["spec"].get("containers", []):
                res = container.get("resources", {})
                totals["cr"] += scaled(res.get("requests", {}).get("cpu"), CPU, 1000)
                totals["cl"] += scaled(res.get("limits", {}).get("cpu"), CPU, 1000)
                totals["mr"] += scaled(res.get("requests", {}).get("memory"), MEM, 1 / 1048576)
                totals["ml"] += scaled(res.get("limits", {}).get("memory"), MEM, 1 / 1048576)
        if kind == "PersistentVolumeClaim":
            labels = document["metadata"].get("labels", {})
            declared[document["metadata"]["name"]] = (
                scaled(document["spec"]["resources"]["requests"]["storage"], GIB, 1 / 1073741824),
                "enabled" in (labels.get("recurring-job.longhorn.io/persistent-offsite-backup"),
                              labels.get("recurring-job-group.longhorn.io/offsite")),
            )
        if kind == "StatefulSet":
            for template in document["spec"].get("volumeClaimTemplates", []):
                size = scaled(template["spec"]["resources"]["requests"]["storage"], GIB, 1 / 1073741824)
                for ordinal in range(document["spec"].get("replicas", 1)):
                    templated[f"{template['metadata']['name']}-{document['metadata']['name']}-{ordinal}"] = size
# Un PVC de StatefulSet redéclaré pour ses labels est le même volume : compté une fois.
for claim, size in templated.items():
    if claim in declared and declared[claim][0] != size:
        sys.exit(f"claim_size_differs_from_template claim={claim}")
volumes = {**templated, **{claim: size for claim, (size, _) in declared.items()}}
selected = sorted(claim for claim, (_, backed) in declared.items() if backed)
unselected = sorted(claim for claim in volumes if claim not in selected)
print(
    f"INVOICE_NINJA_FOOTPRINT cpu_requests={totals['cr']:.0f}m memory_requests={totals['mr']:.0f}Mi"
    f" cpu_limits={totals['cl']:.0f}m memory_limits={totals['ml']:.0f}Mi"
    f" pvc_count={len(volumes)} pvc_total={sum(volumes.values()):.0f}Gi"
)
print(f"INVOICE_NINJA_LONGHORN selected={','.join(selected)} unselected={','.join(unselected)}")
PY
)" || fail "reason=footprint_not_computable"
longhorn="${footprint#*$'\n'}"
footprint="${footprint%%$'\n'*}"
grep -Fxq -- "$footprint" "$plan" || fail "reason=footprint_mismatch expected=$footprint"
grep -Fxq -- "$longhorn" "$plan" || fail "reason=longhorn_coverage_mismatch expected=$longhorn"
# --- 4. chaque phase a une ligne de tableau et un rollback explicite ---------
phases="$(section 7)"
[[ -n "$phases" ]] || fail "reason=no_phases_section"
for phase in P0 P1 P2 P3 P4 P5 P6; do
  grep -Eq "^\| $phase \|" <<<"$phases" || fail "reason=missing_phase_row phase=$phase"
done
rollback="$(section 8)"
[[ -n "$rollback" ]] || fail "reason=no_rollback_section"
for phase in P0 P1 P2 P3 P4 P5 P6; do
  grep -Eq "^- $phase —" <<<"$rollback" || fail "reason=phase_without_rollback phase=$phase"
done
# --- 5. l'export final suit le gel des écritures ----------------------------
freeze="$(phase_of 'Gel public')"
export_phase="$(phase_of 'Export final')"
[[ -n "$freeze" && -n "$export_phase" ]] || fail "reason=missing_freeze_or_export_phase"
(( export_phase > freeze )) ||
  fail "reason=export_not_after_freeze freeze=$freeze export=$export_phase"
# --- 6. le gel des écritures ne passe pas par un scale-down -----------------
# Le drill PLT-692 exige un pod app.kubernetes.io/name=invoice-ninja sur le
# nœud (podAffinity obligatoire) et le dump 04:15 exige MySQL vivant.
p3_row="$(grep -E '^\| P3 ' <<<"$phases" | head -1)"
if grep -Fq "replicas: 0" <<<"$p3_row"; then
  fail "reason=p3_scales_down_the_application"
fi
# --- 7. chaque identité a un gate de révocation -----------------------------
identities="$(section 5)"
[[ -n "$identities" ]] || fail "reason=no_identities_section"
mapfile -t keys < <(grep -Eo 'APP_INVOICE_NINJA_[A-Z_]+' "$plan" | sort -u)
((${#keys[@]} >= 4)) || fail "reason=identities_scan_too_small count=${#keys[@]}"
for key in "${keys[@]}"; do
  line="$(grep -F -- "$key" <<<"$identities" | head -1)"
  [[ -n "$line" ]] || fail "reason=identity_without_gate key=$key"
  grep -Eq 'P[0-6]' <<<"$line" || fail "reason=identity_without_phase key=$key"
done
# --- 8. la volumétrie distingue les deux méthodes, sans contournement -------
volumetry="$(section 4)"
grep -Eqi "méthode applicative" <<<"$volumetry" || fail "reason=no_application_read_method"
grep -Eqi "opérateur" <<<"$volumetry" || fail "reason=no_operator_access_requirement"
grep -Fq "NOT_PROVEN" <<<"$volumetry" || fail "reason=volumetry_not_qualified"
# --- 9. les ressources mesurées restent NOT_PROVEN sans accès cluster ------
resources="$(section 9)"
[[ -n "$resources" ]] || fail "reason=no_resources_section"
grep -Fq "NOT_PROVEN" <<<"$resources" || fail "reason=resources_runtime_not_qualified"
grep -Fq "preserveResourcesOnDeletion" <<<"$resources" ||
  fail "reason=resources_release_without_preservation_fact"
# --- 10. le plan cite les preuves exigées -----------------------------------
for needle in NOT_PROVEN PLT-692 invoice-ninja-mysql-restore-drill invoice-ninja-mcp \
  apps-retired.yaml authentik-objects.inventory.tsv cluster/prd sha256 scripts/kubectl-ro.sh; do
  grep -Fq "$needle" "$plan" || fail "reason=missing_evidence_reference needle=$needle"
done
grep -Eqi "conservation" "$plan" || fail "reason=no_retention_constraint"
grep -Eqi "lecture seule" "$plan" || fail "reason=not_read_only"
# --- 11. aucune lecture interdite, aucune donnée personnelle, aucun secret ---
if grep -Eq 'kubectl (get|describe) secret|kubectl exec|GRANT |CREATE USER|--insecure-skip-tls-verify|kubectl -v=[0-9]' "$plan"; then
  fail "reason=forbidden_read_path"
fi
if grep -Eq '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$plan"; then
  fail "reason=email_address_in_plan"
fi
if grep -Eq '[A-Za-z0-9+=]{40,}' "$plan"; then
  fail "reason=long_blob_in_plan"
fi
# --- 12. le MCP reste dormant tant qu'aucun consommateur n'est qualifié -----
if grep -Eq '^[[:space:]]*-[[:space:]]+mcp[^[:space:]]*\.ya?ml' "$app/kustomization.yaml"; then
  fail "reason=mcp_rendered_without_reviewed_consumer"
fi
# --- 13. la conservation prime sur le retrait --------------------------------
# P5 conserve un pod applicatif (affinité du drill) : rien n'est révoqué avant redémarrage
# démontré et réconciliabilité prouvée ; ce lot n'autorise aucune révocation, ni copie brute live.
if grep -E '^\| `APP_INVOICE' <<<"$identities" | grep -q '| P5 |'; then fail "reason=identity_revoked_at_p5"; fi
for pair in "5:redémarrage" "5:réconciliable" "5:aucune révocation" "6:copie brute" "6:snapshot cohérent" "6:séquestre"; do
  grep -Fq "${pair#*:}" <<<"$(section "${pair%%:*}")" || fail "reason=no_conservation_guarantee pair=$pair"
done
p5_row="$(grep -E '^\| P5 ' <<<"$phases" | head -1)"
grep -Fq "ExternalSecret" <<<"$p5_row" || fail "reason=p5_drops_the_retention_tree_secrets"
grep -Fq "podAffinity" <<<"$p5_row" || fail "reason=p5_drops_the_pod_the_drill_needs"
grep -Fq "P2" <<<"$(section 4)" || fail "reason=owner_decision_does_not_gate_p2"
grep -E '^- P2 ' <<<"$rollback" | grep -Eqi "voie" || fail "reason=p2_rollback_not_per_write_path"

# La route et son DNS sont retirés à P3 : la ligne P5 ne peut pas les revendiquer.
grep -Fq "route et DNS" <<<"$p3_row" || fail "reason=p3_does_not_own_the_route_retirement"
if grep -Eqi 'route|DNS' <<<"$p5_row"; then fail "reason=p5_claims_a_retirement_done_at_p3"; fi
grep -Fq "P5 n'a rien à y retirer" <<<"$(section 7)" ||
  fail "reason=route_retirement_not_attributed_to_p3"
# --- 14. chaque artefact exporté porte une empreinte et une taille ---------
# Le plan doit exiger, pour le dump, les fichiers des deux PVC applicatifs et
# les métadonnées de restauration, un sha256 complet et une taille non nulle.
export_section="$(section 6)"
[[ -n "$export_section" ]] || fail "reason=no_export_section"
# Empreinte complète : l'algorithme, la longueur et l'alphabet hexadécimal sont
# énoncés ensemble dans la colonne « Empreinte » de l'artefact. Un « 64 » isolé
# (taille, version, quantité) ou une mention d'algorithme sans longueur complète
# ne valent pas preuve de hash ; la longueur est bornée à 64, sans chiffre avant.
sha256_re='sha-?256[^|]*[^0-9]64[[:space:]]+caract[^|]*hexad'
if grep -Eqi "$sha256_re" <<<"\`sha256\` sur 164 caractères hexadécimaux"; then fail "reason=sha256_length_not_bounded"; fi
for artifact in "dump" "invoice-ninja-public" "invoice-ninja-storage" "métadonnées de restauration"; do
  row="$(awk -v artifact="$artifact" 'index($0, "|") == 1 && index($0, artifact) { print; exit }' <<<"$export_section")"
  [[ -n "$row" ]] || fail "reason=artifact_not_expected artifact=$artifact"
  fingerprint="$(awk -F'|' '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "", $3); print $3 }' <<<"$row")"
  grep -Eqi "$sha256_re" <<<"$fingerprint" || fail "reason=artifact_without_full_sha256 artifact=$artifact"
  grep -Eqi 'supérieure à zéro' <<<"$row" || fail "reason=artifact_without_positive_size artifact=$artifact"
done
# --- 15. le rollback de P2 rouvre chaque voie d'écriture nommée -------------
# Les trois voies citées sont vérifiées une par une : la phase les nomme et le
# rollback les rouvre.
p2_row="$(grep -E '^\| P2 ' <<<"$phases" | head -1)"
p2_rollback="$(grep -E '^- P2 ' <<<"$rollback" | head -1)"
for path in "projection e-shop" "API interne" "jobs d'écriture"; do
  grep -Fq -- "$path" <<<"$p2_row" || fail "reason=write_path_not_named_in_p2 path=$path"
  grep -Fq -- "$path" <<<"$p2_rollback" || fail "reason=write_path_not_reopened_in_p2 path=$path"
done

grep -qx 'tests/harness/invoice-ninja-retirement-plan-test.sh' "$root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

echo "INVOICE_NINJA_PLAN=PASS dependents=${#dependents[@]} footprint=$footprint"
