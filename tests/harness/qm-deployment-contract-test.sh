#!/usr/bin/env bash
# PLT-714 : contrat de qualification de QM (yc-software/qm).
# Verrouille les faits amont figes dans docs/contracts/qm-upstream-0.1.20.json (revision,
# images par digest, backends sandbox, contrat des secrets) et la decision : piste cluster
# BLOQUEE faute de backend sandbox auto-heberge, piste VM isolee retenue. Refuse toute
# annonce de deploiement execute et tout futur manifeste QM non conforme au ticket
# (socket Docker de l'hote, pod privilegie, hostNetwork, image flottante).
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

python3 -I - "$repo_root" "$evidence" "$doc" <<'PY'
import json
import os
import re
import sys
import unicodedata

import yaml

root, evidence_path, doc_path = sys.argv[1], sys.argv[2], sys.argv[3]
evidence = json.load(open(evidence_path, encoding="utf-8"))
doc = open(doc_path, encoding="utf-8").read()

errors = []
TRUE_VALUES = (True, "true", "True", "yes", "on")

def check(condition, reason):
    if not condition:
        errors.append(reason)

def walk(node):
    if isinstance(node, dict):
        yield node
        for value in node.values():
            yield from walk(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk(value)

# Revision pinsee.
check(evidence["gitTag"] == "v0.1.20", "reason=git_tag_moved")
check(re.fullmatch(r"[0-9a-f]{40}", evidence["gitCommit"]) is not None, "reason=git_commit_not_sha")
check(evidence["npmPackage"] == "@yc-software/qm@0.1.20", "reason=npm_package_moved")
check(evidence["helmChart"] == {"path": "deploy/helm", "version": "0.4.0"}, "reason=chart_moved")
check(evidence["targets"] == ["docker", "fly", "aws", "render"], "reason=targets_changed")
check(evidence["imagePlatform"] == {"core": "linux/amd64"}, "reason=image_platform_changed")
check(evidence["externalDatabase"]["directUrlEnv"] == "DATABASE_URL", "reason=database_env_changed")
check(evidence["externalDatabase"]["poolRequiresDirectUrl"] is True, "reason=database_pool_contract_changed")

# Images : reference par digest, jamais par tag flottant.
images = evidence["releaseManifest"]
check(len(images) == 3, "reason=release_manifest_incomplete")
for name, reference in images.items():
    check("@sha256:" in reference, f"reason=image_not_digest_pinned image={name}")
    check(":latest" not in reference, f"reason=image_uses_latest image={name}")
    check(re.search(r"@sha256:[0-9a-f]{64}$", reference) is not None, f"reason=image_digest_malformed image={name}")
    check(reference in doc, f"reason=doc_missing_image image={name}")

# Le document cite la revision, le commit, le paquet et la version du chart.
for row in (f"| Tag git | `{evidence['gitTag']}` |", f"| Commit | `{evidence['gitCommit']}` |",
            f"| Paquet CLI | `{evidence['npmPackage']}`",
            f"| Chart Helm | `{evidence['helmChart']['path']}`, version `{evidence['helmChart']['version']}`"):
    check(row in doc, f"reason=doc_pin_row_changed row={row}")

# Backends sandbox : partition exhaustive, un seul auto-heberge, dix heberges.
backends = set(evidence["sandboxBackends"])
self_hosted = set(evidence["selfHostedSandboxBackends"])
hosted = backends - self_hosted
check(len(backends) == 11, "reason=backend_list_changed")
check(self_hosted == {"local"}, "reason=self_hosted_backend_set_changed")
check(len(hosted) == 10, "reason=hosted_backend_count_changed")
exhaustive = next((line for line in doc.splitlines() if line.startswith("Liste exhaustive")), "")
cited_backends = {name for name in re.findall(r"`([^`]+)`", exhaustive) if re.fullmatch(r"[a-z0-9-]+", name)}
check(cited_backends == backends, f"reason=doc_backend_list_drift extra={sorted(cited_backends - backends)}")

# Secrets calcules et contrat OIDC : le document cite exactement les noms amont.
secrets_upstream = set(evidence["computedSecretSet"])
check(len(secrets_upstream) == 24, "reason=computed_secret_set_changed")
oidc = evidence["oidcContractWithoutBuiltinBroker"]
oidc_names = set(oidc["requiredSecrets"] + oidc["requiredOneOf"] + oidc["coreEnv"])
check(len(oidc_names) == 12, "reason=oidc_contract_changed")
for name in secrets_upstream | oidc_names:
    check(name in doc, f"reason=doc_missing_secret name={name}")
block = doc.split("- `secrets.computed-set`")[1].split("- `qm plan`")[0]
cited = set(re.findall(r"`([A-Z][A-Z0-9_]+)`", block))
check(cited == secrets_upstream, f"reason=doc_secret_drift extra={sorted(cited - secrets_upstream)}")
cited_oidc = set(re.findall(r"OIDC_[A-Z_]+", doc))
check(cited_oidc <= oidc_names, f"reason=doc_oidc_drift extra={sorted(cited_oidc - oidc_names)}")

# Decision : la piste cluster reste bloquee, aucune preuve runtime revendiquee.
decision = evidence["decision"]
check(decision["inClusterStatus"] == "BLOCKED", "reason=in_cluster_status_changed")
check(decision["inClusterBlocker"] == "no-self-hosted-sandbox-backend", "reason=in_cluster_blocker_changed")
check(decision["recommendedStatus"] == "PASS", "reason=recommended_status_changed")
check(decision["runtimeStatus"] == "NOT_TESTED", "reason=runtime_status_changed")
check("BLOCKED" in doc and "NOT_TESTED" in doc, "reason=doc_missing_status")
check("| Déploiement dans le cluster | BLOCKED |" in doc, "reason=cluster_status_row_changed")
check("| Preuve runtime | NOT_TESTED |" in doc, "reason=runtime_status_row_changed")

# Aucune annonce de deploiement execute ; les formes niees restent admises.
# Les motifs sont sans accent : la ligne est normalisee avant comparaison.
claims = (
    r"en production", r"runtime\s*pass", r"preuve runtime\s*\|\s*pass",
    r"depl[oy]\w*\s+(?:a\s+ete\s+)?(?:execute|effectue|termine|realise|lance)",
    r"depl[oy]\w*ee?\s+(?:sur|dans|vers)\s+",
)
for number, line in enumerate(doc.splitlines(), start=1):
    flat = unicodedata.normalize("NFKD", line).encode("ascii", "ignore").decode().lower()
    if re.search(r"\b(aucun|aucune|jamais|sans|ne)\b", flat):
        continue
    for pattern in claims:
        if re.search(pattern, flat):
            errors.append(f"reason=doc_claims_deployment line={number} pattern={pattern}")

# Garde-fous du ticket sur tout futur manifeste QM du depot (segment de chemin "qm").
for directory, _, files in os.walk(os.path.join(root, "k8s")):
    segments = os.path.relpath(directory, root).split(os.sep)
    if not any(re.fullmatch(r"qm(-.*)?", segment) for segment in segments):
        continue
    for name in files:
        if not name.endswith((".yaml", ".yml")):
            continue
        path = os.path.join(directory, name)
        rel = os.path.relpath(path, root)
        with open(path, encoding="utf-8") as handle:
            for document in yaml.safe_load_all(handle):
                for node in walk(document):
                    for field in ("privileged", "hostNetwork", "hostPID", "hostIPC"):
                        if node.get(field) in TRUE_VALUES:
                            errors.append(f"reason=forbidden_pod_field path={rel} field={field}")
                    host_path = node.get("hostPath")
                    if host_path is not None:
                        host_path_value = str(host_path.get("path", "")) if isinstance(host_path, dict) else str(host_path)
                        reason = "host_runtime_socket" if re.search(r"(docker|containerd|crio|podman)\.sock", host_path_value) else "forbidden_host_path"
                        errors.append(f"reason={reason} path={rel} hostPath={host_path_value}")
                    image = node.get("image")
                    if isinstance(image, str) and image.rsplit(":", 1)[-1] in ("latest", "main"):
                        errors.append(f"reason=floating_image path={rel} image={image}")

if errors:
    for error in errors:
        print(f"QM_DEPLOYMENT_CONTRACT=FAIL {error}", file=sys.stderr)
    sys.exit(1)
PY

echo "QM_DEPLOYMENT_CONTRACT=PASS STATIC; IN-CLUSTER=BLOCKED; RUNTIME=NOT_TESTED"
