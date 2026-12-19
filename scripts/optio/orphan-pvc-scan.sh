#!/usr/bin/env bash
# PLT-942 : garde « travail non poussé » d'un volume Optio orphelin, en lecture seule.
#
# Usage : orphan-pvc-scan.sh <statefulset>   (ex. optio-repo-1c26f288001d1a0a32605b62)
# Monte `workspace-<sts>-0` en lecture seule dans un pod temporaire (sans PVC créé, sans écriture,
# sans jeton de compte de service), lit chaque worktree de /workspace/tasks et le dépôt principal,
# puis supprime son pod. Dernière ligne : `SCAN=CLEAN` ou `SCAN=BLOCKED reason=<raison>`.
#
# Bloque (échec fermé) si un worktree a des fichiers modifiés ou non suivis (hors `.optio-run-token`,
# jeton d'exécution jamais lu), si un commit n'est atteint par aucune référence distante, ou si le
# volume est illisible. Les références distantes sont celles du volume : un dépôt non rafraîchi bloque
# plutôt que de laisser passer.
# Variables : OPTIO_NS (optio), KUBECTL (kubectl), SCAN_IMAGE (image des pods d'agents), SCAN_TIMEOUT (180s).
set -euo pipefail

sts="${1:?usage: $0 <statefulset>}"
[[ "$sts" =~ ^optio-repo-[0-9a-f]{24}$ ]] || { echo "SCAN=BLOCKED reason=bad_name"; exit 0; }
ns="${OPTIO_NS:-optio}"
kubectl_bin="${KUBECTL:-kubectl}"
image="${SCAN_IMAGE:-ghcr.io/jonwiggins/optio-agent-node:0.26.12}"
timeout="${SCAN_TIMEOUT:-180s}"
pod="orphan-scan-${sts#optio-repo-}"
pod="${pod:0:40}"

k() { "$kubectl_bin" "$@"; }
cleanup() { k delete pod "$pod" -n "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT

k apply -f - >/dev/null <<EOF || { echo "SCAN=BLOCKED reason=pod_not_created"; exit 0; }
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $ns
  labels: {app: orphan-pvc-scan}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1001, runAsGroup: 1001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: scan
      image: $image
      command: ["sleep", "600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {cpu: "1", memory: 512Mi}}
      volumeMounts: [{name: ws, mountPath: /ws, readOnly: true}]
  volumes:
    - name: ws
      persistentVolumeClaim: {claimName: workspace-$sts-0, readOnly: true}
EOF

k wait --for=condition=Ready "pod/$pod" -n "$ns" --timeout="$timeout" >/dev/null 2>&1 || { echo "SCAN=BLOCKED reason=pod_not_ready"; exit 0; }

# Script exécuté dans le pod : le chemin /workspace des fichiers `.git` est réécrit vers /ws.
read -r -d '' remote_script <<'EOS' || true
export GIT_OPTIONAL_LOCKS=0
bad=""
main=/ws/repo/.git
if [ -d "$main" ]; then
  n=$(git --git-dir="$main" -c safe.directory='*' log --branches --not --remotes --format=%H 2>/dev/null | wc -l)
  [ "$n" -eq 0 ] || bad="$bad main_unpushed=$n"
fi
for t in /ws/tasks/*; do
  [ -e "$t/.git" ] || continue
  gd=$(sed -n 's#^gitdir: /workspace/#/ws/#p' "$t/.git")
  [ -n "$gd" ] || { bad="$bad unreadable=$(basename "$t")"; continue; }
  g="git --git-dir=$gd --work-tree=$t -c safe.directory=*"
  d=$($g status --porcelain 2>/dev/null | grep -v '^?? \.optio-run-token$' | wc -l)
  u=$($g log HEAD --not --remotes --format=%H 2>/dev/null | wc -l)
  [ "$d" -eq 0 ] || bad="$bad dirty=$(basename "$t")"
  [ "$u" -eq 0 ] || bad="$bad unpushed=$(basename "$t")"
done
if [ -n "$bad" ]; then echo "SCAN=BLOCKED reason=${bad# }"; else echo "SCAN=CLEAN"; fi
EOS

out="$(k exec -n "$ns" "$pod" -- sh -c "$remote_script" 2>/dev/null | tail -n 1 || true)"
case "$out" in
  SCAN=CLEAN | SCAN=BLOCKED*) echo "$out" ;;
  *) echo "SCAN=BLOCKED reason=scan_failed" ;;
esac
