#!/usr/bin/env bash
# PLT-1088 : la copie de l'essai Postmill est supprimée par son seul Job de nettoyage, et ne revient
# pas. Contrôle statique des droits et de la forme Argo, puis le script du Job joué avec un faux
# kubectl et une horloge simulée. Aucun accès cluster.
set -euo pipefail
for cmd in kustomize yq jq; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required" >&2; exit 2; }; done

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
platform="$repo_root/k8s/applications/platform"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
fail() { echo "POSTMILL_RESTORE_CLEANUP=FAIL $*" >&2; exit 1; }

kustomize build "$platform/postmill-restore-drill" >"$work/drill.yaml"
kustomize build "$platform/postmill-restore-check" >"$work/check.yaml"

# --- Argo : le Cluster est un hook (hors comparaison), le reste n'en est pas un ; l'application des
# Jobs n'a ni vague, ni hook, ni TTL, donc Argo n'attend ni ne rejoue rien.
[ "$(yq -r 'select(.kind == "Cluster") | .metadata.annotations."argocd.argoproj.io/hook"' "$work/drill.yaml")" = Sync ] ||
  fail "reason=cluster_not_a_hook"
[ "$(yq -r 'select(.kind == "Job") | .metadata.name' "$work/drill.yaml")" = "" ] || fail "reason=job_in_drill_app"
if grep -Eq 'argocd\.argoproj\.io/(sync-wave|hook)|ttlSecondsAfterFinished' "$work/check.yaml"; then
  fail "reason=check_app_waited_or_erased"
fi

# --- droits : exactement ces objets nommés, et un seul verbe d'écriture sur un seul Cluster.
rules="$(yq -o=json -I=0 'select(.kind == "Role") | .rules' "$work/check.yaml" |
  jq -r '.[] | [(.apiGroups | join(",")), (.resources | join(",")), (.resourceNames | join(",")), (.verbs | join(","))] | join(" ")')"
[ "$rules" = 'postgresql.cnpg.io clusters postmill-restore get,delete
batch jobs postmill-restore-verify get
 persistentvolumeclaims postmill-restore-1 get' ] || fail "reason=role_rules"
[ "$(yq -r 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding") | .kind' "$work/check.yaml")" = "" ] ||
  fail "reason=cluster_wide_rights"

# --- le seuil de suppression dépasse la durée maximale d'une synchronisation Argo.
yq -r 'select(.kind == "Job" and .metadata.name == "postmill-restore-cleanup") | .spec.template.spec.containers[0].args[0]' \
  "$work/check.yaml" >"$work/cleanup.sh"
sync_timeout="$(sed -n 's/.*controller\.sync\.timeout\.seconds: "\([0-9]*\)".*/\1/p' \
  "$repo_root/k8s/infrastructure/controllers/argocd/values.yaml")"
# shellcheck disable=SC2016 # motif littéral du script rendu
min_age="$(sed -n 's/^ *\[ "\$age" -ge \([0-9]*\) \] || continue$/\1/p' "$work/cleanup.sh")"
[ -n "$sync_timeout" ] && [ -n "$min_age" ] && [ "$min_age" -gt "$sync_timeout" ] ||
  fail "reason=delete_during_sync min_age=$min_age sync_timeout=$sync_timeout"

# --- comportement
mkdir "$work/bin"
cat >"$work/bin/date" <<'FAKE'
#!/usr/bin/env bash
cat "$STATE/clock"
FAKE
cat >"$work/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
echo $(( $(cat "$STATE/clock") + $1 )) >"$STATE/clock"
FAKE
cat >"$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
now=$(cat "$STATE/clock")
args="$*"
object() { jq -cn --argjson t "$1" --arg c "${2:-}" \
  '{metadata: {creationTimestamp: ($t | todateiso8601)}, status: {conditions: (if $c == "" then [] else [{type: $c, status: "True"}] end)}}'; }
case "$args" in
  *" get jobs.batch postmill-restore-verify "*)
    condition=''
    [ "$now" -lt "${VERIFY_END:-999999}" ] || condition=${VERIFY_RESULT:-Complete}
    object 0 "$condition" ;;
  *" get clusters.postgresql.cnpg.io postmill-restore "*)
    if [ "$now" -ge "${CLUSTER_FROM:-60}" ] && [ ! -e "$STATE/deleted" ]; then object "${CLUSTER_FROM:-60}"; fi ;;
  *" get persistentvolumeclaims postmill-restore-1 "*)
    if [ -n "${PVC_STUCK:-}" ]; then echo persistentvolumeclaim/postmill-restore-1
    elif [ "$now" -ge "${CLUSTER_FROM:-60}" ] && [ ! -e "$STATE/deleted" ]; then echo persistentvolumeclaim/postmill-restore-1; fi ;;
  *" delete clusters.postgresql.cnpg.io postmill-restore "*)
    [ -z "${DELETE_DENIED:-}" ] || exit 1
    echo "$now" >"$STATE/deleted" ;;
  *) echo "unexpected: $args" >>"$STATE/unexpected"; exit 1 ;;
esac
FAKE
chmod +x "$work/bin/"*

# $1 nom ; $2 code attendu ; $3 instant de suppression attendu (vide : aucune) ; le reste : réglages.
scenario() {
  local name=$1 want=$2 deleted=$3 rc=0 got=''
  shift 3
  mkdir "$work/$name"
  echo 0 >"$work/$name/clock"
  env "$@" STATE="$work/$name" PATH="$work/bin:$PATH" bash -c "$(cat "$work/cleanup.sh")" >"$work/$name/out" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || fail "reason=${name}_exit rc=$rc $(tail -2 "$work/$name/out")"
  [ ! -e "$work/$name/deleted" ] || got=$(cat "$work/$name/deleted")
  [ "$got" = "$deleted" ] || fail "reason=${name}_delete_time got=$got want=$deleted"
  [ ! -e "$work/$name/unexpected" ] || fail "reason=${name}_unexpected_call $(cat "$work/$name/unexpected")"
}
scenario pass 0 2160 VERIFY_END=600
scenario echec 0 2160 VERIFY_END=600 VERIFY_RESULT=Failed
scenario controle-sans-fin 0 4560
scenario jamais-posee 0 '' CLUSTER_FROM=999999 VERIFY_END=3000 VERIFY_RESULT=Failed
scenario pvc-reste 1 2160 VERIFY_END=600 PVC_STUCK=1
scenario refus 1 '' VERIFY_END=600 DELETE_DENIED=1
grep -qx 'CLEANUP=PASS cluster=absent pvc=absent' "$work/pass/out" || fail "reason=pass_output"

echo "POSTMILL_RESTORE_CLEANUP=PASS"
