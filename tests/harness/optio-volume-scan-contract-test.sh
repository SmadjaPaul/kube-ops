#!/usr/bin/env bash
# PLT-942 : contrat du CronJob optio-volume-scan, hors réseau (Kustomize, Kyverno CLI, faux kubectl).
# Simulation seulement : ni `--apply`, ni droit de suppression de volume ; scripts montés identiques à scripts/optio ;
# l'admission accepte le pod créé par orphan-pvc-scan.sh et refuse ses variantes.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for tool in jq yq kustomize kyverno; do
  command -v "$tool" >/dev/null || { echo "OPTIO_VOLUME_SCAN=BLOCKED missing_tool=$tool" >&2; exit 2; }
done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/optio-volume-scan.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_VOLUME_SCAN=FAIL $*" >&2; exit 1; }
name=optio-volume-scan
app="$repo_root/k8s/applications/platform/optio"

# Rendu sans le chart Optio (réseau) : le fichier du CronJob, la base des scripts, puis la racine de sécurité.
{ cat "$app/volume-scan.yaml"; echo ---; kustomize build "$repo_root/scripts/optio"; echo ---
  kustomize build "$repo_root/k8s/infrastructure/security/optio-agents"; } | yq -o=json -I=0 '.' | jq -s '.' >"$tmp/render.json"
obj() { jq -e --arg k "$1" --arg n "$2" '[.[] | select(.kind == $k and .metadata.name == $n)] | if length == 1 then .[0] else error("absent") end' "$tmp/render.json"; }
for entry in volume-scan.yaml ../../../../scripts/optio; do
  grep -qxF -- "  - $entry" "$app/kustomization.yaml" || fail "non rendu : $entry"
done

# 1. Les fichiers montés sont ceux du dépôt.
for file in orphan-pvc-janitor.sh orphan-pvc-scan.sh pi-release.json; do
  obj ConfigMap "$name-scripts" | jq -j --arg s "$file" '.data[$s]' | cmp -s - "$repo_root/scripts/optio/$file" || fail "fichier monté différent : $file"
done

# 2. CronJob : une fois par jour, hors 01:30-05:00 UTC et hors dimanche matin, borné ; ni `--apply` ni garde modifiée.
obj CronJob "$name" | jq -e '
  .spec.concurrencyPolicy == "Forbid" and .spec.timeZone == "Etc/UTC"
  and (.spec.schedule | capture("^(?<m>[0-9]+) (?<h>[0-9]+) \\* \\* \\*$") | (.h | tonumber) >= 12)
  and (.spec.jobTemplate.spec | .activeDeadlineSeconds > 0 and .backoffLimit == 0)
  and (.spec.jobTemplate.spec.template.spec | .priorityClassName == "optio-maintenance"
       and all(.volumes[]; .persistentVolumeClaim == null)
       and (.containers[0] | .command == ["/bin/bash", "/scripts/orphan-pvc-janitor.sh"] and .args == null
            and [.env[].name] == ["HOME"] and (.image | contains("@sha256:"))))' >/dev/null || fail "CronJob"

# 3. Droits exacts : dans optio, puis lecture des volumes Longhorn. Aucune suppression de volume.
rights() { jq -c --arg ns "$1" --arg n "$name" '[.[] | select(.kind == "Role" and .metadata.name == $n and (.metadata.namespace // "optio") == $ns)
  | .rules[] | {((.apiGroups + .resources) | join("/")): (.verbs | sort | join(","))}] | add' "$tmp/render.json"; }
[[ "$(rights optio)" == '{"apps/statefulsets":"list","/persistentvolumeclaims":"list","/pods":"create,delete,get,list,watch","/pods/exec":"create,get"}' ]] \
  || fail "droits dans optio : $(rights optio)"
[[ "$(rights longhorn-system)" == '{"longhorn.io/volumes":"list"}' ]] || fail "droits dans longhorn-system : $(rights longhorn-system)"
jq -e --arg n "$name" '[.[] | select(.kind == "RoleBinding" or .kind == "ClusterRoleBinding")]
  | length == 2 and all(.[]; .kind == "RoleBinding" and .roleRef.kind == "Role" and .roleRef.name == $n
      and .subjects == [{kind: "ServiceAccount", name: $n, namespace: "optio"}])' "$tmp/render.json" >/dev/null || fail "liaisons"

# 4. Admission : fermée à l'échec, sur ce compte, en refus ; exec et suppression bornés par nom (la CLI ne les joue pas).
obj ValidatingAdmissionPolicy "$name-scope" >"$tmp/policy.json"
jq -e --arg u "request.userInfo.username == 'system:serviceaccount:optio:$name'" '.spec.failurePolicy == "Fail"
  and [.spec.matchConditions[].expression] == [$u]
  and .spec.matchConstraints.resourceRules[0].operations == ["CREATE", "UPDATE", "DELETE", "CONNECT"]
  and .spec.matchConstraints.resourceRules[0].resources == ["pods", "pods/*"]
  and .spec.validations[0].expression == "request.operation == '"'CREATE'"' || request.name.matches('"'^orphan-scan-[0-9a-f]{24}\$'"')"' \
  "$tmp/policy.json" >/dev/null || fail "politique"
obj ValidatingAdmissionPolicyBinding "$name-scope" | jq -e --arg n "$name-scope" '.spec == {policyName: $n, validationActions: ["Deny"]}' >/dev/null || fail "liaison d'admission"

# 5. Le pod réellement créé par le scan est admis, ses variantes sont refusées.
cat >"$tmp/kubectl" <<'SH'
#!/usr/bin/env bash
[ "$1" = apply ] && cat >"$POD_OUT"
exit 1
SH
chmod +x "$tmp/kubectl"
POD_OUT="$tmp/pod.yaml" KUBECTL="$tmp/kubectl" bash "$repo_root/scripts/optio/orphan-pvc-scan.sh" optio-repo-0123456789abcdef01234567 >/dev/null
yq -o=json '.' "$tmp/pod.yaml" >"$tmp/base.json"
jq 'del(.spec.matchConditions)' "$tmp/policy.json" | yq -p=json -o=yaml '.' >"$tmp/vap.yaml"
cases=0
admit() { # admit <cas> <pass|fail> <filtre jq>
  local summary
  jq "$3" "$tmp/base.json" >"$tmp/admit.json"
  kyverno apply "$tmp/vap.yaml" --resource "$tmp/admit.json" --remove-color >"$tmp/admit.log" 2>&1 || true
  summary="$(grep -E '^pass: [0-9]+' "$tmp/admit.log" || true)"
  case "$2" in
    pass) [[ $summary =~ ^pass:\ [1-9][0-9]*,\ fail:\ 0,\ warn:\ 0,\ error:\ 0, ]] ;;
    fail) [[ $summary =~ fail:\ [1-9][0-9]*,\ warn:\ 0,\ error:\ 0, ]] ;;
  esac || fail "admission cas=$1 attendu=$2 : $(tr '\n' ' ' <"$tmp/admit.log")"
  cases=$((cases + 1))
}
C='.spec.containers[0]'
admit scan pass '.'
admit autre-nom fail '.metadata.name = "x"'
admit sans-label fail 'del(.metadata.labels)'
admit label-en-plus fail '.metadata.labels["x"] = "y"'
admit reseau-hote fail '.spec.hostNetwork = true'
admit lifecycle fail "$C.lifecycle = {postStart: {exec: {command: [\"true\"]}}}"
admit jeton fail 'del(.spec.automountServiceAccountToken)'
admit image fail "$C.image = \"docker.io/library/alpine:3\""
admit commande fail "$C.command = [\"sh\"]"
admit arguments fail "$C.args = [\"x\"]"
admit variable fail "$C.env = [{name: \"X\", value: \"y\"}]"
admit secret-env fail "$C.envFrom = [{secretRef: {name: \"x\"}}]"
admit second-conteneur fail ".spec.containers += [$C + {name: \"x\"}]"
admit init fail ".spec.initContainers = [$C]"
admit volume-en-plus fail '.spec.volumes += [{name: "s", emptyDir: {}}]'
admit volume-secret fail '.spec.volumes[0] = {name: "ws", secret: {secretName: "x"}}'
admit volume-ecriture fail '.spec.volumes[1].persistentVolumeClaim.readOnly = false'
admit autre-volume fail '.spec.volumes[1].persistentVolumeClaim.claimName = "home-optio-repo-ffffffffffffffffffffffff-0"'

echo "OPTIO_VOLUME_SCAN=PASS admission_cas=$cases"
