#!/usr/bin/env bash
# PLT-737 : contrat du plan de retrait réversible d'Invoice Ninja.
#
# Le plan documente l'inventaire (GitOps, MCP, integrations, acces, sauvegardes,
# conservation) et le retrait par phases avec rollback. Ce contrat garde le plan
# aligne sur le depot : chaque dependant GitOps hors arbre de l'application doit
# etre couvert par une phase, l'empreinte annoncee doit correspondre aux
# manifestes reellement rendus, et le plan ne doit porter ni donnee personnelle
# ni valeur de secret. Statique : aucun reseau, aucun cluster, aucune ecriture
# dans le depot.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"
plan="docs/operations/invoice-ninja-retirement-plan.md"
app="k8s/applications/business/invoice-ninja"

fail() { echo "INVOICE_NINJA_PLAN=FAIL $*" >&2; exit 1; }

[[ -s "$plan" ]] || fail "reason=missing_plan path=$plan"

# --- 1. le plan couvre chaque dependant GitOps hors arbre de l'application ----
mapfile -t dependents < <(grep -rl "invoice-ninja" k8s/ | grep -v "^$app/" | sort)
((${#dependents[@]} > 0)) || fail "reason=no_dependents_found"
for dep in "${dependents[@]}"; do
  grep -Fq -- "$dep" "$plan" || fail "reason=uncovered_dependent path=$dep"
  row="$(grep -F -- "$dep" "$plan" | head -1)"
  grep -Eq '\bP[0-9]\b' <<<"$row" || fail "reason=dependent_without_phase path=$dep"
done

# --- 2. l'empreinte annoncee vaut l'empreinte des manifestes rendus ---------
footprint="$(python3 - "$app" <<'PY'
import os
import sys

import yaml

APP = sys.argv[1]


def cpu(value):
    if value is None:
        return 0
    text = str(value)
    return int(text[:-1]) if text.endswith("m") else int(float(text) * 1000)


def mem_mib(value):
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


def size_gib(value):
    text = str(value)
    if text.endswith("Gi"):
        return int(text[:-2])
    if text.endswith("Ti"):
        return int(text[:-2]) * 1024
    raise SystemExit(f"unsupported storage size: {text}")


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
                mem_requests += mem_mib(requests.get("memory"))
                mem_limits += mem_mib(limits.get("memory"))
        if kind == "PersistentVolumeClaim":
            volumes.append(size_gib(document["spec"]["resources"]["requests"]["storage"]))
        if kind == "StatefulSet":
            for template in document["spec"].get("volumeClaimTemplates", []):
                volumes.append(size_gib(template["spec"]["resources"]["requests"]["storage"]))

print(
    "INVOICE_NINJA_FOOTPRINT"
    f" cpu_requests={cpu_requests}m memory_requests={mem_requests}Mi"
    f" cpu_limits={cpu_limits}m memory_limits={mem_limits}Mi"
    f" pvc_count={len(volumes)} pvc_total={sum(volumes)}Gi"
)
PY
)"
grep -Fq -- "$footprint" "$plan" || fail "reason=footprint_mismatch expected=$footprint"

# --- 3. chaque phase a un rollback explicite -------------------------------
rollback_section="$(awk '/^## /{keep=($0 ~ /[Rr]ollback/)} keep' "$plan")"
[[ -n "$rollback_section" ]] || fail "reason=no_rollback_section"
for phase in P0 P1 P2 P3 P4 P5 P6; do
  grep -Eq "\b$phase\b" <<<"$rollback_section" || fail "reason=phase_without_rollback phase=$phase"
done

# --- 4. les ressources mesurees restent NOT_PROVEN sans acces cluster ------
resources_section="$(awk '/^## /{keep=($0 ~ /Ressources lib/)} keep' "$plan")"
[[ -n "$resources_section" ]] || fail "reason=no_resources_section"
grep -Fq "NOT_PROVEN" <<<"$resources_section" || fail "reason=resources_runtime_not_qualified"

# --- 5. le plan cite les preuves exigees ------------------------------------
grep -Fq "NOT_PROVEN" "$plan" || fail "reason=no_not_proven_statement"
grep -Fq "PLT-692" "$plan" || fail "reason=no_plt692_reference"
grep -Fq "invoice-ninja-mysql-restore-drill" "$plan" || fail "reason=no_drill_reference"
grep -Fq "invoice-ninja-mcp" "$plan" || fail "reason=no_mcp_reference"
grep -Fq "apps-retired.yaml" "$plan" || fail "reason=no_apps_retired_reference"
grep -Fq "authentik-objects.inventory.tsv" "$plan" || fail "reason=no_inventory_reference"
grep -Fq "sha256" "$plan" || fail "reason=no_export_checksum"
grep -Eqi "conservation" "$plan" || fail "reason=no_retention_constraint"
grep -Fq "scripts/kubectl-ro.sh" "$plan" || fail "reason=no_read_path"
grep -Eqi "lecture seule" "$plan" || fail "reason=not_read_only"

# --- 6. aucune lecture interdite, aucune donnee personnelle, aucun secret ----
if grep -Eq 'kubectl (get|describe) secret|--insecure-skip-tls-verify|kubectl -v=[0-9]' "$plan"; then
  fail "reason=forbidden_read_path"
fi
if grep -Eq '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' "$plan"; then
  fail "reason=email_address_in_plan"
fi
if grep -Eq '[A-Za-z0-9+=]{40,}' "$plan"; then
  fail "reason=long_blob_in_plan"
fi

# --- 7. le MCP reste dormant tant qu'aucun consommateur n'est qualifie ------
if grep -q "mcp.yaml" "$app/kustomization.yaml"; then
  fail "reason=mcp_rendered_without_reviewed_consumer"
fi

grep -qx 'tests/harness/invoice-ninja-retirement-plan-test.sh' "$root/scripts/check-bash-tests.list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

echo "INVOICE_NINJA_PLAN=PASS dependents=${#dependents[@]} footprint=$footprint"
