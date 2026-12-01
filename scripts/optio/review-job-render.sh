#!/usr/bin/env bash
# PLT-676 : Job Kubernetes d'une revue Pi, hors d'Optio (option B de docs/operations/optio-pi-isolation.md).
#
# Rend, sans appel réseau, le Job d'UNE revue : un pod neuf par revue, image et bundle Pi de
# pi-release.json (aucun nouveau runtime), un seul conteneur, aucun jeton Kubernetes ni GitHub.
# Le runner (namespace factory-review-control) a déjà récupéré le dépôt au SHA exact avec un jeton
# en lecture qui ne quitte pas son pod, et déposé dans une ConfigMap du namespace factory-review :
#   pr.diff (base...head), task.md (enveloppe signée et consigne), trusted-AGENTS.md et
#   trusted-CLAUDE.md lus au commit de base (jamais ceux de la PR).
# Le Job monte cette ConfigMap en lecture seule ; sa seule sortie réseau est Agentgateway
# (CiliumNetworkPolicy du namespace). Le runner vérifie la signature de l'enveloppe avant l'appel ;
# ici, seule la concordance enveloppe / PR / têtes est contrôlée.
#
# Usage :
#   bash scripts/optio/review-job-render.sh --release FILE --repo owner/nom --pr N --head SHA --base SHA
#        --envelope LINE --bundle-sha256 HEX
#   --base           merge-base de la PR : l'enveloppe signe base = merge-base, et le Job la reçoit dans
#                    FACTORY_REVIEW_MERGE_BASE (le pod n'a pas git) ; une seule valeur, signée.
#   --bundle-sha256  empreinte du paquet (scripts/optio/review-bundle-render.sh) : la ConfigMap immuable
#                    review-bundle-<16 premiers caractères> est la seule montée. Namespace figé : factory-review.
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

release="" repo="" pr="" head="" base="" envelope="" bundle_sha=""
readonly NAMESPACE=factory-review
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release|--repo|--pr|--head|--base|--envelope|--bundle-sha256)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --release) release=$2 ;; --repo) repo=$2 ;; --pr) pr=$2 ;; --head) head=$2 ;; --base) base=$2 ;;
        --envelope) envelope=$2 ;; --bundle-sha256) bundle_sha=$2 ;;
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
[[ "$bundle_sha" =~ ^[0-9a-f]{64}$ ]] || die "--bundle-sha256 must be a sha256 (64 hex)"
bundle="review-bundle-${bundle_sha:0:16}"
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

# Nom déterministe (verrou de déduplication) : un seul Job possible par (dépôt, PR, tête). Un second lancement,
# manuel ou du CronJob, reçoit 409 AlreadyExists du serveur, même en concurrence. Le nonce n'y entre plus.
if command -v sha256sum >/dev/null 2>&1; then repo_hash=$(printf '%s' "$repo" | sha256sum | cut -c1-8)
else repo_hash=$(printf '%s' "$repo" | shasum -a 256 | cut -c1-8); fi
name="review-${pr}-${head:0:12}-${repo_hash}"
jq -n --arg name "$name" --arg ns "$NAMESPACE" --arg image "$image" --arg repo "$repo" --arg bsha "$bundle_sha" \
  --arg pr "$pr" --arg head "$head" --arg base "$base" --arg model "$model" --arg nonce "$nonce" \
  --arg bundle "$bundle" --arg gw "$GATEWAY_URL" --arg llm "$LLM_SECRET" --arg llmkey "$LLM_KEY" \
  --argjson cmd "$REVIEW_COMMAND" --argjson uid "$UID_GID" '
  {apiVersion: "batch/v1", kind: "Job",
   metadata: {name: $name, namespace: $ns,
     labels: {"app.kubernetes.io/name": "factory-review-job", "app.kubernetes.io/part-of": "factory-review",
              "factory.review/pr": $pr, "factory.review/head": $head},
     annotations: {"factory.review/repo": $repo, "factory.review/base": $base, "factory.review/nonce": $nonce,
                   "factory.review/bundle-sha256": $bsha, "factory.review/merge-base": $base}},
   spec: {backoffLimit: 0, activeDeadlineSeconds: 1200, ttlSecondsAfterFinished: 86400,
     template: {
       metadata: {labels: {"app.kubernetes.io/name": "factory-review-job", "app.kubernetes.io/part-of": "factory-review",
                           "factory.review/pr": $pr, "factory.review/head": $head}},
       spec: {restartPolicy: "Never", serviceAccountName: "review-job", automountServiceAccountToken: false,
         imagePullSecrets: [{name: "factory-review-ghcr-pull"}],
         enableServiceLinks: false, hostNetwork: false, hostPID: false, hostIPC: false,
         # ndots:1 : le nom de la passerelle est résolu tel quel, sans essais par domaines de recherche que
         # la règle DNS exacte de la CiliumNetworkPolicy refuserait.
         dnsConfig: {options: [{name: "ndots", value: "1"}]},
         securityContext: {runAsNonRoot: true, runAsUser: $uid, runAsGroup: $uid, fsGroup: $uid,
                           fsGroupChangePolicy: "OnRootMismatch", seccompProfile: {type: "RuntimeDefault"}},
         volumes: [
           {name: "work", configMap: {name: $bundle, defaultMode: 292, optional: false}},
           {name: "tmp", emptyDir: {sizeLimit: "512Mi"}}],
         containers: [{name: "review", image: $image, command: $cmd, workingDir: "/work",
           env: [{name: "FACTORY_AGENT_NAME", value: "pr-reviewer"}, {name: "FACTORY_TASK_ID", value: $name},
                 {name: "FACTORY_MODEL_CAPABILITY", value: $model}, {name: "FACTORY_SHELL_POLICY", value: "forbidden"},
                 {name: "FACTORY_PROMPT_FILE", value: "/work/task.md"}, {name: "FACTORY_REVIEW_DIFF", value: "/work/pr.diff"},
                 {name: "FACTORY_TRUSTED_DIR", value: "/work"}, {name: "AGENT_WORK_DIR", value: "/work"},
                 {name: "FACTORY_BUNDLE_SHA256", value: $bsha}, {name: "FACTORY_REVIEW_MERGE_BASE", value: $base},
                 {name: "AGENT_OUT_DIR", value: "/tmp/agent-out"}, {name: "AGENTGATEWAY_URL", value: $gw},
                 {name: "HOME", value: "/tmp"},
                 {name: "AGENTGATEWAY_API_KEY", valueFrom: {secretKeyRef: {name: $llm, key: $llmkey}}}],
           securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, runAsNonRoot: true,
                             capabilities: {drop: ["ALL"]}, seccompProfile: {type: "RuntimeDefault"}},
           resources: {requests: {cpu: "100m", memory: "512Mi"}, limits: {cpu: "1", memory: "2Gi"}},
           volumeMounts: [{name: "work", mountPath: "/work", readOnly: true}, {name: "tmp", mountPath: "/tmp"}]}]}}}}'
