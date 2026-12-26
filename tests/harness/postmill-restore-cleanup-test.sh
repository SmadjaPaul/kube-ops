#!/usr/bin/env bash
# PLT-1088 : la copie de l'essai Postmill est supprimée par le seul CronJob de nettoyage, même arrivée
# tard ou recréée. Contrôle statique des droits et de la forme Argo, puis le script rendu joué une fois
# par exécution planifiée avec un faux kubectl et une horloge simulée. Aucun accès cluster.
set -euo pipefail
for cmd in kustomize yq jq; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required" >&2; exit 2; }; done

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
platform="$repo_root/k8s/applications/platform"
work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
fail() { echo "POSTMILL_RESTORE_CLEANUP=FAIL $*" >&2; exit 1; }

kustomize build "$platform/postmill-restore-drill" >"$work/drill.yaml"
kustomize build "$platform/postmill-restore-check" >"$work/check.yaml"

# --- Argo : l'application du contrôle et du nettoyage n'a ni vague, ni hook, ni TTL, donc Argo n'attend ni ne
# rejoue rien. La forme qui crée une seule copie : postmill-restore-single-copy-test.sh.
if grep -Eq 'argocd\.argoproj\.io/(sync-wave|hook)|ttlSecondsAfterFinished' "$work/check.yaml"; then
  fail "reason=check_app_waited_or_erased"
fi

# --- droits : exactement ces objets nommés, et un seul verbe d'écriture sur un seul Cluster.
rules="$(yq -o=json -I=0 'select(.kind == "Role") | .rules' "$work/check.yaml" |
  jq -r '.[] | [(.apiGroups | join(",")), (.resources | join(",")), (.resourceNames | join(",")), (.verbs | join(","))] | join(" ")')"
[ "$rules" = 'postgresql.cnpg.io clusters postmill-restore get,delete
batch jobs postmill-restore-verify-3 get
 persistentvolumeclaims postmill-restore-1 get' ] || fail "reason=role_rules"
[ "$(yq -r 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding") | .kind' "$work/check.yaml")" = "" ] ||
  fail "reason=cluster_wide_rights"

# --- forme : un seul CronJob, sans arrêt possible de la planification.
cron() { yq -r "select(.kind == \"CronJob\") | $1" "$work/check.yaml"; }
[ "$(cron .metadata.name)" = postmill-restore-cleanup ] || fail "reason=cleanup_not_a_cronjob"
[ "$(yq -r 'select(.kind == "Job") | .metadata.name' "$work/check.yaml")" = postmill-restore-verify-3 ] ||
  fail "reason=second_cleanup_mechanism"
shape="$(yq -o=json -I=0 'select(.kind == "CronJob") | .spec' "$work/check.yaml" |
  jq -r '[.schedule, .concurrencyPolicy, .suspend // false, .startingDeadlineSeconds // "none", .jobTemplate.spec.activeDeadlineSeconds, .jobTemplate.spec.backoffLimit, .jobTemplate.spec.template.spec.restartPolicy] | map(tostring) | join(" ")')"
[ "$shape" = '*/10 * * * * Forbid false none 300 0 Never' ] || fail "reason=cronjob_shape $shape"
[ "$(cron '.spec.jobTemplate.spec.template.metadata.labels."app.kubernetes.io/name"')" = postmill-restore-cleanup ] ||
  fail "reason=cleanup_loses_network_policy"
cron '.spec.jobTemplate.spec.template.spec.containers[0].args[0]' >"$work/cleanup.sh"

# --- le seuil de suppression dépasse la durée maximale d'une synchronisation Argo.
sync_timeout="$(sed -n 's/.*controller\.sync\.timeout\.seconds: "\([0-9]*\)".*/\1/p' \
  "$repo_root/k8s/infrastructure/controllers/argocd/values.yaml")"
# shellcheck disable=SC2016 # motif littéral du script rendu
min_age="$(sed -n 's/^ *\[ "\$age" -ge \([0-9]*\) \] || stop cluster_too_young$/\1/p' "$work/cleanup.sh")"
[ -n "$sync_timeout" ] && [ -n "$min_age" ] && [ "$min_age" -gt "$sync_timeout" ] ||
  fail "reason=delete_during_sync min_age=$min_age sync_timeout=$sync_timeout"

# Entrée et sortie du contrôle et du nettoyage refusées par défaut ; limite mémoire du plugin.
[ "$(yq -o=json -I=0 'select(.kind == "CiliumNetworkPolicy") | .spec.enableDefaultDeny' "$work/check.yaml" | grep -v -e '^---$' | sort -u)" = '{"egress":true,"ingress":true}' ] ||
  fail "reason=cleanup_default_deny"

# --- réseau : les politiques Cilium s'additionnent. Sortie effective de chaque pod, par ses labels.
cat "$work/drill.yaml" <(echo ---) "$work/check.yaml" |
  yq -o=json -I=0 'select(.kind == "CiliumNetworkPolicy")' | jq -s . >"$work/policies.json"
egress_of() { # $1 labels du pod (JSON)
  jq -cS --argjson l "$1" 'def selected: . as $s
      | ([($s.matchLabels // {}) | to_entries[] | $l[.key] == .value] | all)
      and ([($s.matchExpressions // [])[] | . as $e | ($e.values | index($l[$e.key] // "")) as $i
            | if $e.operator == "In" then $i != null elif $e.operator == "NotIn" then $i == null else error("operator") end] | all);
    [.[] | select(.spec.endpointSelector | selected) | .spec.egress[]?]' "$work/policies.json"
}
verify_labels="$(yq -o=json -I=0 'select(.kind == "Job") | .spec.template.metadata.labels // {}' "$work/check.yaml")"
verify_egress="$(egress_of "$verify_labels")"
[ "$verify_egress" = "$(jq -cS . <<'JSON'
[{"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":"postmill-restore-drill","cnpg.io/cluster":"postmill-restore"}}],
  "toPorts":[{"ports":[{"port":"5432","protocol":"TCP"}]}]},
 {"toEndpoints":[{"matchLabels":{"k8s:io.kubernetes.pod.namespace":"kube-system","k8s:k8s-app":"kube-dns"}}],
  "toPorts":[{"ports":[{"port":"53","protocol":"TCP"},{"port":"53","protocol":"UDP"}]}]}]
JSON
)" ] || fail "reason=verify_egress_too_wide $verify_egress"
r2_of() { egress_of "$1" | jq '[.[] | select(has("toFQDNs"))] | length'; }
[ "$(r2_of '{"cnpg.io/cluster":"postmill-restore"}')" = 1 ] || fail "reason=copy_without_r2"
[ "$(r2_of '{}')" = 0 ] || fail "reason=unknown_pod_reaches_r2"
[ "$(r2_of '{"app.kubernetes.io/name":"postmill-restore-cleanup"}')" = 0 ] || fail "reason=cleanup_reaches_r2"
[ "$(egress_of '{"app.kubernetes.io/name":"postmill-restore-create"}')" = '[{"toEntities":["kube-apiserver"]}]' ] ||
  fail "reason=create_egress_too_wide"

[ "$(yq -r 'select(.kind == "ObjectStore") | .spec.instanceSidecarConfiguration.resources.limits.memory' "$work/drill.yaml")" = 512Mi ] ||
  fail "reason=restore_sidecar_unbounded"

# --- comportement : une exécution toutes les 600 s simulées, sans état entre elles hors le cluster.
mkdir "$work/bin"
cat >"$work/bin/date" <<'FAKE'
#!/usr/bin/env bash
echo "$NOW"
FAKE
cat >"$work/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
args="$*"
# Comme le vrai kubectl sans kubeconfig : une option de connexion écarte l'accès du pod, et l'appel
# part vers localhost:8080 (kubernetes/kubernetes#93474).
case " $args " in
  *" --request-timeout"* | *" --server"* | *" --token"* | *" --as"*)
    echo 'The connection to the server localhost:8080 was refused' >&2
    exit 1 ;;
esac
if [ "$NOW" -ge "${API_DOWN_FROM:-999999}" ] && [ "$NOW" -lt "${API_DOWN_UNTIL:-0}" ]; then exit 1; fi
# Une copie née à l'instant $1 existe tant qu'aucune suppression n'est postérieure.
alive() { [ -n "$1" ] && [ "$NOW" -ge "$1" ] && ! awk -v b="$1" '$1 >= b { found = 1 } END { exit !found }' "$STATE/deletes"; }
born=''
if alive "${CLUSTER_AGAIN:-}"; then born=$CLUSTER_AGAIN; elif alive "${CLUSTER_FROM:-60}"; then born=${CLUSTER_FROM:-60}; fi
case "$args" in
  *" get jobs.batch postmill-restore-verify-3 "*)
    [ -z "${VERIFY_ABSENT:-}" ] || exit 0
    condition=''
    [ "$NOW" -lt "${VERIFY_END:-999999}" ] || condition=${VERIFY_RESULT:-Complete}
    jq -cn --arg c "$condition" '{status: {conditions: (if $c == "" then [] else [{type: $c, status: "True"}] end)}}' ;;
  *" get clusters.postgresql.cnpg.io postmill-restore "*)
    [ -z "$born" ] || jq -cn --argjson t "$born" '{metadata: {creationTimestamp: ($t | todateiso8601)}}' ;;
  *" get persistentvolumeclaims postmill-restore-1 "*)
    if [ -n "${PVC_STUCK:-}" ] || [ -n "$born" ]; then echo persistentvolumeclaim/postmill-restore-1; fi ;;
  *" delete clusters.postgresql.cnpg.io postmill-restore "*)
    [ -z "${DELETE_DENIED:-}" ] || exit 1
    echo "$NOW" >>"$STATE/deletes" ;;
  *) echo "unexpected: $args" >>"$STATE/unexpected"; exit 1 ;;
esac
FAKE
chmod +x "$work/bin/"*

# $1 nom ; $2 dernier instant ; le reste : réglages du monde. Écrit deletes, passes (copie absente, contrôle
# réussi), failed (copie absente, contrôle en échec) et reasons. Une exécution réussit si et seulement si
# elle écrit CLEANUP=PASS.
run_ticks() {
  local name=$1 end=$2 now rc out
  shift 2
  mkdir "$work/$name"
  : >"$work/$name/deletes"
  : >"$work/$name/passes"
  : >"$work/$name/failed"
  : >"$work/$name/reasons"
  for ((now = 0; now <= end; now += 600)); do
    rc=0
    rm -f "$work/$name/termination"
    out=$(env "$@" NOW="$now" STATE="$work/$name" TERMINATION_LOG="$work/$name/termination" PATH="$work/bin:$PATH" bash -c "$(cat "$work/cleanup.sh")" 2>&1) || rc=$?
    case "$rc ${out##*$'\n'}" in
      '0 CLEANUP=PASS copy=absent control=passed') echo "$now" >>"$work/$name/passes" ;;
      '0 CLEANUP=PASS copy=absent control=failed') echo "$now" >>"$work/$name/failed" ;;
      '1 CLEANUP=NOT_PASS reason='*) echo "$now ${out##*reason=}" >>"$work/$name/reasons" ;;
      *) fail "reason=${name}_output now=$now rc=$rc $out" ;;
    esac
    # Le message de fin du conteneur porte le même verdict, et rien d'autre.
    [ "$(cat "$work/$name/termination" 2>/dev/null)" = "${out##*$'\n'}" ] ||
      fail "reason=${name}_termination_message now=$now"
  done
  [ ! -e "$work/$name/unexpected" ] || fail "reason=${name}_unexpected_call $(cat "$work/$name/unexpected")"
}
list() { tr '\n' ' ' <"$work/$1/$2"; }
deleted() { [ "$(list "$1" deletes)" = "$2" ] || fail "reason=$1_deletes got=$(list "$1" deletes)want=$2"; }
first_pass() { [ "$(head -1 "$work/$1/passes")" = "$2" ] || fail "reason=$1_first_pass got=$(head -1 "$work/$1/passes") want=$2"; }
never_pass() { [ ! -s "$work/$1/passes" ] || fail "reason=$1_passed at=$(list "$1" passes)"; }
said() { grep -qx "$2 $3" "$work/$1/reasons" || fail "reason=$1_missing_$3_at_$2"; }

run_ticks normal 4800 CLUSTER_FROM=60 VERIFY_END=600
deleted normal '2400 '
first_pass normal 3000
said normal 1800 cluster_too_young
# Contrôle en échec : la copie est supprimée, l'exécution conclut « absente » sans dire « réussi ».
run_ticks echec 4800 VERIFY_END=600 VERIFY_RESULT=Failed
deleted echec '2400 '
never_pass echec
[ "$(head -1 "$work/echec/failed")" = 3000 ] || fail "reason=echec_not_concluded"
[ ! -s "$work/normal/failed" ] || fail "reason=normal_control_failed"
# Copie arrivée après 3 h.
run_ticks tardive 18000 CLUSTER_FROM=10860 VERIFY_END=3600 VERIFY_RESULT=Failed
deleted tardive '13200 '
# Copie recréée après une première suppression et un premier PASS.
run_ticks recreee 15000 VERIFY_END=600 CLUSTER_AGAIN=9060
deleted recreee '2400 11400 '
first_pass recreee 3000
said recreee 9600 cluster_too_young
grep -qx 12000 "$work/recreee/passes" || fail "reason=recreee_no_pass_after_second_delete"
run_ticks controle-sans-fin 6000
deleted controle-sans-fin '4800 '
never_pass controle-sans-fin
said controle-sans-fin 4200 verify_running
said controle-sans-fin 6000 control_not_finished
[ ! -s "$work/controle-sans-fin/failed" ] || fail "reason=controle_sans_fin_concluded"
run_ticks controle-absent 6000 VERIFY_ABSENT=1
deleted controle-absent '4800 '
never_pass controle-absent
[ ! -s "$work/controle-absent/failed" ] || fail "reason=controle_absent_concluded"
run_ticks api 18000 VERIFY_END=600 API_DOWN_FROM=1200 API_DOWN_UNTIL=14000
deleted api '14400 '
first_pass api 15000
said api 6000 cluster_unreadable
run_ticks pvc-reste 6000 VERIFY_END=600 PVC_STUCK=1
never_pass pvc-reste
said pvc-reste 6000 pvc_still_present
run_ticks jamais-vue 12000 CLUSTER_FROM=999999 VERIFY_END=3600 VERIFY_RESULT=Failed
deleted jamais-vue ''
never_pass jamais-vue
[ "$(tail -1 "$work/jamais-vue/failed")" = 12000 ] || fail "reason=jamais_vue_not_concluded"
run_ticks refus 6000 VERIFY_END=600 DELETE_DENIED=1
never_pass refus
said refus 6000 delete_refused

# Témoins négatifs : un script qui dit « réussi » pour un contrôle en échec, puis un script qui ne regarde
# plus l'absence du PVC, sont vus.
cp "$work/cleanup.sh" "$work/cleanup.real.sh"
sed 's/then control=failed/then control=passed/' "$work/cleanup.real.sh" >"$work/cleanup.sh"
if cmp -s "$work/cleanup.sh" "$work/cleanup.real.sh"; then fail "reason=verdict_mutation_did_not_apply"; fi
run_ticks mutant-verdict 4800 VERIFY_END=600 VERIFY_RESULT=Failed
[ -s "$work/mutant-verdict/passes" ] || fail "reason=verdict_mutation_not_detected"
sed '/stop pvc_still_present$/d' "$work/cleanup.real.sh" >"$work/cleanup.sh"
if cmp -s "$work/cleanup.sh" "$work/cleanup.real.sh"; then fail "reason=pvc_mutation_did_not_apply"; fi
run_ticks mutant-pvc 6000 VERIFY_END=600 PVC_STUCK=1
[ -s "$work/mutant-pvc/passes" ] || fail "reason=pvc_mutation_not_detected"

echo "POSTMILL_RESTORE_CLEANUP=PASS"
