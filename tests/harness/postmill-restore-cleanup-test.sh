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
cleanup_script() { # $1 rendu ; script du Job de nettoyage, quel que soit son rang de relance
  yq -r 'select(.kind == "Job" and (.metadata.name | test("^postmill-restore-cleanup"))) | .spec.template.spec.containers[0].args[0]' "$1"
}
cleanup_script "$work/check.yaml" >"$work/cleanup.sh"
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
if [ -n "${KILL_AFTER_DELETE:-}" ] && [ -e "$STATE/deleted" ] && [ ! -e "$STATE/killed" ]; then
  : >"$STATE/killed"
  kill "$PPID"
fi
FAKE
cat >"$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
now=$(cat "$STATE/clock")
args="$*"
object() { jq -cn --argjson t "$1" --arg c "${2:-}" \
  '{metadata: {creationTimestamp: ($t | todateiso8601)}, status: {conditions: (if $c == "" then [] else [{type: $c, status: "True"}] end)}}'; }
# Instant de création du Cluster présent ; vide : absent. CLUSTER_AGAIN : recréé après suppression.
born() {
  if [ "$now" -ge "${CLUSTER_FROM:-60}" ] && [ "$now" -lt "${CLUSTER_UNTIL:-999999}" ] && [ ! -e "$STATE/deleted" ]; then
    echo "${CLUSTER_FROM:-60}"
  elif [ -n "${CLUSTER_AGAIN:-}" ] && [ "$now" -ge "$CLUSTER_AGAIN" ] && [ ! -e "$STATE/deleted2" ]; then
    echo "$CLUSTER_AGAIN"
  fi
}
case "$args" in
  *" get jobs.batch postmill-restore-verify "*)
    [ -z "${VERIFY_ABSENT:-}" ] || exit 0
    condition=''
    [ "$now" -lt "${VERIFY_END:-999999}" ] || condition=${VERIFY_RESULT:-Complete}
    object 0 "$condition" ;;
  *" get clusters.postgresql.cnpg.io postmill-restore "*)
    born=$(born); [ -z "$born" ] || object "$born" ;;
  *" get persistentvolumeclaims postmill-restore-1 "*)
    if [ -n "${PVC_STUCK:-}" ] || [ "$now" -lt "${PVC_UNTIL:-0}" ] || [ -n "$(born)" ]; then
      echo persistentvolumeclaim/postmill-restore-1
    fi ;;
  *" delete clusters.postgresql.cnpg.io postmill-restore "*)
    [ -z "${DELETE_DENIED:-}" ] || exit 1
    if [ -e "$STATE/deleted" ]; then echo "$now" >"$STATE/deleted2"; else echo "$now" >"$STATE/deleted"; fi ;;
  *) echo "unexpected: $args" >>"$STATE/unexpected"; exit 1 ;;
esac
FAKE
chmod +x "$work/bin/"*

# Entrée et sortie du nettoyage refusées par défaut ; limite mémoire du plugin de restauration.
[ "$(yq -o=json -I=0 'select(.kind == "CiliumNetworkPolicy") | .spec.enableDefaultDeny' "$work/check.yaml")" = '{"egress":true,"ingress":true}' ] ||
  fail "reason=cleanup_default_deny"
[ "$(yq -r 'select(.kind == "ObjectStore") | .spec.instanceSidecarConfiguration.resources.limits.memory' "$work/drill.yaml")" = 512Mi ] ||
  fail "reason=restore_sidecar_unbounded"
[ "$(yq -r 'select(.kind == "Job" and (.metadata.name | test("^postmill-restore-cleanup"))) | .spec.template.spec.restartPolicy' "$work/check.yaml")" = OnFailure ] ||
  fail "reason=retry_forgets_deletion"

# $1 nom ; $2 code attendu ; $3 instant de suppression attendu (vide : aucune) ; le reste : réglages.
# Un même nom rejoué = reprise du conteneur : même état, même HOME.
scenario() {
  local name=$1 want=$2 deleted=$3 rc=0 got=''
  shift 3
  mkdir -p "$work/$name/home"
  [ -e "$work/$name/clock" ] || echo 0 >"$work/$name/clock"
  env "$@" STATE="$work/$name" HOME="$work/$name/home" PATH="$work/bin:$PATH" \
    bash -c "$(cat "${SCRIPT:-$work/cleanup.sh}")" >"$work/$name/out" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || fail "reason=${name}_exit rc=$rc $(tail -2 "$work/$name/out")"
  [ ! -e "$work/$name/deleted" ] || got=$(cat "$work/$name/deleted")
  [ "$got" = "$deleted" ] || fail "reason=${name}_delete_time got=$got want=$deleted"
  [ ! -e "$work/$name/unexpected" ] || fail "reason=${name}_unexpected_call $(cat "$work/$name/unexpected")"
}
reason() { grep -qx "CLEANUP=FAIL reason=$2" "$work/$1/out" || fail "reason=$1_reason"; }
scenario pass 0 2160 VERIFY_END=600
grep -qx 'CLEANUP=PASS cluster=absent pvc=absent' "$work/pass/out" || fail "reason=pass_output"
scenario echec 0 2160 VERIFY_END=600 VERIFY_RESULT=Failed
scenario controle-sans-fin 0 4560
scenario controle-absent 0 4560 VERIFY_ABSENT=1
scenario jamais-vue 1 '' CLUSTER_FROM=999999 VERIFY_END=3000 VERIFY_RESULT=Failed
reason jamais-vue cluster_not_deleted_by_this_job
scenario pvc-reste 1 2160 VERIFY_END=600 PVC_STUCK=1
reason pvc-reste pvc_still_present
scenario refus 1 '' VERIFY_END=600 DELETE_DENIED=1
reason refus delete_not_effective
# Conteneur tué après la suppression, puis repris : pas de faux échec, même contrôle en échec.
scenario reprise 143 2160 VERIFY_END=600 VERIFY_RESULT=Failed KILL_AFTER_DELETE=1
scenario reprise 0 2160 VERIFY_END=600 VERIFY_RESULT=Failed
# Pod neuf sur une copie déjà partie : le contrôle Complete suffit, un contrôle en échec ne prouve rien.
ends_at() { [ "$(cat "$work/$1/clock")" = "$2" ] || fail "reason=$1_end_time got=$(cat "$work/$1/clock") want=$2"; }
scenario pod-neuf 0 '' CLUSTER_FROM=999999 VERIFY_END=0
ends_at pod-neuf 2115
# Relance avant le hook : contrôle déjà Complete, copie pas encore là. Attendre, puis la supprimer.
scenario relance-avant-hook 0 3900 CLUSTER_FROM=1800 VERIFY_END=0
# Une apparition remet l'absence continue à zéro (partie à 1605, donc pas de PASS avant 3705).
scenario reapparition 0 '' CLUSTER_FROM=1500 CLUSTER_UNTIL=1605 VERIFY_END=0
ends_at reapparition 3705
# Recréée après la suppression, pendant l'attente du PVC : supprimée de nouveau.
scenario recreee 0 2160 VERIFY_END=600 PVC_UNTIL=2400 CLUSTER_AGAIN=2250
[ "$(cat "$work/recreee/deleted2" 2>/dev/null)" = 4350 ] || fail "reason=recreated_copy_not_deleted"
scenario pod-neuf-echec 1 '' CLUSTER_FROM=999999 VERIFY_END=0 VERIFY_RESULT=Failed

# --- relance par Git seul, telle que le runbook la décrit : le Job change de nom, rien d'autre.
cp -R "$platform/postmill-restore-check" "$work/relance"
for rank in 2 3; do
  sed "s/^  name: postmill-restore-cleanup\(-[0-9]*\)\{0,1\}$/  name: postmill-restore-cleanup-$rank/" \
    "$platform/postmill-restore-check/cleanup-job.yaml" >"$work/relance/cleanup-job.yaml"
  kustomize build "$work/relance" >"$work/relance.yaml"
  [ "$(yq -r 'select(.kind == "Job") | .metadata.name' "$work/relance.yaml" | grep -v -e '^---$' | sort | tr '\n' ' ')" = \
    "postmill-restore-cleanup-$rank postmill-restore-verify " ] || fail "reason=rerun_job_names rank=$rank"
  [ "$(yq -r 'select(.kind == "Job" and (.metadata.name | test("^postmill-restore-cleanup"))) | .spec.template.metadata.labels."app.kubernetes.io/name"' \
    "$work/relance.yaml")" = postmill-restore-cleanup ] || fail "reason=rerun_loses_network_policy rank=$rank"
done
cleanup_script "$work/relance.yaml" >"$work/relance.sh"
# Copie recréée après un premier nettoyage (présente au départ de la relance), contrôle déjà fini.
mkdir -p "$work/relance-recopie"
echo 3000 >"$work/relance-recopie/clock"
SCRIPT="$work/relance.sh" scenario relance-recopie 0 5100 CLUSTER_FROM=3000 VERIFY_END=0

echo "POSTMILL_RESTORE_CLEANUP=PASS"
