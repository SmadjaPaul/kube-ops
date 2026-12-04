#!/usr/bin/env bash
# PLT-737 : contrat du plan de retrait réversible d'Invoice Ninja.
#
# Le plan documente l'inventaire (GitOps, MCP, integrations, acces, sauvegardes,
# conservation) et le retrait par phases avec rollback. Ce contrat garde le
# plan aligne sur le depot : chaque dependant hors arbre porte une phase,
# l'empreinte annoncee vaut celle des manifestes listes par le kustomization,
# chaque phase a son rollback, et le plan ne porte ni donnee personnelle ni
# valeur de secret. Statique : aucun reseau, aucun cluster, aucune ecriture
# dans le depot.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
plan="docs/operations/invoice-ninja-retirement-plan.md"
app="k8s/applications/business/invoice-ninja"

fail() { echo "INVOICE_NINJA_PLAN=FAIL $*" >&2; exit 1; }

# section <numero> : le corps de la section "## <numero>. ..." du plan.
section() {
  awk -v marker="## $1." '
    index($0, marker) == 1 { keep = 1; next }
    /^## / { keep = 0 }
    keep
  ' "$plan"
}

[[ -s "$plan" ]] || fail "reason=missing_plan path=$plan"

# --- 1. le plan couvre chaque dependant GitOps hors arbre de l'application ----
# Racines couvertes : etat desired, contrat de rendu du depot, ratchet Kyverno,
# image dormante et documentation utilisateur. L'inscription du plan dans la
# liste des tests n'est pas un dependant.
mapfile -t dependents < <(
  grep -rl -e "invoice-ninja" -e "facture.smadja.dev" \
    k8s/ scripts/ policy/ images/ website/docs/ 2>/dev/null |
    grep -v "^$app/" |
    grep -v "^scripts/check-bash-tests" |
    sort
)
((${#dependents[@]} >= 20)) || fail "reason=dependents_scan_too_small count=${#dependents[@]}"
inventory="$(section 2)"
[[ -n "$inventory" ]] || fail "reason=no_dependents_section"
for dep in "${dependents[@]}"; do
  row="$(grep -F -- "| \`$dep\`" <<<"$inventory" | head -1)"
  [[ -n "$row" ]] || fail "reason=uncovered_dependent path=$dep"
  grep -Eq '\bP[0-6]\b' <<<"$row" || fail "reason=dependent_without_phase path=$dep"
done

# --- 2. l'empreinte annoncee vaut l'empreinte des manifestes listes ---------
footprint="$(python3 - "$app" <<'PY'
import os, sys, yaml

APP = sys.argv[1]

def cpu(value):
    if value is None:
        return 0
    text = str(value)
    return int(text[:-1]) if text.endswith("m") else int(float(text) * 1000)

def mem(value):
    if value is None:
        return 0
    text = str(value)
    if text.endswith("Gi"):
        return int(text[:-2]) * 1024
    if text.endswith("Mi"):
        return int(text[:-2])
    if text.endswith("Ki"):
        return int(text[:-2]) // 1024
    return int(text) // (1024 * 1024)

def gib(value):
    text = str(value)
    return int(text[:-2]) if text.endswith("Gi") else int(text[:-2]) * 1024

kustomization = yaml.safe_load(open(os.path.join(APP, "kustomization.yaml")))
cpu_requests = cpu_limits = mem_requests = mem_limits = 0
volumes = []
for name in kustomization.get("resources", []):
    for document in yaml.safe_load_all(open(os.path.join(APP, name))):
        if not isinstance(document, dict):
            continue
        kind = document.get("kind")
        if kind in ("Deployment", "StatefulSet"):
            for container in document["spec"]["template"]["spec"].get("containers", []):
                resources = container.get("resources", {})
                requests = resources.get("requests", {})
                limits = resources.get("limits", {})
                cpu_requests += cpu(requests.get("cpu"))
                cpu_limits += cpu(limits.get("cpu"))
                mem_requests += mem(requests.get("memory"))
                mem_limits += mem(limits.get("memory"))
        if kind == "PersistentVolumeClaim":
            volumes.append(gib(document["spec"]["resources"]["requests"]["storage"]))
        if kind == "StatefulSet":
            for template in document["spec"].get("volumeClaimTemplates", []):
                volumes.append(gib(template["spec"]["resources"]["requests"]["storage"]))

print(
    "INVOICE_NINJA_FOOTPRINT"
    f" cpu_requests={cpu_requests}m memory_requests={mem_requests}Mi"
    f" cpu_limits={cpu_limits}m memory_limits={mem_limits}Mi"
    f" pvc_count={len(volumes)} pvc_total={sum(volumes)}Gi"
)
PY
)"
grep -Fq -- "$footprint" "$plan" || fail "reason=footprint_mismatch expected=$footprint"

# --- 3. chaque phase a une ligne de tableau et un rollback explicite ---------
phases="$(section 6)"
[[ -n "$phases" ]] || fail "reason=no_phases_section"
for phase in P0 P1 P2 P3 P4 P5 P6; do
  grep -Eq "^\| $phase \|" <<<"$phases" || fail "reason=missing_phase_row phase=$phase"
done
rollback_section="$(section 7)"
[[ -n "$rollback_section" ]] || fail "reason=no_rollback_section"
for phase in P0 P1 P2 P3 P4 P5 P6; do
  grep -Eq "^- $phase —" <<<"$rollback_section" || fail "reason=phase_without_rollback phase=$phase"
done

# --- 4. le gel des ecritures ne passe pas par un scale-down -----------------
# Le drill PLT-692 exige un pod app.kubernetes.io/name=invoice-ninja sur le
# noeud (podAffinity obligatoire) et le dump 04:15 exige MySQL vivant.
p3_row="$(grep -E '^\| P3 ' <<<"$phases" | head -1)"
if grep -Fq "replicas: 0" <<<"$p3_row"; then
  fail "reason=p3_scales_down_the_application"
fi

# --- 5. les ressources mesurees restent NOT_PROVEN sans acces cluster ------
resources_section="$(section 8)"
[[ -n "$resources_section" ]] || fail "reason=no_resources_section"
grep -Fq "NOT_PROVEN" <<<"$resources_section" || fail "reason=resources_runtime_not_qualified"
grep -Fq "preserveResourcesOnDeletion" <<<"$resources_section" ||
  fail "reason=resources_release_without_preservation_fact"

# --- 6. le plan cite les preuves exigees ------------------------------------
for needle in NOT_PROVEN PLT-692 invoice-ninja-mysql-restore-drill invoice-ninja-mcp \
  apps-retired.yaml authentik-objects.inventory.tsv cluster/prd sha256 scripts/kubectl-ro.sh; do
  grep -Fq "$needle" "$plan" || fail "reason=missing_evidence_reference needle=$needle"
done
grep -Eqi "conservation" "$plan" || fail "reason=no_retention_constraint"
grep -Eqi "lecture seule" "$plan" || fail "reason=not_read_only"

# --- 7. aucune lecture interdite, aucune donnee personnelle, aucun secret ----
if grep -Eq 'kubectl (get|describe) secret|--insecure-skip-tls-verify|kubectl -v=[0-9]' "$plan"; then
  fail "reason=forbidden_read_path"
fi
if grep -Eq '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$plan"; then
  fail "reason=email_address_in_plan"
fi
if grep -Eq '[A-Za-z0-9+=]{40,}' "$plan"; then
  fail "reason=long_blob_in_plan"
fi

# --- 8. le MCP reste dormant tant qu'aucun consommateur n'est qualifie ------
if grep -Eq '^[[:space:]]*-[[:space:]]+mcp[^[:space:]]*\.ya?ml' "$app/kustomization.yaml"; then
  fail "reason=mcp_rendered_without_reviewed_consumer"
fi

grep -qx 'tests/harness/invoice-ninja-retirement-plan-test.sh' "$root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

echo "INVOICE_NINJA_PLAN=PASS dependents=${#dependents[@]} footprint=$footprint"
