#!/usr/bin/env bash
# PLT-676 : Job Kubernetes d'une revue Pi, hors d'Optio (option B de docs/operations/optio-pi-isolation.md).
#
# Rend, sans appel réseau, le Job d'UNE revue : un pod neuf par revue, image et bundle Pi de
# pi-release.json (aucun nouveau runtime), aucun jeton Kubernetes, aucun volume partagé.
#   - conteneur d'initialisation « fetch » : seul à monter le Secret du jeton GitHub en lecture
#     (créé par le runner pour ce Job, permissions contents:read), récupère le dépôt au SHA exact,
#     vérifie HEAD, écrit le diff base...head et les consignes du commit de base (jamais de la PR) ;
#   - conteneur « review » : rôle pr-reviewer, dossier de travail en lecture seule, aucun jeton
#     GitHub, sortie réseau limitée à Agentgateway (CiliumNetworkPolicy du namespace).
# Le runner vérifie la signature de l'enveloppe avant d'appeler ce script ; ici, seule la
# concordance enveloppe / PR / têtes est contrôlée.
#
# Usage :
#   bash scripts/optio/review-job-render.sh --release FILE --repo owner/nom --pr N --head SHA --base SHA
#        --envelope LINE --fetch-secret NOM [--namespace factory-review]
# Sortie : le Job en JSON (stdout). Codes : 0 rendu, 2 entrée invalide (rien n'est rendu).
set -euo pipefail

readonly GATEWAY_URL='http://agentgateway.agentgateway.svc.cluster.local:4000'
readonly LLM_SECRET='factory-review-llm'
readonly LLM_KEY='FACTORY_REVIEW_AGENTGATEWAY_KEY'
# Entrée du rôle pr-reviewer dans l'image Pi (agent-harness, lot PLT-672) : lit /work, écrit une
# seule ligne FACTORY_REVIEW_VERDICT sur stdout. À confirmer contre l'image publiée.
readonly REVIEW_COMMAND='["node","/opt/harness/pi/review-job.mjs"]'
readonly UID_GID=1001

die() { echo "optio-review-job-render: $*" >&2; exit 2; }

release="" repo="" pr="" head="" base="" envelope="" fetch_secret="" namespace=factory-review
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release|--repo|--pr|--head|--base|--envelope|--fetch-secret|--namespace)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --release) release=$2 ;; --repo) repo=$2 ;; --pr) pr=$2 ;; --head) head=$2 ;; --base) base=$2 ;;
        --envelope) envelope=$2 ;; --fetch-secret) fetch_secret=$2 ;; --namespace) namespace=$2 ;;
      esac
      shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
command -v jq >/dev/null || die "jq is required"
[ -r "$release" ] || die "--release FILE required"
[[ "$repo" =~ ^[a-z0-9_.-]+/[a-z0-9_.-]+$ ]] || die "--repo owner/name (lower case) required"
[[ "$pr" =~ ^[1-9][0-9]{0,6}$ ]] || die "--pr must be a positive integer"
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "--head must be a full SHA"
[[ "$base" =~ ^[0-9a-f]{40}$ ]] || die "--base must be a full SHA"
[[ "$fetch_secret" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--fetch-secret must be a DNS label"
[[ "$namespace" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--namespace must be a DNS label"
# Pas de répétition {1,4096} : la limite des regex POSIX (RE_DUP_MAX, 255) la rendrait invalide.
[[ "$envelope" =~ ^FACTORY_ROLE_ENVELOPE=v1\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)$ ]] || die "--envelope malformed"
body=${BASH_REMATCH[1]}
[ "${#body}" -le 4096 ] && [ "${#BASH_REMATCH[2]}" -eq 86 ] || die "--envelope malformed"

# Charge utile de l'enveloppe (base64url sans remplissage) : rôle et cible doivent être ceux du Job.
b64=$(printf '%s' "$body" | tr '_-' '/+')
while [ $(( ${#b64} % 4 )) -ne 0 ]; do b64="$b64="; done
payload=$(printf '%s' "$b64" | jq -Rr '@base64d' 2>/dev/null) || die "--envelope payload unreadable"
jq -e --arg repo "$repo" --argjson pr "$pr" --arg head "$head" --arg base "$base" '
  type == "object" and .role == "pr-reviewer" and .repo == $repo and .pr == $pr
  and .head == $head and .base == $base and (.model | IN("text/strong", "code/frontier"))
  and (.nonce | type == "string" and test("^[a-f0-9]{32}$"))' <<<"$payload" >/dev/null 2>&1 ||
  die "envelope does not match: role pr-reviewer, repo, pr, head, base, model and nonce required"
model=$(jq -r '.model' <<<"$payload")
nonce=$(jq -r '.nonce' <<<"$payload")

image=$(jq -er '.pi.image | strings | select(test("^[a-z0-9][a-z0-9.:/_-]+@sha256:[a-f0-9]{64}$"))' "$release") ||
  die "release: pinned pi.image required"

# Script du conteneur fetch. Les valeurs viennent de l'environnement, jamais interpolées dans le code.
read -r -d '' FETCH <<'EOF' || true
set -euo pipefail
umask 077
cd /work
token=$(cat /run/github/token)
git init -q repo
git -C repo remote add origin "https://github.com/${REVIEW_REPO}.git"
auth="Authorization: Basic $(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n')"
git -C repo -c http.extraHeader="$auth" fetch -q --depth=200 origin "$REVIEW_HEAD" "$REVIEW_BASE"
git -C repo -c advice.detachedHead=false checkout -q "$REVIEW_HEAD"
[ "$(git -C repo rev-parse HEAD)" = "$REVIEW_HEAD" ] || { echo "FETCH=FAIL head mismatch" >&2; exit 1; }
git -C repo cat-file -e "$REVIEW_BASE^{commit}" || { echo "FETCH=FAIL base missing" >&2; exit 1; }
git -C repo diff --no-color "$REVIEW_BASE...$REVIEW_HEAD" >"pr-${REVIEW_PR}.diff"
mkdir -p trusted
for f in AGENTS.md CLAUDE.md README.md; do
  git -C repo show "$REVIEW_BASE:$f" >"trusted/$f" 2>/dev/null || rm -f "trusted/$f"
done
printf '%s\n' "$REVIEW_ENVELOPE" >task.md
git -C repo remote remove origin
echo "FETCH=PASS head=$REVIEW_HEAD base=$REVIEW_BASE"
EOF

name="review-${pr}-${head:0:12}-${nonce:0:8}"
jq -n --arg name "$name" --arg ns "$namespace" --arg image "$image" --arg repo "$repo" \
  --arg pr "$pr" --arg head "$head" --arg base "$base" --arg envelope "$envelope" --arg model "$model" \
  --arg nonce "$nonce" --arg fetch "$FETCH" --arg secret "$fetch_secret" --arg gw "$GATEWAY_URL" \
  --arg llm "$LLM_SECRET" --arg llmkey "$LLM_KEY" --argjson cmd "$REVIEW_COMMAND" --argjson uid "$UID_GID" '
  def csc: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true,
            capabilities: {drop: ["ALL"]}, seccompProfile: {type: "RuntimeDefault"}};
  {apiVersion: "batch/v1", kind: "Job",
   metadata: {name: $name, namespace: $ns,
     labels: {"app.kubernetes.io/name": "factory-review-job", "app.kubernetes.io/part-of": "factory-review",
              "factory.review/pr": $pr, "factory.review/head": $head},
     annotations: {"factory.review/repo": $repo, "factory.review/base": $base, "factory.review/nonce": $nonce}},
   spec: {backoffLimit: 0, activeDeadlineSeconds: 1200, ttlSecondsAfterFinished: 86400,
     template: {
       metadata: {labels: {"app.kubernetes.io/name": "factory-review-job", "app.kubernetes.io/part-of": "factory-review",
                           "factory.review/pr": $pr, "factory.review/head": $head}},
       spec: {restartPolicy: "Never", serviceAccountName: "review-job", automountServiceAccountToken: false,
         enableServiceLinks: false, hostNetwork: false, hostPID: false, hostIPC: false,
         securityContext: {runAsNonRoot: true, runAsUser: $uid, runAsGroup: $uid, fsGroup: $uid,
                           fsGroupChangePolicy: "OnRootMismatch", seccompProfile: {type: "RuntimeDefault"}},
         volumes: [
           {name: "work", emptyDir: {sizeLimit: "1Gi"}},
           {name: "tmp", emptyDir: {sizeLimit: "512Mi"}},
           {name: "github-read", secret: {secretName: $secret, defaultMode: 256, optional: false}}],
         initContainers: [{name: "fetch", image: $image, command: ["bash", "-c", $fetch],
           env: [{name: "REVIEW_REPO", value: $repo}, {name: "REVIEW_PR", value: $pr},
                 {name: "REVIEW_HEAD", value: $head}, {name: "REVIEW_BASE", value: $base},
                 {name: "REVIEW_ENVELOPE", value: $envelope}, {name: "HOME", value: "/tmp"}],
           securityContext: csc,
           resources: {requests: {cpu: "50m", memory: "128Mi"}, limits: {cpu: "500m", memory: "512Mi"}},
           volumeMounts: [{name: "work", mountPath: "/work"}, {name: "tmp", mountPath: "/tmp"},
                          {name: "github-read", mountPath: "/run/github", readOnly: true}]}],
         containers: [{name: "review", image: $image, command: $cmd, workingDir: "/work/repo",
           env: [{name: "FACTORY_AGENT_NAME", value: "pr-reviewer"}, {name: "FACTORY_MODEL_CAPABILITY", value: $model},
                 {name: "FACTORY_SHELL_POLICY", value: "forbidden"}, {name: "FACTORY_PROMPT_FILE", value: "/work/task.md"},
                 {name: "FACTORY_REVIEW_DIFF", value: "/work/pr-\($pr).diff"},
                 {name: "FACTORY_TRUSTED_DIR", value: "/work/trusted"},
                 {name: "AGENT_WORK_DIR", value: "/work/repo"}, {name: "AGENT_OUT_DIR", value: "/tmp/agent-out"},
                 {name: "AGENTGATEWAY_URL", value: $gw}, {name: "HOME", value: "/tmp"},
                 {name: "AGENTGATEWAY_API_KEY", valueFrom: {secretKeyRef: {name: $llm, key: $llmkey}}}],
           securityContext: csc,
           resources: {requests: {cpu: "100m", memory: "512Mi"}, limits: {cpu: "1", memory: "2Gi"}},
           volumeMounts: [{name: "work", mountPath: "/work", readOnly: true}, {name: "tmp", mountPath: "/tmp"}]}]}}}}'
