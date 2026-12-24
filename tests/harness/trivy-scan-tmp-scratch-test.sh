#!/usr/bin/env bash
# PLT-1074 : contrat hors reseau de la politique du `tmp` des Jobs de scan Trivy (MutatingAdmissionPolicy).
#   * le volume `tmp` emptyDir d'un Job de trivy-operator dans trivy-system devient un volume ephemere
#     longhorn-bulk-scratch de 20Gi ; les autres volumes ne changent pas ;
#   * un Job d'un autre namespace, sans le label ou sans `tmp` emptyDir ne change pas.
# La CLI Kyverno 1.20 simule les MutatingAdmissionPolicy en v1alpha1 seulement : le test convertit
# la version d'API. La compilation CEL par l'API server (v1) n'est prouvee qu'a la reconciliation.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$ROOT/k8s/infrastructure/security/policies"
policy="$dir/trivy-scan-tmp-scratch.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

grep -qxF '  - trivy-scan-tmp-scratch.yaml' "$dir/kustomization.yaml" || fail "politique hors kustomization"
grep -qxF '  failurePolicy: Fail' "$policy" || fail "failurePolicy doit etre Fail"
sed 's#admissionregistration.k8s.io/v1$#admissionregistration.k8s.io/v1alpha1#' "$policy" >"$tmp/policy.yaml"
cat >"$tmp/values.yaml" <<'YAML'
apiVersion: cli.kyverno.io/v1alpha1
kind: Values
namespaceSelector:
  - name: trivy-system
    labels: {kubernetes.io/metadata.name: trivy-system}
  - name: other
    labels: {kubernetes.io/metadata.name: other}
YAML

apply() { # namespace managed-by second-volume-name
  cat >"$tmp/job.yaml" <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: scan-probe
  namespace: $1
  labels:
    app.kubernetes.io/managed-by: $2
spec:
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: scan
          image: trivy:probe
      volumes:
        - name: before
          emptyDir: {sizeLimit: 11Mi}
        - name: $3
          emptyDir: {}
        - name: after
          secret: {secretName: after-secret}
YAML
  kyverno apply "$tmp/policy.yaml" --resource "$tmp/job.yaml" -f "$tmp/values.yaml" 2>&1 || true
}

out="$(apply trivy-system trivy-operator tmp)"
# Seul le document mutant compte : extrait la liste des volumes, a plat en JSON.
volumes="$(awk '/^apiVersion: batch\/v1$/ {on = 1} on && (/^---/ || /^$/) {exit} on' <<<"$out" |
  yq -o=json -I=0 '.spec.template.spec.volumes')"
expected='[{"emptyDir":{"sizeLimit":"11Mi"},"name":"before"},{"ephemeral":{"volumeClaimTemplate":{"spec":{"accessModes":["ReadWriteOnce"],"resources":{"requests":{"storage":"20Gi"}},"storageClassName":"longhorn-bulk-scratch"}}},"name":"tmp"},{"name":"after","secret":{"secretName":"after-secret"}}]'
[[ "$(jq -cS . <<<"$volumes")" == "$(jq -cS . <<<"$expected")" ]] || fail "volumes inattendus : $out"

unchanged() { # message namespace managed-by second-volume-name
  local out
  out="$(apply "$2" "$3" "$4")"
  grep -q 'pass: 0, fail: 0, warn: 0, error: 0' <<<"$out" || fail "$1 ne doit pas changer : $out"
}
unchanged "un Job d'un autre namespace" other trivy-operator tmp
unchanged "un Job sans le label" trivy-system someone-else tmp
unchanged "un Job sans volume tmp" trivy-system trivy-operator cache

echo "TRIVY_SCAN_TMP_SCRATCH=PASS"
