#!/usr/bin/env bash
# End-to-end contract test of the post-merge verification (mapping, guards, dry-run) on a throwaway git
# repository with fake just / gh / verify-revision. No cluster, no network, no write in the repository.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/post-merge-verify-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# PLT-631 : sur le runner CI, GITHUB_OUTPUT est defini pour chaque step du workflow : un
# test qui l'herite ecrit dans le fichier de sortie du step qui le joue (ici `npm run
# check`). On l'isole dans le bac a sable du test, sinon la CI ecrit 136 lignes
# decision=/reason=/stateful=/sha= dans la sortie du step, ce que le local ne fait jamais.
export GITHUB_OUTPUT="$tmp/github-output"
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY
# PyYAML hors `mise run` : même venv que `_.path` de mise.toml (`mise run setup`), ignoré s'il est absent.
if [[ -x $HOME/.cache/kube-ops-venv/bin/python3 ]]; then PATH="$HOME/.cache/kube-ops-venv/bin:$PATH"; fi
r="$tmp/repo"; mkdir -p "$r/scripts/lib" "$tmp/bin"
cp "$repo_root"/scripts/post-merge-*.sh "$r/scripts/"; cp "$repo_root/scripts/lib/post-merge-decision.sh" "$r/scripts/lib/"
cd "$r"
git init -q -b main; git config user.email t@t; git config user.name t
mkdir -p k8s/applications/media/prowlarr k8s/applications/media/bookorbit k8s/applications/tools/it-tools k8s/applications/tools/migrated k8s/applications/business/ledger k8s/applications/platform/x k8s/infrastructure/net k8s/applications/tools/okeapp k8s/applications/platform/plat k8s/applications/platform/platoke
mkdir -p k8s/applications/media/media-shared k8s/applications/ai/personal-librechat k8s/applications/ai/personal-hindsight k8s/applications/ai/personal-nodesc
printf 'namespace: media\nresources: [app.yaml]\n' >k8s/applications/media/prowlarr/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/media/prowlarr/app.yaml
printf 'namespace: media\n' >k8s/applications/media/bookorbit/kustomization.yaml; echo 'kind: PersistentVolumeClaim' >k8s/applications/media/bookorbit/pvc.yaml
printf 'resources: []\n' >k8s/applications/tools/it-tools/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/tools/it-tools/d.yaml
printf 'namespace: migrated\n' >k8s/applications/tools/migrated/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/tools/migrated/d.yaml
printf 'name: migrated\nnamespace: migrated\n' >k8s/applications/tools/migrated/argocd-app.yaml   # per-app Application (PLT-394)
printf 'name: ledger\nnamespace: ledger\n' >k8s/applications/business/ledger/argocd-app.yaml; echo 'kind: Deployment' >k8s/applications/business/ledger/d.yaml
printf 'name: okeapp\nnamespace: okeapp\ncluster: oracle-a1\n' >k8s/applications/tools/okeapp/argocd-app.oracle-a1.yaml; printf 'namespace: okeapp\n' >k8s/applications/tools/okeapp/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/tools/okeapp/d.yaml   # OKE descriptor (PLT-407)
echo x >k8s/applications/platform/x/a.yaml; printf 'name: plat\nnamespace: plat\npostMerge: revert\n' >k8s/applications/platform/plat/argocd-app.yaml; echo x >k8s/applications/platform/plat/d.yaml; echo x >k8s/infrastructure/net/a.yaml
printf 'name: platoke\nnamespace: platoke\ncluster: oracle-a1\n' >k8s/applications/platform/platoke/argocd-app.oracle-a1.yaml; echo x >k8s/applications/platform/platoke/d.yaml   # platform app on OKE (PLT-1094)
# PLT-625: the descriptor carries the destination namespace of the app; the app name is not the namespace.
printf 'name: media-shared\nnamespace: media\npostMerge: notify\n' >k8s/applications/media/media-shared/argocd-app.yaml; printf 'resources: []\n' >k8s/applications/media/media-shared/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/media/media-shared/d.yaml
printf 'name: personal-librechat\nnamespace: librechat\n' >k8s/applications/ai/personal-librechat/argocd-app.yaml; printf 'resources: []\n' >k8s/applications/ai/personal-librechat/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/ai/personal-librechat/d.yaml
printf 'name: personal-hindsight\nnamespace: hindsight-personal\n' >k8s/applications/ai/personal-hindsight/argocd-app.yaml; printf 'resources: []\n' >k8s/applications/ai/personal-hindsight/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/ai/personal-hindsight/d.yaml
printf 'namespace: personal-ns\n' >k8s/applications/ai/personal-nodesc/kustomization.yaml; echo 'kind: Deployment' >k8s/applications/ai/personal-nodesc/d.yaml   # no descriptor: kustomization namespace (fallback)
git add -A; git commit -qm "chore: base"
commit() { git add -A; git commit -qm "$1"; git rev-parse HEAD; } # prints sha

# Fakes. just: recipe list and app-test verdict from $FX_APPTEST (per call: PASS|FAIL|BLOCKED). gh: no PR, no label.
cat >"$tmp/bin/just" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --summary) [[ ${FX_NORECIPE:-} == 1 ]] && echo "check" || echo "check app-test" ;;
  app-test) echo "$*" >>"${FX_JUST_LOG:-/dev/null}"; echo "CHECK probe app=$2 ns=$3 result=x"; [[ -z ${FX_CHECKS:-} ]] || printf '%b\n' "$FX_CHECKS"
    [[ -z ${FX_DEPLOY:-} ]] || echo "DEPLOY_HEALTH=$FX_DEPLOY"; echo "APP_TEST=${FX_APPTEST:-PASS}"; [[ ${FX_APPTEST:-PASS} == PASS ]] ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
[[ -z ${FX_GH_FAIL:-} ]] || { echo "gh: HTTP 403 (no token)" >&2; exit 1; }
[[ $1 == pr && $2 == list && -n ${FX_PR_EXISTS:-} ]] && echo 7
exit 0
SH
cat >"$tmp/bin/vrev" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${FX_VREV_LOG:-/dev/null}"
if [[ ${FX_REV:-ok} == degraded ]]; then echo "ARGO=Synced/Degraded"; echo "HEALTH=Degraded"; echo "REVISION=PROVEN"; echo "VERIFY_REVISION=PASS"
elif [[ ${FX_REV:-ok} == ok ]]; then echo "ARGO=Synced/Healthy"; echo "REVISION=PROVEN"; echo "VERIFY_REVISION=PASS"; else echo "REVISION=NOT_PROVEN"; echo "LAST_ERROR=timeout"; exit 1; fi
SH
# kubectl-ro: the API answers, unless FX_API=down (never) or FX_API=late (from the third try on).
cat >"$tmp/bin/kro" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"${FX_API_LOG:-/dev/null}"
if [[ " $* " == *" --raw "* ]]; then
  echo "${!#}" >>"${FX_PROM_LOG:-/dev/null}"
  case ${FX_PROM:-ok} in
    down) exit 1 ;;
    empty) echo '{"status":"success","data":{"result":[]}}' ;;
    *) printf '{"status":"success","data":{"result":[{"metric":{"probe":"argo"}},{"metric":{"probe":"cnpg"}}%s]}}\n' "${FX_PROM_ITEMS:-}" ;;
  esac
  exit 0
fi
case ${FX_API:-up} in
  down) echo '{"clientVersion":{}}'; echo "dial tcp: i/o timeout" >&2; exit 1 ;;
  client-only) echo '{"clientVersion":{}}'; exit 0 ;;
  late) [[ $(wc -l <"$FX_API_LOG") -ge 3 ]] || exit 1 ;;
esac
echo '{"clientVersion":{},"serverVersion":{"gitVersion":"v1"}}'
SH
chmod +x "$tmp/bin"/*
export KUBECTL_RO_SCRIPT="$tmp/bin/kro" PM_API_RETRY_DELAY=0
run() { # want_exit args...
  local want=$1; shift; set +e
  out=$(JUST_BIN="$tmp/bin/just" GH_BIN="$tmp/bin/gh" VERIFY_REVISION_BIN="$tmp/bin/vrev" PM_MAIN_REF=HEAD bash scripts/post-merge-verify.sh "$@" 2>&1); got=$?
  set -e
  [[ $got -eq $want ]] || { echo "FAIL: exit $got, want $want for: $*"; echo "$out"; exit 1; }
}
expect() { [[ $out == *"$1"* ]] || { echo "FAIL: output lacks '$1'"; echo "$out"; exit 1; }; }
refute() { [[ $out != *"$1"* ]] || { echo "FAIL: output has '$1'"; echo "$out"; exit 1; }; }

# --- mapping
echo y >>k8s/applications/media/prowlarr/app.yaml; echo y >>k8s/applications/tools/it-tools/d.yaml; echo y >>k8s/applications/tools/migrated/d.yaml; echo doc >README.md
s1=$(commit "feat(media): two apps")
out=$(bash scripts/post-merge-affected.sh "$s1")
expect "AFFECTED_APP name=prowlarr namespace=media argo=apps-media stateful=no"
expect "AFFECTED_APP name=it-tools namespace=it-tools argo=apps-tools stateful=no"
expect "AFFECTED_APP name=migrated namespace=migrated argo=app-migrated stateful=no"   # descriptor: Application app-<name>
refute "argo=apps-migrated"
expect "name=prowlarr namespace=media argo=apps-media stateful=no cluster=homelab"   # homelab unchanged
expect "name=migrated namespace=migrated argo=app-migrated stateful=no cluster=homelab"
echo y >>k8s/applications/business/ledger/d.yaml; s1b=$(commit "feat(business): ledger")
out=$(bash scripts/post-merge-affected.sh "$s1b"); expect "AFFECTED_APP name=ledger namespace=ledger argo=app-ledger stateful=no"   # domain business, no special case
expect "AFFECTED_CLASS=apps-only"            # README.md is documentation: ignored
echo y >>k8s/applications/media/bookorbit/pvc.yaml; s2=$(commit "feat(bookorbit): bump")
out=$(bash scripts/post-merge-affected.sh "$s2"); expect "name=bookorbit namespace=media argo=apps-media stateful=yes"
echo y >>k8s/applications/platform/x/a.yaml; s3=$(commit "feat: platform")
out=$(bash scripts/post-merge-affected.sh "$s3"); expect "AFFECTED_CLASS=none"; expect "AFFECTED_OTHER count=1"
echo y >>k8s/applications/media/prowlarr/app.yaml; echo y >>k8s/infrastructure/net/a.yaml; s4=$(commit "feat: app and infra")
out=$(bash scripts/post-merge-affected.sh "$s4"); expect "AFFECTED_CLASS=mixed"

# --- namespace of the descriptor (PLT-625): `argocd-app.yaml` carries destination.namespace, the app name is not it
echo y >>k8s/applications/media/media-shared/d.yaml; echo y >>k8s/applications/ai/personal-librechat/d.yaml
echo y >>k8s/applications/ai/personal-hindsight/d.yaml; echo y >>k8s/applications/ai/personal-nodesc/d.yaml
s5=$(commit "feat: descriptor namespaces")
out=$(bash scripts/post-merge-affected.sh "$s5")
expect "AFFECTED_APP name=media-shared namespace=media argo=app-media-shared stateful=no"
expect "AFFECTED_APP name=personal-librechat namespace=librechat argo=app-personal-librechat stateful=no"
expect "AFFECTED_APP name=personal-hindsight namespace=hindsight-personal argo=app-personal-hindsight stateful=no"
expect "AFFECTED_APP name=personal-nodesc namespace=personal-ns argo=apps-ai stateful=no"   # no descriptor: kustomization namespace, fallback kept
refute "name=media-shared namespace=media-shared"
refute "name=personal-librechat namespace=personal-librechat"
refute "name=personal-hindsight namespace=personal-hindsight"
# The namespace of the app-test is the one of the descriptor (the app-test would probe an empty namespace otherwise).
rm -f "$tmp/just.log"
FX_JUST_LOG="$tmp/just.log" FX_APPTEST=PASS run 0 --dry-run "$s5"; expect "DECISION=NONE"
grep -q -- 'app-test media-shared media --phase runtime' "$tmp/just.log" || { echo "FAIL: app-test not called with the descriptor namespace media"; cat "$tmp/just.log"; exit 1; }
grep -q -- 'app-test personal-librechat librechat --phase runtime' "$tmp/just.log" || { echo "FAIL: app-test not called with the descriptor namespace librechat"; cat "$tmp/just.log"; exit 1; }
grep -q -- 'app-test personal-hindsight hindsight-personal --phase runtime' "$tmp/just.log" || { echo "FAIL: app-test not called with the descriptor namespace hindsight-personal"; cat "$tmp/just.log"; exit 1; }
grep -q -- 'app-test personal-nodesc personal-ns --phase runtime' "$tmp/just.log" || { echo "FAIL: app-test lost the kustomization namespace"; cat "$tmp/just.log"; exit 1; }

# --- orchestrator cases (each on its own commit; PM_MAIN_REF=HEAD so a later commit on the same app is "newer")
echo z >>k8s/applications/tools/it-tools/d.yaml; pass_sha=$(commit "feat(tools): it-tools")
FX_APPTEST=PASS run 0 --dry-run "$pass_sha";  expect "DECISION=NONE"; expect "POST_MERGE=PASS"; refute "DRY_RUN"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$pass_sha";  expect "DECISION=REVERT"; expect "DRY_RUN git switch -c claude/post-merge-revert-${pass_sha:0:12}"; expect "DRY_RUN git push"; expect "--label post-merge-revert"; expect "merge -f sha=<head>"; expect "NOTIFY=DRY_RUN"
FX_APPTEST=BLOCKED run 0 --dry-run "$pass_sha"; expect "DECISION=NOTIFY"; expect "POST_MERGE=BLOCKED"; refute "DRY_RUN git switch"
FX_NORECIPE=1 run 0 --dry-run "$pass_sha"; expect "just_app_test_recipe_absent"; expect "DECISION=NOTIFY"
FX_REV=timeout FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$pass_sha"; expect "revision_not_proven"; refute "DECISION=REVERT"
FX_PR_EXISTS=1 FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$pass_sha"; expect "DECISION=ESCALATE"; expect "already_reverted"; refute "DRY_RUN git switch"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$s4";        expect "DECISION=ESCALATE"; expect "more_than_apps"     # app + infra: no revert
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$s2";        expect "DECISION=ESCALATE"; expect "stateful=yes"; expect "verify-migration"; expect "stateful_app_no_auto_revert"; refute "DRY_RUN git switch"   # PVC: no auto-revert (PLT-398)
# Synced at the commit but Degraded: verify-revision (called with --allow-unhealthy) proves the revision, app-test judges.
FX_VREV_LOG="$tmp/vrev.log" FX_REV=degraded FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$pass_sha"; expect "DECISION=REVERT"; expect "HEALTH=Degraded"; expect "revision=PROVEN"
grep -q -- '--allow-unhealthy' "$tmp/vrev.log" || { echo "FAIL: verify-revision not called with --allow-unhealthy"; exit 1; }
FX_REV=degraded FX_APPTEST=PASS run 0 --dry-run "$pass_sha"; expect "DECISION=NONE"
echo w >>k8s/applications/tools/it-tools/d.yaml; commit "fix(tools): newer" >/dev/null
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$pass_sha";  expect "newer_commit_touches_same_app"; expect "DECISION=ESCALATE"; refute "DRY_RUN git switch"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$s3";        expect "no_app_touched"   # platform-only commit: not an app, nothing to revert
# API unreachable: NOT_TESTED, never a green and never a revert, with or without an app of that cluster.
# `SECONDS` compte en secondes entières : 1 peut expirer pendant le premier essai, 2 laisse toujours plus d'une seconde.
export PM_API_MAX_WAIT=2 PM_API_RETRY_DELAY=0.3
for api in down client-only; do for args in "$pass_sha" "--only-cluster homelab $pass_sha" "--only-cluster oracle-a1 $pass_sha" "--only-cluster oracle-a1 $s3"; do
  : >"$GITHUB_OUTPUT"; : >"$tmp/api.log"
  # shellcheck disable=SC2086
  FX_API=$api FX_API_LOG="$tmp/api.log" GITHUB_ACTIONS=true FX_DEPLOY=FAIL FX_APPTEST=FAIL run 2 $args
  expect "DECISION=NOT_TESTED"; expect "REASON=cluster_api_unreachable"; expect "POST_MERGE=NOT_TESTED"; expect "::error title=Post-merge NOT_TESTED"
  refute "POST_MERGE=PASS"; refute "DECISION=REVERT"; refute "DRY_RUN git switch"; refute "CHECK app-test"
  # The workflow fails the job on a missing decision; `revert` needs decision == REVERT.
  if grep -q '^decision=' "$GITHUB_OUTPUT"; then echo "FAIL: NOT_TESTED wrote a decision output (the job would stay green)"; exit 1; fi
  [[ $(wc -l <"$tmp/api.log") -ge 2 ]] || { echo "FAIL: the API must be retried"; exit 1; }
done; done
export PM_API_MAX_WAIT=30 PM_API_RETRY_DELAY=0
# Without --only-cluster and without an app, no cluster is concerned: the API is not probed.
: >"$tmp/api.log"; FX_API=down FX_API_LOG="$tmp/api.log" run 0 --dry-run "$s3"; expect "no_app_touched"; [[ ! -s $tmp/api.log ]] || { echo "FAIL: API probed without a cluster"; exit 1; }
: >"$tmp/api.log"; FX_API=late FX_API_LOG="$tmp/api.log" run 0 --dry-run --only-cluster oracle-a1 "$s3"; expect "CHECK api cluster=oracle-a1 API=PASS"; expect "DECISION=NONE"
grep -q -- '--cluster oracle-a1 version' "$tmp/api.log" || { echo "FAIL: the API of oracle-a1 was not probed"; exit 1; }
# The workflow keeps both halves of that contract.
wf="$repo_root/.github/workflows/post-merge-verify.yaml"
[[ $(grep -c "grep -q '^decision=.' \"\$GITHUB_OUTPUT\" || .*exit 1" "$wf") -eq 2 ]] || { echo "FAIL: verify and verify-oke must fail without a decision"; exit 1; }
[[ $(grep -c "needs.verify.outputs.decision == 'REVERT'" "$wf") -ge 1 ]] || { echo "FAIL: the revert job must require decision == REVERT"; exit 1; }
# revert of a revert: refused
echo q >>k8s/applications/media/prowlarr/app.yaml; rv=$(commit "revert: feat(media): two apps (post-merge abcdef123456)")
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$rv";        expect "revert_of_revert_refused"; refute "DRY_RUN git switch"
FX_APPTEST=PASS run 0 --dry-run "$rv";        expect "revert_verified_prod_restored"
# Trailer on main marks the commit as already reverted.
echo p >>k8s/applications/tools/it-tools/d.yaml; t1=$(commit "feat(tools): t1")
git commit -q --allow-empty -m "revert: x" -m "Post-merge-revert-of: $t1"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$t1";        expect "already_reverted"
# Golden-path debt without a broken deployment: notify, never revert (PLT-390).
echo v >>k8s/applications/tools/it-tools/d.yaml; g=$(commit "chore(tools): renovate bump")
FX_APPTEST=FAIL FX_DEPLOY=PASS FX_CHECKS='CHECK oidc FAIL tasks.smadja.dev/ repond 200 sans cookie\nCHECK network FAIL label PSA enforce=absent' run 0 --dry-run "$g"
expect "DECISION=NOTIFY"; expect "golden_path_fail_no_revert"; expect "checks FAIL: it-tools:oidc,network"; refute "DRY_RUN git switch"; refute "DECISION=REVERT"
FX_APPTEST=FAIL FX_DEPLOY=UNKNOWN FX_CHECKS='CHECK selfheal FAIL aucun pod de l app dans it-tools' run 0 --dry-run "$g"
expect "DECISION=NOTIFY"; expect "golden_path_fail_no_revert"; refute "DRY_RUN git switch"
FX_APPTEST=FAIL FX_CHECKS='CHECK oidc FAIL x' run 0 --dry-run "$g"; expect "DECISION=NOTIFY"   # old app-test without DEPLOY_HEALTH: safe
FX_APPTEST=FAIL FX_DEPLOY=FAIL FX_CHECKS='CHECK oidc FAIL x\nCHECK selfheal FAIL pods non Ready: it-tools-abc' run 1 --dry-run "$g"
expect "DECISION=REVERT"; expect "deploy=FAIL"; expect "DRY_RUN git switch"
# PLT-398: guards must not be blind. gh failing (no token, API down) is not "no revert attempted": fail safe.
FX_GH_FAIL=1 FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$g"; expect "DECISION=ESCALATE"; refute "DRY_RUN git switch"; expect "GUARD_UNKNOWN"
FX_GH_FAIL=1 FX_APPTEST=PASS run 0 --dry-run "$g"; expect "DECISION=NONE"
# One wait per Argo Application: two apps of the same domain call verify-revision once; global deadline passed down.
echo m1 >>k8s/applications/media/prowlarr/app.yaml; echo m2 >>k8s/applications/media/bookorbit/pvc.yaml; two=$(commit "feat(media): two media apps")
rm -f "$tmp/vrev.log"; FX_VREV_LOG="$tmp/vrev.log" FX_APPTEST=PASS run 0 --dry-run "$two"; expect "CHECK app-test app=prowlarr"; expect "CHECK app-test app=bookorbit"
[[ $(grep -c '^apps-media ' "$tmp/vrev.log") == 1 ]] || { echo "FAIL: apps-media waited more than once:"; cat "$tmp/vrev.log"; exit 1; }
grep -q -- '--deadline [0-9]' "$tmp/vrev.log" || { echo "FAIL: no global --deadline passed"; cat "$tmp/vrev.log"; exit 1; }
FX_REV=timeout FX_APPTEST=PASS run 0 --dry-run "$two"; expect "app=bookorbit argo=apps-media REVISION=NOT_PROVEN"   # cached verdict applies to both apps
# Multi-commit push: tip touches docs only, the first commit touches an app. --base (github.event.before) sees both.
echo n >>k8s/applications/tools/it-tools/d.yaml; first=$(commit "feat(tools): first of push")
echo d >>README.md; tip=$(commit "docs: tip of push")
FX_APPTEST=PASS run 0 --dry-run "$tip"; expect "AFFECTED_CLASS=none"; expect "no_app_touched"
FX_APPTEST=PASS run 0 --dry-run "$tip" --base "$(git rev-parse "$first^")"; expect "AFFECTED_APP name=it-tools"; expect "DECISION=NONE"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$tip" --base 0000000000000000000000000000000000000000; expect "AFFECTED_CLASS=none"   # first push / unknown base: tip only
out=$(bash scripts/post-merge-affected.sh "$tip" "$(git rev-parse "$first^")"); expect "AFFECTED_APP name=it-tools"
# Secrets never printed; usage errors.
run 2 --bogus
# Every CLI the CI job calls must be installed by ci-install-tools.sh: a missing gh made the loop guards
# GUARD_UNKNOWN on the runner, hence ESCALATE instead of REVERT (PLT-398 dry-run drill, 21/11).
for tool in gh kubectl jq yq kustomize helm; do
  grep -q "^need $tool " "$repo_root/scripts/ci-install-tools.sh" || { echo "FAIL: ci-install-tools.sh does not install $tool"; exit 1; }
done

# --- charts prepares hors du cluster (PLT-935)
cd "$repo_root"
# Le runner du cluster porte une identite de lecture : aucun depot de charts du repo dans sa sortie reseau.
policy=k8s/optional/github-actions-arc-kube-ops/egress-networkpolicy.yaml
hosts=$(git grep -lE '^[[:space:]]*helmCharts:' -- 'k8s/**/kustomization.yaml' | xargs sed -nE 's#^[[:space:]]*(- )?repo:[[:space:]]*"?(https|oci)://([^/"]+).*#\3#p' | sort -u)
grep -qx charts.bitnami.com <<<"$hosts" || { echo "FAIL: chart hosts not computed from the repository"; exit 1; }
while read -r h; do
  if grep -qF "matchName: $h" "$policy"; then echo "FAIL: $policy opens the chart repository $h (use the charts job)"; exit 1; fi
done <<<"$hosts"
cd "$r"
mkdir -p k8s/applications/media/withchart/sub; printf 'resources: [sub]\n' >k8s/applications/media/withchart/kustomization.yaml
printf 'helmCharts:\n- name: x\n' >k8s/applications/media/withchart/sub/kustomization.yaml; wc_sha=$(commit "feat(media): app with a nested chart")
[[ $(bash scripts/post-merge-charts.sh roots "$wc_sha") == k8s/applications/media/withchart ]] || { echo "FAIL: nested chart root not found"; exit 1; }
echo z >>k8s/applications/tools/it-tools/d.yaml; nc_sha=$(commit "feat(tools): app without chart")
out=$(bash scripts/post-merge-charts.sh pack "$tmp/none.tgz" "$nc_sha"); expect "CHARTS=none"; grep -qx present=false "$GITHUB_OUTPUT"
a="$tmp/arch"; mkdir -p "$a/k8s/applications/media/withchart/sub/charts/x-1/x" "$a/scripts"
echo ok >"$a/k8s/applications/media/withchart/sub/charts/x-1/x/Chart.yaml"; echo evil >"$a/scripts/app-test.sh"
tar -czf "$tmp/good.tgz" -C "$a" k8s/applications/media/withchart/sub/charts
bash scripts/post-merge-charts.sh unpack "$tmp/good.tgz" >/dev/null; [[ -f k8s/applications/media/withchart/sub/charts/x-1/x/Chart.yaml ]] || { echo "FAIL: charts not unpacked"; exit 1; }
rm -rf k8s/applications/media/withchart/sub/charts
tar -czf "$tmp/bad.tgz" -C "$a" k8s/applications/media/withchart/sub/charts scripts/app-test.sh
ln -s /etc/passwd "$a/k8s/applications/media/withchart/sub/charts/x-1/x/link"; tar -czf "$tmp/link.tgz" -C "$a" k8s/applications/media/withchart/sub/charts
# `..` : le chemin commence sous charts/ puis en sort ; -P garde le nom tel quel (GNU tar et bsdtar).
rm "$a/k8s/applications/media/withchart/sub/charts/x-1/x/link"
tar -P -czf "$tmp/dotdot.tgz" -C "$a" k8s/applications/media/withchart/sub/charts/../../../../../../scripts/app-test.sh
grep -qF 'charts/../../' <<<"$(tar -tPzf "$tmp/dotdot.tgz")" || { echo "FAIL: dotdot fixture lost its path"; exit 1; }
# Plafonds : la bonne archive est refusee des qu'elle depasse la taille ou le nombre d'entrees.
if CHARTS_MAX_BYTES=2 bash scripts/post-merge-charts.sh unpack "$tmp/good.tgz" >/dev/null 2>&1; then echo "FAIL: size cap ignored"; exit 1; fi
if CHARTS_MAX_ENTRIES=2 bash scripts/post-merge-charts.sh unpack "$tmp/good.tgz" >/dev/null 2>&1; then echo "FAIL: entry cap ignored"; exit 1; fi
# La taille comptee est celle du contenu, quel que soit le format de `tar -tv` (GNU ou bsdtar).
head -c 100000 /dev/zero >"$a/k8s/applications/media/withchart/sub/charts/x-1/x/blob"
tar -czf "$tmp/big.tgz" -C "$a" k8s/applications/media/withchart/sub/charts
if CHARTS_MAX_BYTES=50000 bash scripts/post-merge-charts.sh unpack "$tmp/big.tgz" >/dev/null 2>&1; then echo "FAIL: size cap reads the wrong column"; exit 1; fi
[[ ! -e k8s/applications/media/withchart/sub/charts ]] || { echo "FAIL: oversized archive extracted"; exit 1; }
CHARTS_MAX_BYTES=100003 bash scripts/post-merge-charts.sh unpack "$tmp/big.tgz" >/dev/null || { echo "FAIL: archive at the size cap refused"; exit 1; }
rm -rf k8s/applications/media/withchart/sub/charts "$a/k8s/applications/media/withchart/sub/charts/x-1/x/blob"
for bad in bad:chemin link:lien dotdot:chemin; do
  why=${bad#*:}; bad=${bad%%:*}
  if out=$(bash scripts/post-merge-charts.sh unpack "$tmp/$bad.tgz" 2>&1); then echo "FAIL: archive $bad accepted"; exit 1; fi
  expect "ERROR: $why" # notre garde, pas seulement celle de tar
  [[ ! -e k8s/applications/media/withchart/sub/charts && ! -e scripts/app-test.sh ]] || { echo "FAIL: archive $bad extracted"; exit 1; }
done
# Un resultat non prouve laisse un avis sur le run ; un PASS n'en laisse pas.
export GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="$tmp/summary"; : >"$GITHUB_STEP_SUMMARY"
FX_APPTEST=PASS run 0 --dry-run "$nc_sha"; refute "::warning"; [[ ! -s $GITHUB_STEP_SUMMARY ]]
FX_APPTEST=BLOCKED run 0 --dry-run "$nc_sha"; expect "::warning title=Post-merge NON PROUVE::"; expect "POST_MERGE=BLOCKED"; grep -q 'app_test_BLOCKED_no_revert' "$GITHUB_STEP_SUMMARY"
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY
# Un arret sans decision fait echouer le job (sinon `alert` ne previent pas) ; un FAIL decide le laisse vert.
python3 -I - "$repo_root/.github/workflows/post-merge-verify.yaml" "$tmp" <<'PY'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
for job in ("verify", "verify-oke"):
    steps = [s["run"] for s in jobs[job]["steps"] if "post-merge-verify.sh" in s.get("run", "")]
    assert len(steps) == 1, job
    open(f"{sys.argv[2]}/step-{job}.sh", "w").write(steps[0])
PY
w="$tmp/wf"; mkdir -p "$w/scripts"
for s in ci-install-tools kubectl-ro; do echo 'exit 0' >"$w/scripts/$s.sh"; done
for job in verify verify-oke; do
  for case in crash:1 decided:0; do
    if [[ $case == crash:1 ]]; then echo 'exit 2' >"$w/scripts/post-merge-verify.sh"
    else echo 'echo decision=ESCALATE >>"$GITHUB_OUTPUT"; exit 1' >"$w/scripts/post-merge-verify.sh"; fi
    : >"$tmp/wf-output"; rc=0
    out=$(cd "$w" && GITHUB_OUTPUT="$tmp/wf-output" GITHUB_EVENT_NAME=push GITHUB_SHA=x EVENT_BEFORE=y RUNNER_TEMP="$tmp" bash -e "$tmp/step-$job.sh" 2>&1) || rc=$?
    [[ $rc == "${case#*:}" ]] || { echo "FAIL: $job $case rc=$rc"; echo "$out"; exit 1; }
  done
done

# --- OKE (PLT-407): argocd-app.oracle-a1.yaml -> app-<name>, cluster=oracle-a1, checked on oracle-a1, never reverted
echo o1 >>k8s/applications/tools/okeapp/d.yaml; oke=$(commit "feat(tools): okeapp")
out=$(bash scripts/post-merge-affected.sh "$oke"); expect "AFFECTED_APP name=okeapp namespace=okeapp argo=app-okeapp stateful=no cluster=oracle-a1"; refute "apps-tools"
rm -f "$tmp/vrev.log" "$tmp/just.log"
FX_VREV_LOG="$tmp/vrev.log" FX_JUST_LOG="$tmp/just.log" FX_APPTEST=PASS run 0 --dry-run "$oke"; expect "DECISION=NONE"; expect "CHECK revision cluster=oracle-a1 app=okeapp argo=app-okeapp"
grep -q -- 'app-okeapp .* --cluster oracle-a1' "$tmp/vrev.log" || { echo "FAIL: verify-revision not called with --cluster oracle-a1"; cat "$tmp/vrev.log"; exit 1; }
grep -q -- 'app-test okeapp okeapp --phase runtime --cluster oracle-a1' "$tmp/just.log" || { echo "FAIL: app-test not called with --cluster oracle-a1"; cat "$tmp/just.log"; exit 1; }
# --only-cluster (PLT-407): each cluster's runner verifies its own apps only
FX_VREV_LOG="$tmp/vrev2.log" FX_APPTEST=PASS run 0 --dry-run --only-cluster oracle-a1 "$oke"; expect "ONLY_CLUSTER=oracle-a1 apps=1"; expect "CHECK revision cluster=oracle-a1"
FX_VREV_LOG="$tmp/vrev3.log" FX_APPTEST=FAIL FX_DEPLOY=FAIL run 0 --dry-run --only-cluster homelab "$oke"; expect "ONLY_CLUSTER=homelab apps=0"; expect "DECISION=NONE"; expect "no_app_touched"; refute "CHECK revision"
[[ ! -s "$tmp/vrev3.log" ]] || { echo "FAIL: homelab runner called verify-revision for an OKE app"; cat "$tmp/vrev3.log"; exit 1; }
run 2 --only-cluster mars "$oke"; expect "--only-cluster"
# a broken OKE deployment is a NOTIFY, never a revert PR (no auto-revert there)
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$oke"; expect "DECISION=NOTIFY"; expect "oke_notify_only_no_revert"; expect "oke=yes"; refute "DRY_RUN git switch"; refute "DECISION=REVERT"
FX_REV=timeout FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$oke"; expect "revision_not_proven"
# homelab still reverts in the same harness (behaviour unchanged)
echo h1 >>k8s/applications/business/ledger/d.yaml; g=$(commit "fix(business): ledger again")
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$g"; expect "DECISION=REVERT"; expect "oke=no"
rm -f "$tmp/just.log"; FX_JUST_LOG="$tmp/just.log" FX_APPTEST=PASS run 0 --dry-run "$g"
grep -q -- '--cluster homelab' "$tmp/just.log" || { echo "FAIL: homelab app-test lost --cluster homelab"; exit 1; }
# The decision is exported to the step output file, sandboxed: the CI step that plays this
# test keeps its own output file untouched (PLT-631).
grep -q '^decision=' "$tmp/github-output" || { echo "FAIL: decision not exported to the sandbox step output"; exit 1; }
# PLT-694: every job that reads the revert bot key is in the environment limited to main, and no other job is.
jobs_with() { awk -v want="$1" '/^jobs:/ {in_jobs=1; next} in_jobs && /^  [a-z-]+:$/ {job=$1} in_jobs && index($0, want) && $0 !~ /^ *#/ {print job}' \
  "$repo_root/.github/workflows/post-merge-verify.yaml" | tr -d ':' | tr '\n' ' '; }
[[ $(jobs_with 'secrets.REVERT_BOT_PRIVATE_KEY') == "revert merge-revert " && $(jobs_with 'environment: post-merge-revert') == "revert merge-revert " ]] \
  || { echo "FAIL: revert bot key outside the environment: key=[$(jobs_with 'secrets.REVERT_BOT_PRIVATE_KEY')] env=[$(jobs_with 'environment: post-merge-revert')]"; exit 1; }
# ntfy URL during an API outage: the read is retried and bounded, a refusal is final, the URL is never printed.
mkdir -p "$tmp/nbin" "$tmp/sa"; echo t >"$tmp/sa/token"; echo c >"$tmp/sa/ca.crt"
cat >"$tmp/nbin/kubectl" <<'SH'
#!/usr/bin/env bash
echo x >>"$FX_READS"
(( $(wc -l <"$FX_READS") > ${FX_READ_FAILS:-0} )) || { echo "${FX_READ_ERR:-dial tcp: i/o timeout}" >&2; exit 1; }
printf 'https://ntfy.example/secret-topic' | base64
SH
printf '#!/usr/bin/env bash\ncat >/dev/null; printf 200\n' >"$tmp/nbin/curl"; chmod +x "$tmp/nbin"/*
notify() { # want_exit want_reads
  : >"$tmp/reads"; set +e
  out=$(PATH="$tmp/nbin:$PATH" FX_READS="$tmp/reads" KUBECTL_RO_IN_CLUSTER=1 KUBECTL_RO_SA_DIR="$tmp/sa" bash "$repo_root/scripts/post-merge-notify.sh" t high m 2>&1); got=$?
  set -e; reads=$(wc -l <"$tmp/reads")
  [[ $got -eq $1 ]] || { echo "FAIL: notify exit $got, want $1"; echo "$out"; exit 1; }
  (( reads >= $2 )) || { echo "FAIL: $reads reads of the ntfy URL, want $2"; exit 1; }
  refute "secret-topic"
}
export PM_NTFY_RETRY_DELAY=0.3
FX_READ_FAILS=2 notify 0 3; expect "NOTIFY=SENT"
# borne en secondes entieres : 1 laissait parfois une seule lecture
PM_NTFY_MAX_WAIT=3 FX_READ_FAILS=999 notify 2 2; expect "ntfy_secret_unreadable"
FX_READ_FAILS=999 FX_READ_ERR='Error from server (Forbidden)' notify 2 1
[[ $reads -eq 1 ]] || { echo "FAIL: a refused read was retried"; exit 1; }
# --- platform domain: verified, never reverted
echo p >>k8s/applications/platform/plat/d.yaml; plat=$(commit "feat(platform): plat")
out=$(bash scripts/post-merge-affected.sh "$plat"); expect "AFFECTED_APP name=plat namespace=plat argo=app-plat stateful=no cluster=homelab platform=yes"
FX_APPTEST=PASS run 0 --dry-run "$plat"; expect "DECISION=NONE"; expect "POST_MERGE=PASS"; expect "NEIGHBOURS=PASS"
FX_APPTEST=PASS run 0 --dry-run --only-cluster homelab "$plat"; expect "ONLY_CLUSTER=homelab apps=1"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 0 --dry-run "$plat"; expect "DECISION=NOTIFY"; expect "platform_notify_only_no_revert"; refute "DRY_RUN git switch"
echo m >>k8s/applications/platform/plat/d.yaml; echo m >>k8s/applications/tools/it-tools/d.yaml; both=$(commit "fix: plat and it-tools")
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run "$both"; expect "DECISION=ESCALATE"; expect "platform=mixed"; expect "commit_touches_platform_and_apps_no_revert"; refute "DRY_RUN git switch"
# PLT-1094 : PM_PLATFORM compte les apps du commit avant le filtre --only-cluster : une app platform d'un
# autre cluster (oracle-a1) et une app ordinaire du homelab en panne restent un cas mixte => ESCALATE, jamais REVERT.
echo m >>k8s/applications/platform/platoke/d.yaml; echo m >>k8s/applications/tools/it-tools/d.yaml; mixc=$(commit "fix: platoke and it-tools")
out=$(bash scripts/post-merge-affected.sh "$mixc"); expect "AFFECTED_APP name=platoke namespace=platoke argo=app-platoke stateful=no cluster=oracle-a1 platform=yes"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run --only-cluster homelab "$mixc"
expect "ONLY_CLUSTER=homelab apps=1"; expect "DECISION=ESCALATE"; expect "platform=mixed"; expect "commit_touches_platform_and_apps_no_revert"; refute "DECISION=REVERT"; refute "DRY_RUN git switch"
# PLT-1095 : sens inverse du cas mixte — le commit touche une app platform du homelab (plat) et une app
# ordinaire d'OKE (okeapp), le run tourne avec --only-cluster homelab : aucun retour arriere automatique.
# En panne de deploiement => ESCALATE ; en echec d'app-test sans panne => NOTIFY golden_path_fail_no_revert.
echo n >>k8s/applications/platform/plat/d.yaml; echo n >>k8s/applications/tools/okeapp/d.yaml; mixo=$(commit "fix: plat and okeapp")
out=$(bash scripts/post-merge-affected.sh "$mixo")
expect "AFFECTED_APP name=plat namespace=plat argo=app-plat stateful=no cluster=homelab platform=yes"
expect "AFFECTED_APP name=okeapp namespace=okeapp argo=app-okeapp stateful=no cluster=oracle-a1"
FX_DEPLOY=FAIL FX_APPTEST=FAIL run 1 --dry-run --only-cluster homelab "$mixo"
expect "ONLY_CLUSTER=homelab apps=1"; expect "DECISION=ESCALATE"; expect "platform=mixed"; expect "commit_touches_platform_and_apps_no_revert"
refute "DECISION=NOTIFY"; refute "DECISION=REVERT"; refute "DRY_RUN git switch"
FX_DEPLOY=PASS FX_APPTEST=FAIL run 0 --dry-run --only-cluster homelab "$mixo"
expect "ONLY_CLUSTER=homelab apps=1"; expect "DECISION=NOTIFY"; expect "golden_path_fail_no_revert"
refute "DECISION=REVERT"; refute "DECISION=ESCALATE"; refute "DRY_RUN git switch"
# --- neighbours: NOTIFY at most; a silent or empty Prometheus is NOT_PROVEN, never PASS
rm -f "$tmp/prom.log"
FX_PROM_LOG="$tmp/prom.log" FX_PROM_ITEMS=',{"metric":{"name":"other"}},{"metric":{"namespace":"db"}},{"metric":{"name":"app-plat"}}' run 0 --dry-run "$plat"
expect "NEIGHBOURS=DEGRADED items=app:other,cnpg:db"; expect "DECISION=NOTIFY"; expect "neighbours_degraded"; expect "POST_MERGE=BLOCKED"
grep -qE '^/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query\?query=([A-Za-z0-9._~-]|%[2-7][0-9A-F])+$' "$tmp/prom.log" \
  || { echo "FAIL: query path not accepted by kubectl-ro"; cat "$tmp/prom.log"; exit 1; }
enc=$(head -1 "$tmp/prom.log"); enc=${enc#*query=}; query=$(printf '%b' "${enc//%/\\x}")
up='cnpg_collector_up{namespace!~"pr-.*"}'; [[ $query == *"($up == 0 unless $up @ "*" == 0)"* ]] || { echo "FAIL: CNPG already down is not excluded"; echo "$query"; exit 1; }
for p in down empty; do
  FX_PROM=$p run 0 --dry-run "$plat"; expect "NEIGHBOURS=NOT_PROVEN"; expect "neighbours_not_proven"; refute "POST_MERGE=PASS"; refute "DECISION=REVERT"
done
run 0 --dry-run "$s3"; expect "SUMMARY rien verifie"; expect "POST_MERGE=NOT_TESTED"
# --- deployed app behind Cloudflare Access: no ntfy, never PASS; anything else still notifies
acc='CHECK oidc BLOCKED ACCESS protege, app non sondee'
export FX_APPTEST=BLOCKED FX_DEPLOY=PASS FX_CHECKS="$acc"
run 0 --dry-run "$plat"; expect "DECISION=NONE"; expect "deployed_access_protected"; expect "POST_MERGE=DEPLOYED_NOT_PROBED"; refute "POST_MERGE=PASS"; refute "NOTIFY="
FX_CHECKS="$acc\nCHECK backup BLOCKED x" run 0 --dry-run "$plat"; expect "DECISION=NOTIFY"; refute "deployed_access_protected"
FX_DEPLOY=UNKNOWN run 0 --dry-run "$plat"; expect "DECISION=NOTIFY"; refute "deployed_access_protected"
FX_PROM_ITEMS=',{"metric":{"name":"other"}}' run 0 --dry-run "$plat"; expect "DECISION=NOTIFY"; expect "neighbours_degraded"; expect "POST_MERGE=BLOCKED"
unset FX_APPTEST FX_DEPLOY FX_CHECKS
echo "post-merge verify test: PASS"
