#!/usr/bin/env bash
# Post-merge verification and revert decision (PLT-390 lot 3).
# Per merge commit: apps touched -> Argo Synced+Healthy at the commit (RECONCILED) -> `just app-test APP NS
# --phase runtime --cluster homelab` (RUNTIME) -> decision (scripts/lib/post-merge-decision.sh).
# This script needs read access to the cluster (kubectl-ro) and decides; the revert PR itself is opened by
# scripts/post-merge-revert.sh with the bot identity, in another job (the cluster runner never holds that key).
#
# Cluster (PLT-407): per app, from post-merge-affected.sh (`cluster=oracle-a1` when the app has
# argocd-app.oracle-a1.yaml, else --cluster, default homelab). An OKE app is verified on oracle-a1 (revision and
# app-test) and never auto-reverted: the decision is NOTIFY (PM_OKE=yes, scripts/lib/post-merge-decision.sh).
# Usage: bash scripts/post-merge-verify.sh [--dry-run] [--cluster homelab] [--only-cluster homelab|oracle-a1] [--timeout SEC<=600] [--base SHA] [SHA]
#   --only-cluster C  keep only the apps of cluster C (PLT-407): each cluster's runner verifies its own apps, from
#               inside that cluster (homelab runner: homelab; OKE runner kube-ops-oke-arc: oracle-a1). No app left => NONE.
#               PM_PLATFORM still counts every app of the commit, before that filter (PLT-1094).
#   --base SHA  previous tip of main (github.event.before): the files of every commit in BASE..SHA count, not
#               only the tip (multi-commit push, PLT-398). Unknown or all-zero BASE: tip only.
#   --timeout   global budget for all revision waits (one wait per Argo Application, shared by its apps).
#   --dry-run  read-only checks still run; prints the decision and the revert plan, creates no PR, sends no ntfy.
# Output: per-app CHECK lines, DECISION=NONE|NOTIFY|REVERT|ESCALATE|NOT_TESTED, REASON=.., then
#         POST_MERGE=PASS|FAIL|BLOCKED|NOT_TESTED.
# Exit: 0 nothing to revert (PASS or notified), 1 REVERT or ESCALATE needed, 2 BLOCKED (usage) or NOT_TESTED.
# NOT_TESTED: the Kubernetes API did not answer within five minutes, even when no app is touched
# (with --only-cluster; without it and without an app, no cluster is concerned and the API is not probed). Nothing was checked, so there is no
# revert and no `decision` output: the workflow job fails and its `alert` job notifies (a green would be false).
# No app touched: POST_MERGE=NOT_TESTED too, but exit 0 (nothing to check is not an incident).
# Deployed app whose only BLOCKED check is `oidc BLOCKED ACCESS` (no FAIL, DEPLOY_HEALTH=PASS, revision proven):
# NONE `deployed_access_protected`, no ntfy, POST_MERGE=DEPLOYED_NOT_PROBED (never PASS).
# Neighbours (homelab apps touched): other apps newly Degraded or CNPG down, read from Prometheus: NOTIFY at most.
# Writes decision/reason/stateful/sha to $GITHUB_OUTPUT when set.
# Test seams: JUST_BIN, GH_BIN, VERIFY_REVISION_BIN, KUBECTL_RO_SCRIPT, PM_API_MAX_WAIT, PM_API_RETRY_DELAY, PM_MAIN_REF (default origin/main).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/.." || exit 2
# shellcheck source=lib/post-merge-decision.sh
source scripts/lib/post-merge-decision.sh

dry=0; cluster=homelab; only=""; timeout=600; sha=""; base=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --cluster) cluster=${2:?}; shift 2 ;;
    --only-cluster) only=${2:?}; case "$only" in homelab|oracle-a1) ;; *) echo "ERROR: --only-cluster homelab|oracle-a1" >&2; exit 2 ;; esac; shift 2 ;;
    --timeout) timeout=${2:?}; shift 2 ;;
    --base) base=${2:?}; shift 2 ;;
    -*) echo "usage: post-merge-verify.sh [--dry-run] [--cluster homelab] [--only-cluster homelab|oracle-a1] [--timeout SEC] [--base SHA] [SHA]" >&2; exit 2 ;;
    *) sha=$1; shift ;;
  esac
done
sha=$(git rev-parse --verify "${sha:-HEAD}^{commit}" 2>/dev/null) || { echo "ERROR: unknown commit" >&2; exit 2; }
JUST=${JUST_BIN:-just}; GH=${GH_BIN:-gh}; main_ref=${PM_MAIN_REF:-origin/main}
VREV=${VERIFY_REVISION_BIN:-bash scripts/verify-revision.sh}
KRO=${KUBECTL_RO_SCRIPT:-scripts/kubectl-ro.sh}

echo "COMMIT=$sha"
echo "SUBJECT=$(git log -1 --format=%s "$sha")"
aff=$(bash scripts/post-merge-affected.sh "$sha" ${base:+"$base"}) || { echo "ERROR: affected-apps mapping failed" >&2; exit 2; }
printf '%s\n' "$aff"
PM_CLASS=$(sed -n 's/^AFFECTED_CLASS=//p' <<<"$aff")
mapfile -t app_lines < <(grep '^AFFECTED_APP ' <<<"$aff")
all_app_lines=("${app_lines[@]:-}")   # before --only-cluster: PM_PLATFORM counts every app of the commit (PLT-1094)
if [[ -n $only ]]; then
  kept=(); for l in "${app_lines[@]:-}"; do [[ $l == *" cluster=$only"* ]] && kept+=("$l"); done
  app_lines=("${kept[@]:-}"); [[ -n ${app_lines[0]:-} ]] || { app_lines=(); PM_CLASS=none; }
  echo "ONLY_CLUSTER=$only apps=${#app_lines[@]}"
fi

# --- the API must answer. `auth whoami` is no proof: in a pod it falls back to the ServiceAccount token claim.
# A kube-apiserver restart lasts about four minutes: wait up to five in total (all clusters) before NOT_TESTED.
api_start=$SECONDS
api_answers() { # cluster
  local out
  while :; do
    out=$(bash "$KRO" --cluster "$1" version -o json --request-timeout=10s 2>/dev/null) && grep -q '"serverVersion"' <<<"$out" && return 0
    (( SECONDS - api_start < ${PM_API_MAX_WAIT:-300} )) || return 1
    sleep "${PM_API_RETRY_DELAY:-10}"
  done
}
mapfile -t api_clusters < <(if [[ -n $only ]]; then echo "$only"; else sed -n 's/^AFFECTED_APP .* cluster=\([^ ]*\).*/\1/p' <<<"$aff" | sort -u; fi)
for c in "${api_clusters[@]}"; do
  if api_answers "$c"; then echo "CHECK api cluster=$c API=PASS"; continue; fi
  echo "CHECK api cluster=$c API=NOT_TESTED"
  echo "DECISION=NOT_TESTED"; echo "REASON=cluster_api_unreachable"
  [[ ${GITHUB_ACTIONS:-} != true ]] || echo "::error title=Post-merge NOT_TESTED::${sha:0:12}: API Kubernetes de $c injoignable, rien n'est verifie, aucun revert"
  echo "POST_MERGE=NOT_TESTED"; exit 2
done

# --- facts for the guards
subject=$(git log -1 --format=%s "$sha"); body=$(git log -1 --format=%B "$sha")
PM_IS_REVERT=no
re_revert='^[Rr]evert(\(.*\))?(: | ")'
if [[ $subject =~ $re_revert ]] || grep -q '^Post-merge-revert-of: ' <<<"$body"; then PM_IS_REVERT=yes; fi
# The guards must not be blind (PLT-398): a failing gh (no token, API down) is "unknown", and unknown fails safe
# (treated as already reverted / is a revert => ESCALATE instead of a possible revert loop).
if [[ $PM_IS_REVERT == no ]]; then
  if lab=$("$GH" api "repos/{owner}/{repo}/commits/$sha/pulls" --jq '.[].labels[].name' 2>&1); then
    grep -qx 'post-merge-revert' <<<"$lab" && PM_IS_REVERT=yes
  else echo "GUARD_UNKNOWN is_revert gh_failed=$(tr '\n' ' ' <<<"$lab" | cut -c1-120)"; PM_IS_REVERT=yes; fi
fi

PM_REVERT_ATTEMPTED=no
branch=claude/post-merge-revert-${sha:0:12}
if git log "$main_ref" --grep="Post-merge-revert-of: $sha" --format=%H -n1 2>/dev/null | grep -q .; then PM_REVERT_ATTEMPTED=yes
elif prs=$("$GH" pr list --state all --head "$branch" --json number --jq '.[].number' 2>&1); then
  [[ -z $prs ]] || PM_REVERT_ATTEMPTED=yes
else echo "GUARD_UNKNOWN revert_attempted gh_failed=$(tr '\n' ' ' <<<"$prs" | cut -c1-120)"; PM_REVERT_ATTEMPTED=yes; fi

PM_NEWER_COMMIT=no; PM_STATEFUL=no; PM_OKE=no
dirs=()
for l in "${app_lines[@]:-}"; do
  [[ -n $l ]] || continue
  app=$(sed -n 's/.* name=\([^ ]*\).*/\1/p' <<<"$l")
  [[ $l == *"stateful=yes"* ]] && PM_STATEFUL=yes
  [[ $l == *"cluster=oracle-a1"* ]] && PM_OKE=yes
  d=$(find k8s/applications -mindepth 2 -maxdepth 3 -type d -name "$app" 2>/dev/null | head -1)
  [[ -n $d ]] && dirs+=("$d")
done
# PM_PLATFORM counts every app the commit touches, before the --only-cluster filter (PLT-1094): a platform app
# on the other cluster still makes a broken ordinary app of this cluster a mixed case (ESCALATE, never REVERT).
PM_PLATFORM=no; ordinary=no
for l in "${all_app_lines[@]:-}"; do
  [[ -n $l ]] || continue
  if [[ $l == *" platform=yes"* ]]; then PM_PLATFORM=yes; else ordinary=yes; fi
done
[[ $PM_PLATFORM != yes || $ordinary != yes ]] || PM_PLATFORM=mixed
if (( ${#dirs[@]} )) && git rev-parse --verify "$main_ref" >/dev/null 2>&1 \
  && [[ -n $(git log "$sha..$main_ref" --format=%H -n1 -- "${dirs[@]}") ]]; then PM_NEWER_COMMIT=yes; fi

# --- checks per app
PM_REVISION=PROVEN; PM_APP_TEST=PASS; any_fail=0; any_block=0
deploy_fail=0; deploy_unknown=0; failed_ids=""; access_only=0
deadline=$(( $(date +%s) + timeout ))   # global: the waits of all Applications share one budget
declare -A rev_rc=() rev_out=()
for l in "${app_lines[@]:-}"; do
  [[ -n $l ]] || continue
  app=$(sed -n 's/.* name=\([^ ]*\).*/\1/p' <<<"$l"); ns=$(sed -n 's/.* namespace=\([^ ]*\).*/\1/p' <<<"$l"); argo=$(sed -n 's/.* argo=\([^ ]*\).*/\1/p' <<<"$l")
  acl=$(sed -n 's/.* cluster=\([^ ]*\).*/\1/p' <<<"$l"); acl=${acl:-$cluster}
  # One wait per (cluster, Argo Application) (apps of a domain share it), within the global deadline.
  key="$acl/$argo"
  if [[ -z ${rev_rc[$key]:-} ]]; then
    left=$(( deadline - $(date +%s) )); (( left > 0 )) || left=0
    # shellcheck disable=SC2086
    rev_out[$key]=$($VREV "$argo" "$sha" --cluster "$acl" --timeout "$(( left < timeout ? left : timeout ))" --deadline "$deadline" --allow-unhealthy 2>&1); rev_rc[$key]=$?
  fi
  echo "CHECK revision cluster=$acl app=$app argo=$argo $(grep -E '^(ARGO|HEALTH|REVISION|LAST_ERROR)=' <<<"${rev_out[$key]}" | tr '\n' ' ')"
  if (( rev_rc[$key] != 0 )); then PM_REVISION=NOT_PROVEN; continue; fi
  if ! "$JUST" --summary 2>/dev/null | tr ' ' '\n' | grep -qx 'app-test'; then
    echo "CHECK app-test app=$app APP_TEST=BLOCKED reason=just_app_test_recipe_absent"; any_block=1; continue
  fi
  t_out=$("$JUST" app-test "$app" "$ns" --phase runtime --cluster "$acl" 2>&1); t_rc=$?
  t=$(grep -E '^APP_TEST=(PASS|FAIL|BLOCKED)$' <<<"$t_out" | tail -1 | cut -d= -f2)
  [[ -n $t ]] || t=BLOCKED
  dh=$(grep -E '^DEPLOY_HEALTH=(PASS|FAIL|UNKNOWN)$' <<<"$t_out" | tail -1 | cut -d= -f2)
  case ${dh:-UNKNOWN} in FAIL) deploy_fail=1 ;; PASS) ;; *) deploy_unknown=1 ;; esac
  ids=$(sed -n 's/^CHECK \([a-z]*\) FAIL .*/\1/p' <<<"$t_out" | paste -sd, -)
  [[ -z $ids ]] || failed_ids="${failed_ids:+$failed_ids,}$app:$ids"
  grep -E '^CHECK ' <<<"$t_out" | sed 's/^/  /' | head -40
  echo "CHECK app-test app=$app APP_TEST=$t DEPLOY_HEALTH=${dh:-UNKNOWN} exit=$t_rc"
  notok=$(grep -E '^CHECK [a-z]+ (FAIL|BLOCKED) ' <<<"$t_out")
  if [[ $t == BLOCKED && $dh == PASS && $notok == "CHECK oidc BLOCKED ACCESS "* && $notok != *$'\n'* ]]; then access_only=1; continue; fi
  case $t in FAIL) any_fail=1 ;; PASS) ;; *) any_block=1 ;; esac
done
if (( any_fail )); then PM_APP_TEST=FAIL; elif (( any_block )); then PM_APP_TEST=BLOCKED; fi
(( ${#app_lines[@]} )) || PM_APP_TEST=NOT_RUN
# Deployment health: one broken app is enough; PASS only if every app reported PASS.
if (( deploy_fail )); then PM_DEPLOY=FAIL; elif (( deploy_unknown )); then PM_DEPLOY=UNKNOWN; else PM_DEPLOY=PASS; fi
(( ${#app_lines[@]} )) || PM_DEPLOY=UNKNOWN

# --- neighbours: one instant query; `probe` series prove that the metrics exist (an empty answer proves nothing).
neighbours=SKIP; near=""
if [[ $(printf '%s\n' "${app_lines[@]:-}") == *"cluster=homelab"* ]]; then
  neighbours=NOT_PROVEN
  at=$(git log -1 --format=%ct "$sha"); deg='argocd_app_info{health_status="Degraded"'; up='cnpg_collector_up{namespace!~"pr-.*"}'
  q="label_replace(count(argocd_app_info),\"probe\",\"argo\",\"\",\"\") or label_replace(count(cnpg_collector_up),\"probe\",\"cnpg\",\"\",\"\")"
  q+=" or ($deg,project!=\"previews\"} unless on(name) $deg} @ $at) or ($up == 0 unless $up @ $at == 0) or (count by (namespace) ($up @ $at) unless count by (namespace) ($up))"
  enc=$(jq -rn --arg q "$q" '$q | @uri | gsub("\\("; "%28") | gsub("\\)"; "%29") | gsub("\\*"; "%2A") | gsub("!"; "%21")')
  bound=(); ! command -v timeout >/dev/null || bound=(timeout 30)
  touched=$(printf '%s\n' "${app_lines[@]}" | sed -n 's/.* argo=\([^ ]*\).*/\1/p' | jq -Rsc 'split("\n") | map(select(. != ""))')
  for try in 1 2 3; do
    if prom=$(${bound[@]+"${bound[@]}"} bash "$KRO" --cluster homelab get --raw "/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=$enc" 2>/dev/null) \
      && near=$(jq -er --argjson touched "$touched" 'select(.status == "success") | [.data.result[].metric]
        | select([.[].probe // empty] | contains(["argo", "cnpg"]))
        | [ .[] | select(has("probe") | not) | select((.name // "") | IN($touched[]) | not)
            | if .name then "app:\(.name)" else "cnpg:\(.namespace)" end ] | unique | join(",")' <<<"$prom" 2>/dev/null); then
      neighbours=PASS; [[ -z $near ]] || neighbours=DEGRADED; break
    fi
    (( try == 3 )) || sleep "${PM_API_RETRY_DELAY:-10}"
  done
  echo "CHECK neighbours NEIGHBOURS=$neighbours ${near:+items=$near}"
fi

export PM_PLATFORM PM_OKE PM_CLASS PM_IS_REVERT PM_REVERT_ATTEMPTED PM_NEWER_COMMIT PM_STATEFUL PM_REVISION PM_APP_TEST PM_DEPLOY
pm_decide
if (( access_only )) && [[ $PM_DECISION == NONE ]]; then PM_REASON=deployed_access_protected; PM_APP_TEST=ACCESS_NOT_PROBED; fi
# Neighbours never revert: they only forbid a silent PASS.
if [[ $PM_DECISION == NONE && ( $neighbours == DEGRADED || $neighbours == NOT_PROVEN ) ]]; then
  PM_DECISION=NOTIFY; PM_REASON=neighbours_${neighbours,,}; PM_PRIORITY=high
fi
echo "FACTS neighbours=$neighbours platform=$PM_PLATFORM oke=$PM_OKE class=$PM_CLASS is_revert=$PM_IS_REVERT revert_attempted=$PM_REVERT_ATTEMPTED newer_commit=$PM_NEWER_COMMIT stateful=$PM_STATEFUL revision=$PM_REVISION app_test=$PM_APP_TEST deploy=$PM_DEPLOY"
echo "DECISION=$PM_DECISION"
echo "REASON=$PM_REASON"
[[ -z $PM_EXTRA ]] || echo "EXTRA=$PM_EXTRA"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
  { echo "decision=$PM_DECISION"; echo "reason=$PM_REASON"; echo "stateful=$PM_STATEFUL"; echo "sha=$sha"; } >>"$GITHUB_OUTPUT"
fi

# --- actions
short=${sha:0:12}; ndry=(); (( dry )) && ndry=(--dry-run)
msg="$subject ($short): $PM_REASON"
[[ -z $failed_ids ]] || msg="$msg (checks FAIL: ${failed_ids:0:200})"
[[ $neighbours != DEGRADED && $neighbours != NOT_PROVEN ]] || msg="$msg. Voisines: $neighbours ${near:0:200}"
[[ $PM_EXTRA == verify-migration ]] && msg="$msg. App avec etat : verifier la migration, le revert ne restaure pas les donnees."
case $PM_DECISION in
  REVERT)
    st=(); [[ $PM_STATEFUL == yes ]] && st=(--stateful)
    if (( dry )); then
      bash scripts/post-merge-revert.sh --dry-run "$sha" ${st[@]+"${st[@]}"} --reason "$PM_REASON"
      bash scripts/post-merge-notify.sh --dry-run "kube-ops post-merge REVERT" "$PM_PRIORITY" "$msg"
    fi
    # Real run: the revert job of the workflow opens the PR with the bot identity, then announces it.
    ;;
  NOTIFY|ESCALATE) bash scripts/post-merge-notify.sh ${ndry[@]+"${ndry[@]}"} "kube-ops post-merge $PM_DECISION" "$PM_PRIORITY" "$msg" ;;
  NONE) ;;
esac
if [[ $PM_REASON == no_app_touched ]]; then
  echo "SUMMARY rien verifie: aucune application touchee"
  [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf '## Post-merge : rien verifie\n\nCommit `%s` : aucune application touchee.\n' "$short" >>"$GITHUB_STEP_SUMMARY"
  echo "POST_MERGE=NOT_TESTED"; exit 0
fi
if [[ $PM_REASON == deployed_access_protected ]]; then
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    echo "::warning title=Post-merge page non sondee::${short}: app deployee, page derriere Cloudflare Access non sondee"
    [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf '## Post-merge : page non sondee\n\nCommit `%s` : app deployee, page derriere Cloudflare Access non sondee.\n' "$short" >>"$GITHUB_STEP_SUMMARY"
  fi
  echo "POST_MERGE=DEPLOYED_NOT_PROBED"; exit 0
fi
if [[ $PM_DECISION == NONE ]]; then echo "POST_MERGE=PASS"; exit 0; fi
if [[ $PM_DECISION == NOTIFY ]]; then
  # Non prouve n'est pas un succes : le job reste vert (aucun revert), l'avis se voit sur la page du run.
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    echo "::warning title=Post-merge NON PROUVE::${short}: ${PM_REASON}"
    [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || printf '## Post-merge NON PROUVE\n\nCommit `%s` : `%s`. Ce job vert ne prouve pas le deploiement.\n' "$short" "$PM_REASON" >>"$GITHUB_STEP_SUMMARY"
  fi
  echo "POST_MERGE=BLOCKED"; exit 0
fi
echo "POST_MERGE=FAIL"; exit 1
