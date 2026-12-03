#!/usr/bin/env bash
# PLT-714 : contrat de qualification de QM (yc-software/qm).
#
# Ce test verrouille les faits amont figes dans docs/contracts/qm-upstream-0.1.20.json
# (revision, images par digest, backends sandbox supportes) et la decision de
# qualification : la piste cluster est BLOQUEE faute de backend sandbox auto-heberge
# supporte en amont, la piste VM isolee est retenue. Il refuse toute annonce de
# deploiement qui n'a pas ete execute.
#
# Il applique enfin les garde-fous du ticket a tout futur manifeste QM du depot :
# pas de socket Docker de l'hote Kubernetes, pas de pod privilegie, pas de hostNetwork,
# pas d'image flottante.
#
# Statique : aucun reseau, aucun acces cluster, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
evidence_rel="docs/contracts/qm-upstream-0.1.20.json"
doc_rel="docs/contracts/qm-deployment-v1.md"
evidence="$repo_root/$evidence_rel"
doc="$repo_root/$doc_rel"

fail() {
  echo "QM_DEPLOYMENT_CONTRACT=FAIL $*" >&2
  exit 1
}

[[ -f "$evidence" ]] || fail "reason=missing_evidence path=$evidence_rel"
[[ -f "$doc" ]] || fail "reason=missing_contract path=$doc_rel"

# 1. Faits amont figes, coherence avec le document, discipline de statut.
python3 -I - "$evidence" "$doc" <<'PY'
import json
import re
import sys

evidence_path, doc_path = sys.argv[1], sys.argv[2]
with open(evidence_path, encoding="utf-8") as handle:
    evidence = json.load(handle)
with open(doc_path, encoding="utf-8") as handle:
    doc = handle.read()

errors = []


def check(condition, reason):
    if not condition:
        errors.append(reason)


# Revision pinsee.
check(evidence["gitTag"] == "v0.1.20", "reason=git_tag_moved")
check(re.fullmatch(r"[0-9a-f]{40}", evidence["gitCommit"]) is not None, "reason=git_commit_not_sha")
check(evidence["npmPackage"] == "@yc-software/qm@0.1.20", "reason=npm_package_moved")
check(evidence["helmChart"]["version"] == "0.4.0", "reason=chart_version_moved")

# Images : reference par digest, jamais par tag flottant.
images = evidence["releaseManifest"]
check(len(images) == 3, "reason=release_manifest_incomplete")
for name, reference in images.items():
    check("@sha256:" in reference, f"reason=image_not_digest_pinned image={name}")
    check(":latest" not in reference, f"reason=image_uses_latest image={name}")
    check(re.search(r"@sha256:[0-9a-f]{64}$", reference) is not None, f"reason=image_digest_malformed image={name}")
    check(reference in doc, f"reason=doc_missing_image image={name}")

# Le document cite la revision, le commit, le paquet et la version du chart.
for token in (evidence["gitTag"], evidence["gitCommit"], evidence["npmPackage"], evidence["helmChart"]["version"]):
    check(token in doc, f"reason=doc_missing_pin token={token}")

# Backends sandbox : partition exhaustive, un seul auto-heberge.
backends = set(evidence["sandboxBackends"])
self_hosted = set(evidence["selfHostedSandboxBackends"])
hosted = set(evidence["hostedSandboxBackends"])
check(self_hosted == {"local"}, "reason=self_hosted_backend_set_changed")
check(self_hosted | hosted == backends, "reason=backend_partition_incomplete")
check(not (self_hosted & hosted), "reason=backend_partition_overlaps")
for backend in sorted(backends):
    check(backend in doc, f"reason=doc_missing_backend backend={backend}")

# Decision : la piste cluster reste bloquee, aucune preuve runtime revendiquee.
decision = evidence["decision"]
check(decision["inClusterStatus"] == "BLOCKED", "reason=in_cluster_status_changed")
check(
    decision["inClusterBlocker"] == "no-self-hosted-sandbox-backend",
    "reason=in_cluster_blocker_changed",
)
check(decision["runtimeStatus"] == "NOT_TESTED", "reason=runtime_status_changed")
check("BLOCKED" in doc and "NOT_TESTED" in doc, "reason=doc_missing_status")

# Aucune annonce de deploiement execute.
for pattern in (r"d[ée]ploi[ée] (?:effectu[ée]|termin[ée])", r"en production", r"runtime\s*PASS"):
    check(re.search(pattern, doc, re.IGNORECASE) is None, f"reason=doc_claims_deployment pattern={pattern}")

if errors:
    for error in errors:
        print(f"QM_DEPLOYMENT_CONTRACT=FAIL {error}", file=sys.stderr)
    sys.exit(1)
PY

# 2. Garde-fous du ticket appliques a tout futur manifeste QM du depot.
mapfile -t qm_manifests < <(
  find "$repo_root/k8s" -type f \( -name '*.yaml' -o -name '*.yml' \) -ipath '*qm*' 2>/dev/null | sort
)
for manifest in "${qm_manifests[@]}"; do
  rel="${manifest#"$repo_root"/}"
  if grep -Eq 'docker\.sock' "$manifest"; then
    fail "reason=docker_socket_of_kubernetes_host path=$rel"
  fi
  if grep -Eq '^[[:space:]]*privileged:[[:space:]]*true' "$manifest"; then
    fail "reason=privileged_pod path=$rel"
  fi
  if grep -Eq '^[[:space:]]*host(Network|PID|IPC):[[:space:]]*true' "$manifest"; then
    fail "reason=host_namespace path=$rel"
  fi
  if grep -Eq '^[[:space:]]*image:.*:latest([[:space:]]|$)' "$manifest"; then
    fail "reason=floating_image path=$rel"
  fi
done

echo "QM_DEPLOYMENT_CONTRACT=PASS STATIC; IN-CLUSTER=BLOCKED; RUNTIME=NOT_TESTED"
