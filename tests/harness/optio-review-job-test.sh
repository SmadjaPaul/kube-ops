#!/usr/bin/env bash
# PLT-676 : tests hors réseau de scripts/optio/review-job-render.sh (Job de revue Pi, option B).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/review-job-render.sh"
command -v jq >/dev/null || { echo "OPTIO_REVIEW_JOB=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "OPTIO_REVIEW_JOB=FAIL $*" >&2; exit 1; }
cases=0
for list in check-bash-tests.list check-bash-tests-ci.list; do
  grep -qx 'tests/harness/optio-review-job-test.sh' "$repo_root/scripts/$list" || fail "reason=not_listed list=$list"
done

H=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
N=0123456789abcdef0123456789abcdef
SIG=$(printf 'A%.0s' $(seq 1 86))
envelope() { # envelope [champ=valeur JSON]... : charge utile pr-reviewer (signature factice, non vérifiée ici)
  local p
  p=$(jq -cn --arg h "$H" --arg b "$B" --arg n "$N" '{v: 1, kid: "k", role: "pr-reviewer", repo: "smadjapaul/kube-ops",
    pr: 7, head: $h, base: $b, model: "text/strong", iat: 1, exp: 2, nonce: $n, prompt_sha256: ("a" * 64)}')
  for kv in "$@"; do p=$(jq -c --argjson x "{${kv}}" '. + $x' <<<"$p"); done
  printf 'FACTORY_ROLE_ENVELOPE=v1.%s.%s' "$(printf '%s' "$p" | base64 | tr -d '\n=' | tr '+/' '-_')" "$SIG"
}
release="$repo_root/scripts/optio/pi-release.json"
BSHA=$(printf 'c%.0s' $(seq 1 64))
render() { # render <cas> <rc> [arguments en plus]
  local name=$1 want=$2 rc=0
  shift 2
  bash "$script" --release "$release" --repo smadjapaul/kube-ops --pr 7 --head "$H" --base "$B" \
    --bundle-sha256 "$BSHA" "$@" >"$tmp/job.json" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want err=$(cat "$tmp/err")"
  cases=$((cases + 1))
}
has() { jq -e "$1" "$tmp/job.json" >/dev/null || fail "case=$2 check=$1"; }

render nominal 0 --envelope "$(envelope)"
image=$(jq -r '.pi.image' "$release")
pod='.spec.template.spec'
main="$pod.containers[0]"
# Image Pi existante, épinglée : aucun nouveau runtime. Un seul conteneur, aucun conteneur d'initialisation.
has "($pod.containers | length == 1) and $main.image == \"$image\"" image
has "($pod.initContainers // []) | length == 0" no-init
# Un pod neuf par revue, jamais relancé, borné dans le temps.
has '.kind == "Job" and .spec.backoffLimit == 0 and .spec.activeDeadlineSeconds == 1200 and .spec.ttlSecondsAfterFinished == 86400' job
has ".metadata.name == \"review-7-${H:0:12}-$(printf %s smadjapaul/kube-ops | shasum -a 256 | cut -c1-8)\" and .metadata.namespace == \"factory-review\"" name
# Verrou de déduplication : le nom ne dépend ni du nonce ni de l'enveloppe, seulement de (dépôt, PR, tête).
first=$(jq -r .metadata.name "$tmp/job.json")
render same-name-other-nonce 0 --envelope "$(envelope '"nonce":"fedcba9876543210fedcba9876543210"')"
[ "$(jq -r .metadata.name "$tmp/job.json")" = "$first" ] || fail "case=name-depends-on-nonce"
render again 0 --envelope "$(envelope)"
has "$pod.imagePullSecrets == [{\"name\": \"factory-review-ghcr-pull\"}]" image-pull-secret
# Aucun jeton Kubernetes, aucun volume partagé ni secret ni hôte, restrictions de k8s/CLAUDE.md.
has "$pod.automountServiceAccountToken == false and $pod.serviceAccountName == \"review-job\" and $pod.enableServiceLinks == false" sa
has "$pod.hostNetwork == false and $pod.hostPID == false and $pod.hostIPC == false" host
has "$pod.dnsConfig.options == [{\"name\": \"ndots\", \"value\": \"1\"}]" ndots
has "$pod.securityContext.runAsNonRoot == true and $pod.securityContext.fsGroupChangePolicy == \"OnRootMismatch\"" pod-sc
has "[$pod.volumes[] | keys[] | select(. != \"name\")] | all(IN(\"emptyDir\", \"configMap\"))" volumes
has "[$pod.volumes[] | select(.emptyDir) | .emptyDir.sizeLimit] | all(. != null)" emptydir-limit
has "[$pod.volumes[] | select(.configMap) | .configMap.name] == [\"review-bundle-${BSHA:0:16}\"]" bundle
has ".metadata.annotations[\"factory.review/bundle-sha256\"] == \"$BSHA\" and ([$main.env[] | select(.name == \"FACTORY_BUNDLE_SHA256\")][0].value == \"$BSHA\")" bundle-sha
# Contrat du lot 3 (agent-harness #147, review-job.mjs) : le pod n'a pas git ; la merge-base est la base signée
# dans l'enveloppe, une seule valeur.
has ".metadata.annotations[\"factory.review/merge-base\"] == \"$B\" and ([$main.env[] | select(.name == \"FACTORY_REVIEW_MERGE_BASE\")][0].value == \"$B\")" merge-base
has "[$main.env[] | select(.name == \"FACTORY_TRUSTED_DIR\")][0].value == \"/work\" and [$main.volumeMounts[] | select(.name == \"work\")][0].mountPath == \"/work\"" bundle-dir
has "$main.securityContext | .allowPrivilegeEscalation == false and .readOnlyRootFilesystem == true and .capabilities.drop == [\"ALL\"]" container-sc
has "$main.resources.limits.cpu and $main.resources.limits.memory and $main.resources.requests.memory" resources
# Données en lecture seule, aucun jeton GitHub ni variable Optio, une seule valeur lue d'un Secret.
has "[$main.volumeMounts[] | select(.mountPath == \"/work\")][0].readOnly == true" work-read-only
has "[$main.env[] | .name] | all(test(\"GITHUB|GH_TOKEN|OPTIO\") | not)" no-github-env
has "[$main.env[] | select(.valueFrom)] | map(.valueFrom.secretKeyRef.name) == [\"factory-review-llm\"]" only-gateway-key
has "($main.envFrom // []) | length == 0" no-env-from
has "[$main.env[] | select(.name == \"FACTORY_SHELL_POLICY\")][0].value == \"forbidden\"" no-shell
has "[$main.env[] | select(.name == \"FACTORY_AGENT_NAME\")][0].value == \"pr-reviewer\"" role
has "[$main.env[] | select(.name == \"FACTORY_TASK_ID\")][0].value == .metadata.name" task-id
has "[$main.env[] | select(.name == \"FACTORY_REVIEW_DIFF\")][0].value == \"/work/pr.diff\"" diff
cases=$((cases + 1))

# Refus : enveloppe d'un autre rôle, d'une autre PR ou tête, modèle brut, entrées invalides.
render wrong-role 2 --envelope "$(envelope '"role":"repair"')"
render wrong-pr 2 --envelope "$(envelope '"pr":8')"
render wrong-head 2 --envelope "$(envelope "\"head\":\"$B\"")"
render wrong-base 2 --envelope "$(envelope "\"base\":\"$H\"")"
render raw-model 2 --envelope "$(envelope '"model":"minimax-m2"')"
render bad-nonce 2 --envelope "$(envelope '"nonce":"x"')"
render malformed 2 --envelope 'FACTORY_ROLE_ENVELOPE=v1.abc'
render short-head 2 --envelope "$(envelope)" --head abc
render bad-bundle-sha 2 --envelope "$(envelope)" --bundle-sha256 abc
render no-separate-merge-base 2 --envelope "$(envelope)" --merge-base "$B"
render namespace-fixed 2 --envelope "$(envelope)" --namespace other
render upper-repo 2 --envelope "$(envelope)" --repo SmadjaPaul/kube-ops
jq '.pi.image = "ghcr.io/x/y:latest"' "$release" >"$tmp/release.json"
rc=0; bash "$script" --release "$tmp/release.json" --repo smadjapaul/kube-ops --pr 7 --head "$H" --base "$B" \
  --bundle-sha256 "$BSHA" --envelope "$(envelope)" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=unpinned-image rc=$rc"; cases=$((cases + 1))

# Paquet : ConfigMap immuable, nom et annotation liés à l'empreinte du contenu, clés autorisées seulement.
bundle="$repo_root/scripts/optio/review-bundle-render.sh"
mkdir -p "$tmp/b"; printf 'diff --git a/x b/x\n' >"$tmp/b/pr.diff"; printf '%s\nConsigne.\n' "$(envelope)" >"$tmp/b/task.md"
printf '# Consignes de base\n' >"$tmp/b/trusted-AGENTS.md"
bash "$bundle" --dir "$tmp/b" >"$tmp/cm.json" || fail "case=bundle-nominal"
jq -e '.kind == "ConfigMap" and .immutable == true and .metadata.namespace == "factory-review"
  and (.metadata.annotations["factory.review/bundle-sha256"] | test("^[0-9a-f]{64}$"))
  and .metadata.name == "review-bundle-" + .metadata.annotations["factory.review/bundle-sha256"][0:16]
  and (.data | keys) == ["pr.diff", "task.md", "trusted-AGENTS.md"]' "$tmp/cm.json" >/dev/null ||
  fail "case=bundle-shape out=$(cat "$tmp/cm.json")"
sha=$(jq -r '.metadata.annotations["factory.review/bundle-sha256"]' "$tmp/cm.json")
recomputed=$(jq '.data' "$tmp/cm.json" | node -e '
  let s = ""; process.stdin.on("data", (c) => (s += c)).on("end", () => {
    const c = require("crypto"), d = JSON.parse(s), h = (v) => c.createHash("sha256").update(v, "utf8").digest("hex");
    console.log(h(Object.keys(d).sort().map((k) => k + "\0" + h(d[k])).join("\n"))); });')
[ "$sha" = "$recomputed" ] || fail "case=bundle-sha sha=$sha recomputed=$recomputed"
printf 'autre\n' >>"$tmp/b/pr.diff"; bash "$bundle" --dir "$tmp/b" >"$tmp/cm2.json"
[ "$(jq -r .metadata.name "$tmp/cm2.json")" != "$(jq -r .metadata.name "$tmp/cm.json")" ] || fail "case=bundle-content-changes-name"
bundle_refused() { # bundle_refused <cas> : le dossier $tmp/b est refusé
  if bash "$bundle" --dir "$tmp/b" >/dev/null 2>&1; then fail "case=$1 reason=accepted"; fi
  cases=$((cases + 1))
}
printf 'x' >"$tmp/b/AGENTS.md"; bundle_refused bundle-extra-file; rm "$tmp/b/AGENTS.md"
mkdir "$tmp/b/.pi"; bundle_refused bundle-subdir; rmdir "$tmp/b/.pi"
ln -s /etc/hosts "$tmp/b/trusted-CLAUDE.md"; bundle_refused bundle-symlink; rm "$tmp/b/trusted-CLAUDE.md"
printf '\xff\xfe' >"$tmp/b/trusted-CLAUDE.md"; bundle_refused bundle-not-utf8; rm "$tmp/b/trusted-CLAUDE.md"
# Paquet de 900 000 octets : au-delà de la limite d'un argument sous Linux, accepté (fichiers, pas argv).
head -c 900000 /dev/zero | tr '\0' 'a' >"$tmp/b/pr.diff"
bash "$bundle" --dir "$tmp/b" >"$tmp/big.json" || fail "case=bundle-large"
[ "$(jq -r '.data["pr.diff"] | length' "$tmp/big.json")" -eq 900000 ] || fail "case=bundle-large-content"
cases=$((cases + 1))
# Dossier en lien symbolique : la liste autorisée ne serait pas appliquée, refus.
ln -s "$tmp/b" "$tmp/b-link"
if bash "$bundle" --dir "$tmp/b-link" >/dev/null 2>&1; then fail "case=bundle-dir-symlink"; fi
cases=$((cases + 1))
head -c 1000001 /dev/zero | tr '\0' 'a' >"$tmp/b/pr.diff"; bundle_refused bundle-too-big
printf 'd\n' >"$tmp/b/pr.diff"; rm "$tmp/b/task.md"; bundle_refused bundle-missing-task
cases=$((cases + 3))

# Vecteur partagé avec agent-harness (bundleDigest de review-job.mjs, tête ce75427e) : même paquet, même
# empreinte des deux côtés. Paquet : clés exactes, task.md = « <ligne d'enveloppe>\n<consigne> ».
mkdir -p "$tmp/v"
printf 'diff --git a/README.md b/README.md\n+ligne\n' >"$tmp/v/pr.diff"
printf 'FACTORY_ROLE_ENVELOPE=v1.e30.%s\nRelis la PR.\n' "$(printf 'A%.0s' $(seq 1 86))" >"$tmp/v/task.md"
printf '# Consignes\n' >"$tmp/v/trusted-AGENTS.md"
bash "$bundle" --dir "$tmp/v" >"$tmp/v.json"
jq -e '.metadata.annotations["factory.review/bundle-sha256"] == "d35043d24e315b16d8542716072405a592ade8f1380682e17a0387675dc43d1d"
  and (.data["task.md"] | test("^FACTORY_ROLE_ENVELOPE=v1\\.[^\n]*\nRelis la PR\\.\n$"))
  and ((.data | keys) - ["pr.diff", "task.md", "trusted-AGENTS.md", "trusted-CLAUDE.md"] | length) == 0' "$tmp/v.json" >/dev/null ||
  fail "case=shared-vector out=$(jq -c '.metadata.annotations' "$tmp/v.json")"
cases=$((cases + 1))

# Admission des Jobs (lot 5a) : le rendu passe, toute dérive est refusée. Évaluation CEL hors cluster
# par kyverno (même politique que celle appliquée au cluster ; le binding est contrôlé à part).
for tool in kyverno yq; do
  command -v "$tool" >/dev/null || { echo "OPTIO_REVIEW_JOB=BLOCKED reason=${tool}_required"; exit 2; }
done
vap="$repo_root/k8s/infrastructure/security/optio-agents/review-job-admission.yaml"
yq 'select(.kind == "ValidatingAdmissionPolicy")' "$vap" >"$tmp/vap.yaml"
yq -o=json 'select(.kind == "ValidatingAdmissionPolicyBinding")' "$vap" | jq -e '.spec == {policyName: "factory-review-job-guard",
  validationActions: ["Deny"], matchResources: {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": "factory-review"}}}}' \
  >/dev/null || fail "case=admission-binding"
yq -e '.spec.failurePolicy == "Fail"' "$tmp/vap.yaml" >/dev/null || fail "case=admission-fail-closed"
grep -qF "'$image'" "$tmp/vap.yaml" || fail "case=admission-image-not-pi-release"
cases=$((cases + 3))
render admission-base 0 --envelope "$(envelope)"
cp "$tmp/job.json" "$tmp/base.json"
admit() { # admit <cas> <pass|fail> <filtre jq appliqué au rendu>
  jq "$3" "$tmp/base.json" >"$tmp/admit.json" || fail "case=$1 jq"
  kyverno apply "$tmp/vap.yaml" --resource "$tmp/admit.json" --remove-color >"$tmp/admit.log" 2>&1 || true
  local summary
  summary=$(grep -E '^pass: [0-9]+' "$tmp/admit.log" || true)
  case "$2" in
    pass) [[ $summary =~ ^pass:\ [1-9][0-9]*,\ fail:\ 0,\ warn:\ 0,\ error:\ 0, ]] ;;
    fail) [[ $summary =~ fail:\ [1-9][0-9]*,\ warn:\ 0,\ error:\ 0, ]] ;;
  esac || fail "case=$1 want=$2 got=$(tr '\n' ' ' <"$tmp/admit.log")"
  cases=$((cases + 1))
}
P='.spec.template.spec'
C='.spec.template.spec.containers[0]'
admit admission-render pass '.'
render admission-frontier 0 --envelope "$(envelope '"model":"code/frontier"')"
cp "$tmp/job.json" "$tmp/frontier.json"
cp "$tmp/base.json" "$tmp/nominal.json"; cp "$tmp/frontier.json" "$tmp/base.json"
admit admission-render-frontier pass '.'
cp "$tmp/nominal.json" "$tmp/base.json"
admit admission-image fail "$C.image = \"docker.io/library/alpine:3\""
admit admission-sidecar fail "$P.containers += [$P.containers[0] + {name: \"x\"}]"
admit admission-init fail "$P.initContainers = [$C]"
admit admission-command fail "$C.command = [\"sh\"]"
admit admission-pull-secret-absent fail "del($P.imagePullSecrets)"
admit admission-pull-secret-other fail "$P.imagePullSecrets = [{name: \"optio-ghcr-pull\"}]"
admit admission-pull-secret-extra fail "$P.imagePullSecrets += [{name: \"factory-review-llm\"}]"
admit admission-no-command fail "del($C.command)"
admit admission-args fail "$C.args = [\"x\"]"
admit admission-lifecycle fail "$C.lifecycle = {postStart: {exec: {command: [\"sh\"]}}}"
admit admission-probe fail "$C.livenessProbe = {exec: {command: [\"sh\"]}}"
admit admission-sa fail "$P.serviceAccountName = \"default\""
admit admission-no-sa fail "del($P.serviceAccountName)"
admit admission-token fail "$P.automountServiceAccountToken = true"
admit admission-token-absent fail "del($P.automountServiceAccountToken)"
admit admission-volume-secret fail "$P.volumes += [{name: \"s\", secret: {secretName: \"factory-review-llm\"}}]"
admit admission-volume-projected fail "$P.volumes += [{name: \"p\", projected: {sources: [{serviceAccountToken: {path: \"t\"}}]}}]"
admit admission-volume-configmap fail "$P.volumes[0].configMap.name = \"kube-root-ca.crt\""
admit admission-env-from fail "$C.envFrom = [{secretRef: {name: \"factory-review-llm\"}}]"
admit admission-env-other-secret fail "$C.env += [{name: \"X\", valueFrom: {secretKeyRef: {name: \"other\", key: \"FACTORY_REVIEW_AGENTGATEWAY_KEY\"}}}]"
admit admission-env-other-key fail "$C.env += [{name: \"X\", valueFrom: {secretKeyRef: {name: \"factory-review-llm\", key: \"other\"}}}]"
admit admission-env-configmap fail "$C.env += [{name: \"X\", valueFrom: {configMapKeyRef: {name: \"x\", key: \"y\"}}}]"
admit admission-env-field fail "$C.env += [{name: \"X\", valueFrom: {fieldRef: {fieldPath: \"metadata.name\"}}}]"
# Code libre avec la clé LLM : variable ajoutée, remplacée ou revalorisée.
E="$C.env"
set_env() { printf '(%s[] | select(.name == "%s") | .value) = "%s"' "$E" "$1" "$2"; }
admit admission-env-node-options fail "$E += [{name: \"NODE_OPTIONS\", value: \"--import=data:text/javascript,0\"}]"
admit admission-env-renamed fail "($E[] | select(.name == \"HOME\")) = {name: \"NODE_OPTIONS\", value: \"--import=data:text/javascript,0\"}"
admit admission-env-duplicate fail "$E += [{name: \"HOME\", value: \"/tmp\"}]"
admit admission-env-missing fail "del($E[] | select(.name == \"FACTORY_SHELL_POLICY\"))"
admit admission-env-absent fail "del($E)"
for name in FACTORY_AGENT_NAME FACTORY_TASK_ID FACTORY_MODEL_CAPABILITY FACTORY_SHELL_POLICY FACTORY_PROMPT_FILE \
  FACTORY_REVIEW_DIFF FACTORY_TRUSTED_DIR AGENT_WORK_DIR FACTORY_BUNDLE_SHA256 FACTORY_REVIEW_MERGE_BASE \
  AGENT_OUT_DIR AGENTGATEWAY_URL HOME AGENTGATEWAY_API_KEY; do
  admit "admission-env-value-$name" fail "$(set_env "$name" x)"
done
admit admission-env-key-literal fail "($E[] | select(.name == \"AGENTGATEWAY_API_KEY\")) = {name: \"AGENTGATEWAY_API_KEY\", value: \"x\"}"
admit admission-env-secret-other-name fail "($E[] | select(.name == \"HOME\")) = {name: \"HOME\", valueFrom: {secretKeyRef: {name: \"factory-review-llm\", key: \"FACTORY_REVIEW_AGENTGATEWAY_KEY\"}}}"
# Code libre par un montage : le paquet (ou tout volume) sur le code de l'image.
M="$C.volumeMounts"
admit admission-mount-over-code fail "$M += [{name: \"work\", mountPath: \"/opt/harness/pi\"}]"
admit admission-mount-moved fail "$M[0].mountPath = \"/opt/harness/pi\""
admit admission-mount-tmp-moved fail "$M[1].mountPath = \"/opt/harness/pi\""
admit admission-mount-writable fail "$M[0].readOnly = false"
admit admission-mount-subpath fail "$M[0].subPath = \"task.md\""
admit admission-mount-subpath-expr fail "$M[1].subPathExpr = \"x\""
admit admission-mount-propagation fail "$M[1].mountPropagation = \"HostToContainer\""
admit admission-mount-swapped fail "$M[0].name = \"tmp\" | $M[1].name = \"work\""
admit admission-volume-extra fail "$P.volumes += [{name: \"x\", configMap: {name: \"review-bundle-0000000000000000\"}}]"
admit admission-volume-items fail "$P.volumes[0].configMap.items = [{key: \"task.md\", path: \"review-job.mjs\"}]"
admit admission-volume-work-emptydir fail "$P.volumes[0] = {name: \"work\", emptyDir: {}}"
admit admission-volume-tmp-configmap fail "$P.volumes[1] = {name: \"tmp\", configMap: {name: \"review-bundle-0000000000000000\"}}"
admit admission-volume-absent fail "del($P.volumes)"
admit admission-working-dir fail "$C.workingDir = \"/tmp\""
admit admission-volume-devices fail "$C.volumeDevices = [{name: \"tmp\", devicePath: \"/dev/x\"}]"
admit admission-node-name fail "$P.nodeName = \"x\""
admit admission-tolerations fail "$P.tolerations = [{operator: \"Exists\"}]"

echo "OPTIO_REVIEW_JOB=PASS cases=$cases"
