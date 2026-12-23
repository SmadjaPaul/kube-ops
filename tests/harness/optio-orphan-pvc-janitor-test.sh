#!/usr/bin/env bash
# PLT-942 : le janitor de PVC orphelins Optio ne supprime que l'orphelin propre.
# kubectl est un faux (états JSON dans un répertoire temporaire) : aucun accès au cluster.
# Cas : orphelin propre (supprimé) ; orphelin avec travail non poussé, sans verdict, trop récent,
# monté par un pod, StatefulSet recréé entre le scan et la suppression (tous conservés) ; volume
# d'un StatefulSet vivant (conservé) ; simulation sans --apply (rien supprimé) ; aucun appel au quota ;
# pod de scan en Terminating ignoré ; lecture des pods en échec (rien supprimé) ; scan fermé à l'échec
# (dépôt principal absent, git en échec, `kubectl exec` en échec) et sur un `git stash`, avec de vrais dépôts git.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
janitor="$repo_root/scripts/optio/orphan-pvc-janitor.sh"
command -v jq >/dev/null 2>&1 || { echo "ORPHAN_JANITOR_TEST=BLOCKED missing_tool=jq" >&2; exit 2; }
fail() { echo "ORPHAN_JANITOR_TEST=FAIL $*" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/orphan-janitor.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
export FIX="$work"

now=1797693300 # 2026-12-19, fixé : le test ne dépend pas de l'horloge
old='2026-12-12T23:04:06Z'
young='2026-12-19T14:30:00Z'

clean=optio-repo-aaaaaaaaaaaaaaaaaaaaaaaa
dirty=optio-repo-bbbbbbbbbbbbbbbbbbbbbbbb
fresh=optio-repo-cccccccccccccccccccccccc
back=optio-repo-dddddddddddddddddddddddd
used=optio-repo-eeeeeeeeeeeeeeeeeeeeeeee
live=optio-repo-ffffffffffffffffffffffff
blind=optio-repo-111111111111111111111111

pvc() { # sts date -> deux PVC (home, workspace)
  for kind in home workspace; do
    jq -n --arg n "$kind-$1-0" --arg i "$1" --arg d "$2" \
      '{metadata:{name:$n,creationTimestamp:$d,labels:{"app.kubernetes.io/instance":$i,"managed-by":"optio"}}}'
  done
}
{
  pvc "$clean" "$old"; pvc "$dirty" "$old"; pvc "$fresh" "$young"; pvc "$back" "$old"
  pvc "$used" "$old"; pvc "$live" "$old"; pvc "$blind" "$old"
} | jq -s '{items: .}' >"$work/pvc.json"

sts_json() { jq -n --argjson names "$(printf '%s\n' "$@" | jq -R . | jq -s .)" '{items: [$names[] | {metadata:{name:.}}]}'; }
sts_json "$live" >"$work/sts.json"
sts_json "$live" "$back" >"$work/sts-after.json" # StatefulSet recréé à partir du 2e appel
# Un pod d'agent monte $used ; le pod de scan de $clean, en Terminating, ne compte pas.
jq -n --arg c "workspace-$used-0" --arg s "workspace-$clean-0" --arg p "orphan-scan-${clean#optio-repo-}" '{items:[
  {metadata:{name:"agent-0"}, spec:{volumes:[{persistentVolumeClaim:{claimName:$c}}]}},
  {metadata:{name:$p, labels:{app:"orphan-pvc-scan"}, deletionTimestamp:"2026-12-19T14:00:00Z"},
   spec:{volumes:[{persistentVolumeClaim:{claimName:$s, readOnly:true}}]}}]}' >"$work/pods.json"

cat >"$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# Faux kubectl : lit $FIX, journalise tout appel qui modifie.
echo "$*" >>"$FIX/calls.log"
case "$1 $2" in
  "get pvc") cat "$FIX/pvc.json" ;;
  "get statefulset")
    n=$(( $(cat "$FIX/sts.count" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FIX/sts.count"
    if [ "$n" -ge 2 ]; then cat "$FIX/sts-after.json"; else cat "$FIX/sts.json"; fi ;;
  "get pods") [ ! -e "$FIX/pods.fail" ] || exit 1; cat "$FIX/pods.json" ;;
  "delete pvc") echo "$*" >>"$FIX/deleted.log" ;;
  *) echo "appel inattendu: $*" >>"$FIX/unexpected.log" ;;
esac
EOF
chmod +x "$work/bin/kubectl"

cat >"$work/scan" <<'EOF'
#!/usr/bin/env bash
# Faux scan : verdict lu dans $FIX/scan-<sts>, rien si absent.
[ -f "$FIX/scan-$1" ] && cat "$FIX/scan-$1"
exit 0
EOF
chmod +x "$work/scan"
echo "SCAN=CLEAN" >"$work/scan-$clean"
echo "SCAN=BLOCKED reason=unpushed=0a7a456a dirty=0a7a456a" >"$work/scan-$dirty"
echo "SCAN=CLEAN" >"$work/scan-$back"
echo "SCAN=CLEAN" >"$work/scan-$used"
echo "SCAN=CLEAN" >"$work/scan-$fresh"
# $blind : pas de fichier, donc aucun verdict

run() {
  rm -f "$work/sts.count" "$work/deleted.log" "$work/calls.log" "$work/unexpected.log"
  KUBECTL="$work/bin/kubectl" ORPHAN_SCAN_CMD="$work/scan" NOW_EPOCH="$now" MIN_AGE_HOURS=48 bash "$janitor" "$@"
}
expect() { grep -qF -- "$1" <<<"$out" || fail "sortie sans « $1 » :
$out"; }

# 1. Simulation : rien n'est supprimé, l'orphelin propre est seul annoncé.
out="$(run)"
expect "ORPHAN_PVC=WOULD_DELETE sts=$clean"
expect "ORPHAN_JANITOR=PASS deleted=1 skipped=5 mode=dry-run"
[[ ! -e "$work/deleted.log" ]] || fail "la simulation a supprimé"

# 2. --apply : seul l'orphelin propre est supprimé, ses deux PVC.
out="$(run --apply)"
expect "ORPHAN_PVC=DELETED sts=$clean"
expect "ORPHAN_PVC=SKIP sts=$dirty reason=unpushed_work_or_unreadable(SCAN=BLOCKED reason=unpushed=0a7a456a dirty=0a7a456a)"
expect "ORPHAN_PVC=SKIP sts=$fresh reason=too_recent"
expect "ORPHAN_PVC=SKIP sts=$back reason=statefulset_recreated"
expect "ORPHAN_PVC=SKIP sts=$used reason=mounted_by_pod"
expect "ORPHAN_PVC=SKIP sts=$blind reason=unpushed_work_or_unreadable(no_verdict)"
expect "mode=apply"
[[ "$(wc -l <"$work/deleted.log" | tr -d ' ')" == 1 ]] || fail "plus d'une suppression : $(cat "$work/deleted.log")"
grep -qF "delete pvc -n optio home-$clean-0 workspace-$clean-0 --wait=false" "$work/deleted.log" || fail "mauvaise suppression : $(cat "$work/deleted.log")"
for protected in "$dirty" "$fresh" "$back" "$used" "$live" "$blind"; do
  if grep -qF "$protected" "$work/deleted.log"; then fail "volume protégé supprimé : $protected"; fi
done

# 3. Le volume d'un StatefulSet vivant n'est jamais cité ; le quota n'est jamais lu ni modifié.
if grep -qF "sts=$live" <<<"$out"; then fail "volume vivant cité"; fi
if grep -qi quota "$work/calls.log"; then fail "appel au quota : $(cat "$work/calls.log")"; fi
[[ ! -e "$work/unexpected.log" ]] || fail "appel inattendu : $(cat "$work/unexpected.log")"
code_only="$(grep -v '^[[:space:]]*#' "$janitor")"
if grep -qi 'quota' <<<"$code_only"; then fail "le janitor référence un ResourceQuota"; fi

# 4. Argument inconnu : refusé.
if KUBECTL="$work/bin/kubectl" bash "$janitor" --force >/dev/null 2>&1; then fail "argument inconnu accepté"; fi

# 5. Lecture des pods en échec : échec fermé, aucun volume supprimé.
touch "$work/pods.fail"
out="$(run --apply)"
rm -f "$work/pods.fail"
for s in "$clean" "$dirty" "$back" "$used" "$blind"; do expect "ORPHAN_PVC=SKIP sts=$s reason=pods_unreadable"; done
expect "ORPHAN_JANITOR=PASS deleted=0 skipped=6 mode=apply"
[[ ! -e "$work/deleted.log" ]] || fail "suppression malgré des pods illisibles : $(cat "$work/deleted.log")"

# 6. Scan : fermé à l'échec. Faux kubectl qui exécute le script du pod en local, /ws réécrit vers $WS.
scanner="$repo_root/scripts/optio/orphan-pvc-scan.sh"
command -v git >/dev/null 2>&1 || { echo "ORPHAN_JANITOR_TEST=BLOCKED missing_tool=git" >&2; exit 2; }
cat >"$work/bin/kubectl-scan" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  apply) cat >/dev/null ;;
  wait | delete) ;;
  exec)
    [ ! -e "$FIX/exec.fail" ] || { echo "SCAN=CLEAN"; exit 1; }
    while [ "$#" -gt 0 ] && [ "$1" != "-c" ]; do shift; done
    script="${2//\/ws\//$WS/}"
    exec sh -c "$script" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/kubectl-scan"
g() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }
mkws() { # $1 = répertoire : dépôt principal poussé + un worktree propre, au format Optio (/workspace)
  mkdir -p "$1/tasks"
  g init -q "$1/repo" && g -C "$1/repo" commit -q --allow-empty -m init
  g -C "$1/repo" update-ref refs/remotes/origin/main HEAD
  g -C "$1/repo" worktree add -q "$1/tasks/t1" -b t1 >/dev/null 2>&1
  echo "gitdir: /workspace/repo/.git/worktrees/t1" >"$1/tasks/t1/.git"
}
scan() { KUBECTL="$work/bin/kubectl-scan" WS="$1" bash "$scanner" "$clean" | tail -n 1; }

mkws "$work/ws-ok"
[[ "$(scan "$work/ws-ok")" == "SCAN=CLEAN" ]] || fail "volume propre non CLEAN : $(scan "$work/ws-ok")"

mkws "$work/ws-dirty"; echo x >"$work/ws-dirty/tasks/t1/f"
[[ "$(scan "$work/ws-dirty")" == "SCAN=BLOCKED reason=dirty=t1" ]] || fail "worktree modifié : $(scan "$work/ws-dirty")"

mkdir -p "$work/ws-empty/tasks"
[[ "$(scan "$work/ws-empty")" == "SCAN=BLOCKED reason=no_main_repo" ]] || fail "dépôt principal absent : $(scan "$work/ws-empty")"

mkws "$work/ws-broken"; echo "gitdir: /workspace/repo/.git/worktrees/absent" >"$work/ws-broken/tasks/t1/.git"
[[ "$(scan "$work/ws-broken")" == "SCAN=BLOCKED reason=git_failed=t1" ]] || fail "git en échec : $(scan "$work/ws-broken")"

mkws "$work/ws-stash"; echo x >"$work/ws-stash/repo/f"; g -C "$work/ws-stash/repo" stash push -q -u
[[ "$(scan "$work/ws-stash")" == "SCAN=BLOCKED reason=main_stash" ]] || fail "travail remisé : $(scan "$work/ws-stash")"

touch "$work/exec.fail"
[[ "$(scan "$work/ws-ok")" == "SCAN=BLOCKED reason=exec_failed" ]] || fail "exec en échec : $(scan "$work/ws-ok")"
rm -f "$work/exec.fail"

echo "ORPHAN_JANITOR_TEST=PASS cas=15 propre=supprimé non_poussé=gardé sans_verdict=gardé récent=gardé monté=gardé recréé=gardé vivant=gardé scan_terminating=ignoré pods_illisibles=gardé scan_propre=CLEAN scan_modifié=BLOCKED scan_sans_depot=BLOCKED scan_git_echec=BLOCKED scan_remise=BLOCKED scan_exec_echec=BLOCKED"
