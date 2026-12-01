#!/usr/bin/env bash
# Tests statiques de la baseline reseau d'OKE (PLT-384), sans cluster ni secret :
# rendu kustomize de cilium/, baseline/ et argocd-root/, kubeconform (kinds natifs ; les kinds cilium.io
# n'ont pas de schema ici), valeurs de chaining attendues, quotas rendus == expected-quotas.tsv.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cluster="$root/k8s/clusters/oracle-a1"
for t in kustomize kubeconform yq; do command -v "$t" >/dev/null || { echo "FAIL: $t requis" >&2; exit 2; }; done
out="$(mktemp -d)"
trap 'rm -rf "$out" "$cluster/cilium/charts" "$cluster/node-storage/charts" "$cluster/observability/charts"' EXIT

kustomize build --enable-helm "$cluster/cilium" >"$out/cilium.yaml"
kustomize build "$cluster/baseline" >"$out/baseline.yaml"
kustomize build "$cluster/argocd-root" >"$out/argocd-root.yaml"
kustomize build "$cluster/guardrails" >"$out/guardrails.yaml"
kubeconform -summary -strict -ignore-missing-schemas "$out/cilium.yaml" "$out/baseline.yaml" "$out/guardrails.yaml"

bad=0
cfg() { yq ea -r "select(.kind == \"ConfigMap\" and .metadata.name == \"cilium-config\") | .data[\"$1\"]" "$out/cilium.yaml"; }
expect() { local got; got="$(cfg "$1")"; if [[ "$got" == "$2" ]]; then echo "PASS: cilium-config $1=$2"; else echo "FAIL: cilium-config $1 attendu '$2' lu '$got'"; bad=1; fi; }
expect cni-chaining-mode generic-veth
expect cni-chaining-target oci
expect cni-exclusive false
expect routing-mode native
expect enable-ipv4-masquerade false
expect kube-proxy-replacement false

for n in deny-imds allow-egress-unisolated; do
  if [[ "$(yq ea -r "select(.kind == \"CiliumClusterwideNetworkPolicy\" and .metadata.name == \"$n\") | .metadata.name" "$out/baseline.yaml")" == "$n" ]]; then echo "PASS: CCNP $n rendue"; else echo "FAIL: CCNP $n absente"; bad=1; fi
done
if [[ "$(yq ea -r 'select(.metadata.name == "deny-imds") | .spec.egressDeny[0].toCIDRSet[0].cidr' "$out/baseline.yaml")" == 169.254.169.254/32 ]]; then echo "PASS: deny-imds vise 169.254.169.254/32"; else echo "FAIL: deny-imds ne vise pas l'IMDS"; bad=1; fi

for n in deny-loadbalancer-service baseline-pod-hardening; do
  if [[ "$(yq ea -r "select(.kind == \"ValidatingAdmissionPolicyBinding\" and .metadata.name == \"$n\") | .spec.validationActions[0]" "$out/guardrails.yaml")" == Deny ]]; then echo "PASS: VAP $n en Deny"; else echo "FAIL: VAP $n absente ou pas en Deny"; bad=1; fi
done
if [[ "$(yq ea -r 'select(.kind == "ValidatingAdmissionPolicyBinding" and .metadata.name == "baseline-pod-hardening") | .spec.matchResources.namespaceSelector.matchExpressions[0].values | sort | join(",")' "$out/guardrails.yaml")" == kube-system,netbird,node-storage ]]; then echo "PASS: pod-hardening exempte seulement kube-system, netbird et node-storage"; else echo "FAIL: exemptions pod-hardening inattendues"; bad=1; fi

for d in cilium baseline node-storage; do
  if grep -qx "          - path: k8s/clusters/oracle-a1/$d" "$cluster/argocd-root/infrastructure-applicationset.yaml"; then echo "PASS: $d dans l'ApplicationSet infrastructure"; else echo "FAIL: $d absent de l'ApplicationSet infrastructure"; bad=1; fi
done

# PLT-670 : volume de donnees et provisionneur local (script teste avec de fausses commandes, puis rendu).
if bash "$root/tests/oke-baseline/node-storage-volume-test.sh"; then echo "PASS: tests du montage"; else echo "FAIL: tests du montage"; bad=1; fi
kustomize build --enable-helm "$cluster/node-storage" >"$out/node-storage.yaml"
kubeconform -summary -strict -ignore-missing-schemas "$out/node-storage.yaml"
ns_expect() { local got; got="$(yq ea -r "$2" "$out/node-storage.yaml")"; if [[ "$got" == "$3" ]]; then echo "PASS: node-storage $1"; else echo "FAIL: node-storage $1 attendu '$3' lu '$got'"; bad=1; fi; }
sc='select(.kind == "StorageClass" and .metadata.name == "local-xfs")'
ns_expect "local-xfs Retain, WaitForFirstConsumer, non extensible" "$sc | [.reclaimPolicy, .volumeBindingMode, .allowVolumeExpansion] | join(\",\")" Retain,WaitForFirstConsumer,false
ns_expect "local-xfs quota XFS a 0 %" "$sc | .metadata.annotations[\"cas.openebs.io/config\"] | from_yaml | .[] | select(.name == \"XFSQuota\") | [.enabled, .data.softLimitGrace, .data.hardLimitGrace] | join(\",\")" "true,0%,0%"
ns_expect "PV lies au label de site" "$sc | .metadata.annotations[\"cas.openebs.io/config\"] | from_yaml | .[] | select(.name == \"NodeAffinityLabels\") | .list | join(\",\")" homelab.smadja.dev/site
ns_expect "aucune StorageClass par defaut" '[select(.kind == "StorageClass") | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true")] | length' 0
ns_expect "seul le temoin est sans quota" '[select(.kind == "PersistentVolumeClaim") | select(.spec.storageClassName == "local-xfs-noquota") | .metadata.name] | join(",")' volume-sentinel
ns_expect "DaemonSet sans selecteur (0 pod serait sain)" 'select(.kind == "DaemonSet") | .spec.template.spec | has("nodeSelector")' false
ns_expect "provisionneur apres le montage (vague 1)" 'select(.kind == "Deployment" and .metadata.name == "localpv-provisioner") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' 1
ns_expect "ClusterRole sans droit sur pods ni namespaces" '[select(.kind == "ClusterRole") | .rules[].resources[] | select(test("^(pods|namespaces|[*])$"))] | length' 0
images="$(yq ea -r '(.. | select(tag == "!!map") | .image | select(tag == "!!str")), (select(.kind == "Deployment") | .spec.template.spec.containers[].env[] | select(.name == "OPENEBS_IO_HELPER_IMAGE") | .value)' "$out/node-storage.yaml" | grep -v '^---$')"
if [[ -n "$images" ]] && ! grep -vqE '^docker\.io/.+@sha256:[0-9a-f]{64}$' <<<"$images"; then echo "PASS: node-storage images epinglees par digest (dont l'image auxiliaire)"; else echo "FAIL: node-storage image non epinglee : $images"; bad=1; fi

while IFS=$'\t' read -r ns rcpu rmem lmem pods; do
  [[ -z "$ns" || "$ns" == \#* ]] && continue
  got="$(yq ea -r "select(.kind == \"ResourceQuota\" and .metadata.namespace == \"$ns\") | .spec.hard | [.[\"requests.cpu\"], .[\"requests.memory\"], .[\"limits.memory\"], .pods] | join(\"/\")" "$out/baseline.yaml")"
  if [[ "$got" == "$rcpu/$rmem/$lmem/$pods" ]]; then echo "PASS: quota $ns $got"; else echo "FAIL: quota $ns attendu $rcpu/$rmem/$lmem/$pods lu '$got'"; bad=1; fi
done <"$root/tests/oke-baseline/expected-quotas.tsv"

# PLT-670 : le scrape kubelet d'Alloy lit l'export `.targets` de la decouverte (`.output` n'existe pas
# sur discovery.kubernetes), le ClusterRole rendu permet le proxy de noeud, et les metriques de
# sauvegarde du plugin barman-cloud passent la liste admise.
kustomize build --enable-helm "$cluster/observability" >"$out/observability.yaml"
alloy="$(yq ea -r 'select(.kind == "ConfigMap" and .metadata.name == "alloy") | .data["config.alloy"]' "$out/observability.yaml")"
if [[ "$(grep -c 'targets = discovery\.kubernetes\.nodes\.targets' <<<"$alloy")" == 2 ]] && ! grep -qE 'discovery\.kubernetes\.[a-z_]+\.output' <<<"$alloy"; then echo "PASS: alloy lit discovery.kubernetes.*.targets"; else echo "FAIL: alloy lit un export inexistant de discovery.kubernetes"; bad=1; fi
if [[ "$(yq ea -r 'select(.kind == "ClusterRole" and .metadata.name == "alloy") | .rules[] | select(.resources[] == "nodes/proxy") | .verbs | join(",")' "$out/observability.yaml")" == get ]]; then echo "PASS: alloy a get nodes/proxy"; else echo "FAIL: alloy sans get nodes/proxy (ou plus que get)"; bad=1; fi
for m in last_available_backup_timestamp last_failed_backup_timestamp first_recoverability_point; do
  if grep -E '^ *regex += "up\|' <<<"$alloy" | grep -q "barman_cloud_cloudnative_pg_io_$m"; then echo "PASS: barman $m admise"; else echo "FAIL: barman $m absente de la liste admise"; bad=1; fi
done

[[ $bad -eq 0 ]] && echo "STATIC=PASS"
[[ $bad -eq 0 ]]
