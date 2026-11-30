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
render() { # render <cas> <rc> [arguments en plus]
  local name=$1 want=$2 rc=0
  shift 2
  bash "$script" --release "$release" --repo smadjapaul/kube-ops --pr 7 --head "$H" --base "$B" \
    --fetch-secret review-7-fetch "$@" >"$tmp/job.json" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq "$want" ] || fail "case=$name rc=$rc want=$want err=$(cat "$tmp/err")"
  cases=$((cases + 1))
}
has() { jq -e "$1" "$tmp/job.json" >/dev/null || fail "case=$2 check=$1"; }

render nominal 0 --envelope "$(envelope)"
image=$(jq -r '.pi.image' "$release")
pod='.spec.template.spec'
main="$pod.containers[0]"
init="$pod.initContainers[0]"
# Image et bundle Pi existants, épinglés : aucun nouveau runtime.
has "[$pod.containers[], $pod.initContainers[] | .image] | all(. == \"$image\")" image
has "$pod.containers | length == 1" one-container
# Un pod neuf par revue, jamais relancé, borné dans le temps.
has '.kind == "Job" and .spec.backoffLimit == 0 and .spec.activeDeadlineSeconds == 1200 and .spec.ttlSecondsAfterFinished == 86400' job
has ".metadata.name == \"review-7-${H:0:12}-${N:0:8}\" and .metadata.namespace == \"factory-review\"" name
# Aucun jeton Kubernetes, aucun volume partagé ni hôte, restrictions de k8s/CLAUDE.md.
has "$pod.automountServiceAccountToken == false and $pod.serviceAccountName == \"review-job\" and $pod.enableServiceLinks == false" sa
has "$pod.hostNetwork == false and $pod.hostPID == false and $pod.hostIPC == false" host
has "$pod.securityContext.runAsNonRoot == true and $pod.securityContext.fsGroupChangePolicy == \"OnRootMismatch\"" pod-sc
has "[$pod.volumes[] | keys[] | select(. != \"name\")] | all(IN(\"emptyDir\", \"secret\"))" volumes
has "[$pod.volumes[] | select(.emptyDir) | .emptyDir.sizeLimit] | all(. != null)" emptydir-limit
has "[$pod.containers[], $pod.initContainers[] | .securityContext | .allowPrivilegeEscalation == false and .readOnlyRootFilesystem == true and .capabilities.drop == [\"ALL\"]] | all" container-sc
has "[$pod.containers[], $pod.initContainers[] | .resources.limits.cpu and .resources.limits.memory and .resources.requests.memory] | all" resources
# Le jeton GitHub (lecture) n'est monté que dans fetch ; le conteneur de revue n'a ni jeton ni écriture.
has "[$init.volumeMounts[] | select(.name == \"github-read\")] | length == 1" fetch-token
has "[$main.volumeMounts[] | select(.name == \"github-read\")] | length == 0" review-no-token
has "[$main.env[] | .name] | all(test(\"GITHUB|GH_TOKEN|OPTIO\") | not)" review-no-github-env
has "[$main.volumeMounts[] | select(.mountPath == \"/work\")][0].readOnly == true" work-read-only
has "[$main.env[] | select(.valueFrom)] | map(.valueFrom.secretKeyRef.name) == [\"factory-review-llm\"]" only-gateway-key
has "[$main.env[] | select(.name == \"FACTORY_SHELL_POLICY\")][0].value == \"forbidden\"" no-shell
has "[$main.env[] | select(.name == \"FACTORY_AGENT_NAME\")][0].value == \"pr-reviewer\"" role
# Diff lié au SHA : fetch vérifie HEAD, prend les consignes du commit de base, jamais de la PR.
has "$init.command[2] | contains(\"rev-parse HEAD)\\\" = \\\"\$REVIEW_HEAD\\\"\")" head-check
has "$init.command[2] | contains(\"\$REVIEW_BASE:\$f\")" trusted-from-base
has "$init.command[2] | contains(\"\$REVIEW_BASE...\$REVIEW_HEAD\")" diff-range
has "[$init.env[] | select(.name == \"REVIEW_HEAD\")][0].value == \"$H\"" head-env
# Aucune valeur de l'enveloppe ou du dépôt n'est interpolée dans le script de fetch.
if jq -r "$init.command[2]" "$tmp/job.json" | grep -qE "$H|$N|smadjapaul"; then fail "case=no-interpolation"; fi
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
render bad-secret-name 2 --envelope "$(envelope)" --fetch-secret 'Bad_Name'
render upper-repo 2 --envelope "$(envelope)" --repo SmadjaPaul/kube-ops
jq '.pi.image = "ghcr.io/x/y:latest"' "$release" >"$tmp/release.json"
rc=0; bash "$script" --release "$tmp/release.json" --repo smadjapaul/kube-ops --pr 7 --head "$H" --base "$B" \
  --fetch-secret s --envelope "$(envelope)" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "case=unpinned-image rc=$rc"; cases=$((cases + 1))

echo "OPTIO_REVIEW_JOB=PASS cases=$cases"
