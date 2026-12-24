#!/usr/bin/env bash
# PLT-942 : le janitor de PVC orphelins Optio ne supprime que l'orphelin propre.
# kubectl est un faux (états JSON dans un répertoire temporaire) : aucun accès au cluster.
# Cas : orphelin propre (supprimé) ; orphelin avec travail non poussé, sans verdict, trop récent,
# monté par un pod, StatefulSet recréé entre le scan et la suppression (tous conservés) ; volume
# d'un StatefulSet vivant (conservé) ; simulation sans --apply (rien supprimé) ; aucun appel au quota ;
# pod de scan en Terminating ignoré ; lecture ou relecture des pods en échec (rien supprimé) ; volumes
# inattendus, dernier usage récent ou inconnu ; scan des deux volumes en liste fermée, sur de vrais dépôts git.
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
      '{metadata:{name:$n,creationTimestamp:$d,labels:{"app.kubernetes.io/instance":$i,"managed-by":"optio"}},spec:{volumeName:"pv-\($n)"}}'
  done
}
{
  pvc "$clean" "$old"; pvc "$dirty" "$old"; pvc "$fresh" "$young"; pvc "$back" "$old"
  pvc "$used" "$old"; pvc "$live" "$old"; pvc "$blind" "$old"
} | jq -s '{items: .}' >"$work/pvc.json"
# Volumes Longhorn : libérés par leur dernier pod à la date de création du PVC.
jq '{items: [.items[] | {metadata: {name: .spec.volumeName}, status: {kubernetesStatus: {lastPodRefAt: .metadata.creationTimestamp}}}]}' \
  "$work/pvc.json" >"$work/longhorn.json"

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
  "get volumes.longhorn.io") cat "$FIX/longhorn.json" ;;
  "get statefulset")
    n=$(( $(cat "$FIX/sts.count" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FIX/sts.count"
    if [ "$n" -ge 2 ]; then cat "$FIX/sts-after.json"; else cat "$FIX/sts.json"; fi ;;
  "get pods")
    [ ! -e "$FIX/pods.fail" ] || exit 1
    # Après le scan de l'orphelin propre : relecture en échec, ou pod apparu.
    if [ -e "$FIX/scanned" ]; then
      [ ! -e "$FIX/pods.fail-after" ] || exit 1
      if [ -e "$FIX/pods-after.json" ]; then cat "$FIX/pods-after.json"; exit 0; fi
    fi
    cat "$FIX/pods.json" ;;
  "delete pvc") echo "$*" >>"$FIX/deleted.log" ;;
  *) echo "appel inattendu: $*" >>"$FIX/unexpected.log" ;;
esac
EOF
chmod +x "$work/bin/kubectl"

cat >"$work/scan" <<'EOF'
#!/usr/bin/env bash
# Faux scan : verdict lu dans $FIX/scan-<sts>, rien si absent.
case "$1" in *aaaaaaaa*) touch "$FIX/scanned" ;; esac
echo "$1" >>"$FIX/scans.log"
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
  rm -f "$work/sts.count" "$work/deleted.log" "$work/calls.log" "$work/unexpected.log" "$work/scanned" "$work/scans.log"
  KUBECTL="$work/bin/kubectl" ORPHAN_SCAN_CMD="$work/scan" NOW_EPOCH="$now" MIN_AGE_HOURS=48 bash "$janitor" "$@"
}
expect() { grep -qxF -- "$1" <<<"$out" || fail "sortie sans « $1 » :
$out"; }

# 1. Simulation : rien n'est supprimé, l'orphelin propre est seul annoncé.
out="$(run)"
expect "ORPHAN_PVC=WOULD_DELETE sts=$clean reason=clean_orphan"
expect "ORPHAN_JANITOR=PASS deleted=1 skipped=5 mode=dry-run"
[[ "$(tail -n 1 <<<"$out")" =~ ^ORPHAN_SCRIPTS=([0-9a-f]{40}(\+modifié)?|inconnu)$ ]] || fail "version des scripts absente : $out"
expect "ORPHAN_PVC=SKIP sts=$dirty reason=unpushed_work_or_unreadable(SCAN=BLOCKED reason=unpushed=0a7a456a dirty=0a7a456a)"
expect "ORPHAN_PVC=SKIP sts=$fresh reason=too_recent"
expect "ORPHAN_PVC=SKIP sts=$back reason=statefulset_recreated"
expect "ORPHAN_PVC=SKIP sts=$used reason=mounted_by_pod"
expect "ORPHAN_PVC=SKIP sts=$blind reason=unpushed_work_or_unreadable(no_verdict)"
[[ ! -e "$work/deleted.log" ]] || fail "la simulation a supprimé"
out="$(run "$dirty")"
expect "ORPHAN_JANITOR=PASS deleted=0 skipped=1 mode=dry-run"
[[ "$(cat "$work/scans.log")" == "$dirty" ]] || fail "simulation d'une instance : autre scan"

# 2. --apply <sts> : seule l'instance nommée est scannée et supprimée, ses deux PVC. Un second orphelin
# propre ($back, dont le StatefulSet ne revient pas ici) reste.
cp "$work/sts-after.json" "$work/sts-after.bak"; cp "$work/sts.json" "$work/sts-after.json"
out="$(run)"
expect "ORPHAN_PVC=WOULD_DELETE sts=$back reason=clean_orphan"
out="$(run --apply "$clean")"
mv "$work/sts-after.bak" "$work/sts-after.json"
expect "ORPHAN_PVC=DELETED sts=$clean reason=clean_orphan"
expect "ORPHAN_JANITOR=PASS deleted=1 skipped=0 mode=apply"
[[ "$(cat "$work/scans.log")" == "$clean" ]] || fail "--apply a scanné une autre instance"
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

# 4. Nom absent, invalide, inconnu ou non orphelin : refusé avant tout scan, rien n'est supprimé.
refused() { # refused <raison> <arguments…>
  local reason="$1"; shift
  if out="$(run "$@" 2>&1)"; then fail "accepté : $*"; fi
  [[ "$out" == "ORPHAN_JANITOR=FAIL reason=$reason"* ]] || fail "refus « $reason » attendu pour « $* » : $out"
  [[ ! -e "$work/scans.log" && ! -e "$work/deleted.log" ]] || fail "scan ou suppression malgré le refus : $*"
}
refused missing_name --apply
refused bad_name --apply ""
refused bad_name --apply "${clean}0"
refused bad_name --apply "workspace-$clean-0"
refused bad_name --force
refused too_many_arguments --apply "$clean" "$back"
refused unknown_instance --apply optio-repo-999999999999999999999999
refused not_orphan --apply "$live"
refused not_orphan "$live"

# 5. Lecture des pods en échec : échec fermé, aucun volume supprimé.
touch "$work/pods.fail"
out="$(run --apply "$clean")"
rm -f "$work/pods.fail"
expect "ORPHAN_PVC=SKIP sts=$clean reason=pods_unreadable"
expect "ORPHAN_JANITOR=PASS deleted=0 skipped=1 mode=apply"
[[ ! -e "$work/deleted.log" ]] || fail "suppression malgré des pods illisibles : $(cat "$work/deleted.log")"

# 5 bis. Relecture en échec, ou pod apparu pendant le scan : rien n'est supprimé.
touch "$work/pods.fail-after"
out="$(run --apply "$clean")"
rm -f "$work/pods.fail-after"
expect "ORPHAN_PVC=SKIP sts=$clean reason=pods_unreadable_recheck"
jq --arg c "home-$clean-0" '.items += [{metadata:{name:"agent-1"}, spec:{volumes:[{persistentVolumeClaim:{claimName:$c}}]}}]' \
  "$work/pods.json" >"$work/pods-after.json"
out="$(run --apply "$clean")"
rm -f "$work/pods-after.json"
expect "ORPHAN_PVC=SKIP sts=$clean reason=mounted_by_pod_recheck"
[[ ! -e "$work/deleted.log" ]] || fail "suppression malgré un pod apparu : $(cat "$work/deleted.log")"

# 5 ter. Variantes de l'orphelin propre : chacune le fait garder.
kept() { # kept <raison> <fichier> <filtre jq> (variable $c : le StatefulSet propre)
  cp "$work/$2" "$work/$2.bak"
  jq --arg c "$clean" "$3" "$work/$2.bak" >"$work/$2"
  out="$(run --apply "$clean")"
  mv "$work/$2.bak" "$work/$2"
  expect "ORPHAN_PVC=SKIP sts=$clean reason=$1"
  if grep -qF "$clean" "$work/deleted.log" 2>/dev/null; then fail "supprimé malgré $1"; fi
}
# shellcheck disable=SC2016 # `\($c)` est lu par jq
{
kept unexpected_volumes pvc.json '.items += [.items[] | select(.metadata.name == "workspace-\($c)-0") | .metadata.name = "workspace-\($c)-1"]'
kept unexpected_volumes pvc.json 'del(.items[] | select(.metadata.name == "home-\($c)-0"))'
kept deletion_in_progress pvc.json '(.items[] | select(.metadata.name == "home-\($c)-0") | .metadata.deletionTimestamp) = "2026-12-19T14:00:00Z"'
# Vieux volume, mais libéré par son agent il y a moins de 48 h ; puis usage inconnu.
kept too_recent longhorn.json '(.items[] | select(.metadata.name == "pv-home-\($c)-0") | .status.kubernetesStatus.lastPodRefAt) = "2026-12-19T00:00:00Z"'
kept last_use_unknown longhorn.json '(.items[] | select(.metadata.name == "pv-home-\($c)-0") | .status.kubernetesStatus.lastPodRefAt) = ""'
kept last_use_unknown longhorn.json 'del(.items[] | select(.metadata.name == "pv-workspace-\($c)-0"))'
}

# 6. Scan : liste fermée. Faux kubectl qui exécute le script du pod en local, sur de vrais dépôts git.
scanner="$repo_root/scripts/optio/orphan-pvc-scan.sh"
command -v git >/dev/null 2>&1 || { echo "ORPHAN_JANITOR_TEST=BLOCKED missing_tool=git" >&2; exit 2; }
cat >"$work/bin/kubectl-scan" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  apply) cat >"$FIX/pod.yaml" ;;
  wait) [ ! -e "$FIX/wait.fail" ] ;;
  delete) ;;
  exec)
    [ ! -e "$FIX/exec.fail" ] || { echo "SCAN=CLEAN"; exit 1; }
    [ ! -e "$FIX/exec.stderr" ] || echo "erreur" >&2
    while [ "$#" -gt 0 ] && [ "$1" != "-c" ]; do shift; done
    exec sh "$@" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/kubectl-scan"
g() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }
wt() { # wt <chemin sous /workspace> <nom> : worktree déclaré, au format Optio (/workspace)
  g -C "$V/repo" worktree add -q "$V/$1" -b "$2" >/dev/null 2>&1
  echo "gitdir: /workspace/repo/.git/worktrees/${1##*/}" >"$V/$1/.git"
  echo "/workspace/$1/.git" >"$V/repo/.git/worktrees/${1##*/}/gitdir"
}
# Commit local, dans le dépôt principal ou un worktree.
commit() { g --git-dir="$1" --work-tree="$2" commit -q --allow-empty -m local; }
V="$work/v" HM="$work/hm"
fresh_volume() { # volume propre, tel qu'Optio le laisse : dépôt poussé, une tâche, une session, home recréable
  chmod -R u+rwx "$V" "$HM" 2>/dev/null || true
  rm -rf "$V" "$HM"; mkdir -p "$V/tasks" "$V/sessions" "$V/lost+found"
  touch "$V/.ready" "$V/.setup-complete" "$V/.task-t1.lock"
  g init -q "$V/repo"; printf 'node_modules/\n.env\nout/\n' >"$V/repo/.gitignore"
  g -C "$V/repo" add .gitignore; g -C "$V/repo" commit -q -m init
  g -C "$V/repo" remote add origin https://github.com/SmadjaPaul/kube-ops.git
  g -C "$V/repo" update-ref refs/remotes/origin/main HEAD
  wt tasks/t1 t1; wt sessions/s1 s1
  printf '.optio/\n.optio-run-token\n' >>"$V/repo/.git/info/exclude"
  mkdir -p "$V/tasks/t1/node_modules/x" "$V/tasks/t1/.optio"
  touch "$V/tasks/t1/node_modules/x/i.js" "$V/tasks/t1/.optio/task.md" "$V/tasks/t1/.optio-run-token"
  mkdir -p "$HM/.claude" "$HM/.local/bin" "$HM/.local/share/mise/x" "$HM/.npm/_cacache" "$HM/optio/runs"
  touch "$HM/.gitconfig" "$HM/.git-credentials" "$HM/.claude/settings.json" "$HM/.local/bin/gh" "$HM/.local/share/mise/x/jq" "$HM/.npm/_cacache/c"
  ln -s /home/agent/.local/share/mise/x/jq "$HM/.local/bin/jq"
}
scan() { KUBECTL="$work/bin/kubectl-scan" SCAN_WS="$V" SCAN_HOME="$HM" bash "$scanner" "$clean" | tail -n 1; }
scans=0
verdict() { # verdict <attendu> <cas>
  local got; got="$(scan)"
  [[ "$got" == "$1" ]] || fail "scan « $2 » : attendu « $1 », obtenu « $got »"
  scans=$((scans + 1))
}
blocks() { verdict "SCAN=BLOCKED reason=$1" "$2"; fresh_volume; }

fresh_volume
verdict "SCAN=CLEAN" "volume propre"
grep -qF "claimName: home-$clean-0, readOnly: true" "$work/pod.yaml" || fail "home non monté en lecture seule"

# Fichiers : modifiés, ignorés, masqués par la configuration ou l'index.
echo x >"$V/tasks/t1/f";                        blocks dirty=1 "worktree modifié"
echo x >"$V/repo/f";                            blocks dirty=1 "dépôt principal modifié"
echo x >"$V/sessions/s1/f";                     blocks dirty=1 "session modifiée"
chmod +x "$V/repo/.gitignore"; g -C "$V/repo" config core.fileMode false; blocks dirty=1 "mode modifié"
echo x >"$V/tasks/t1/.env";                     blocks ignored=1 "fichier ignoré"
g -C "$V/repo" config status.showUntrackedFiles no; echo x >"$V/tasks/t1/f"
blocks config_unknown=1,dirty=1 "showUntrackedFiles=no"
echo x >>"$V/tasks/t1/.gitignore"; g --git-dir="$V/repo/.git/worktrees/t1" --work-tree="$V/tasks/t1" update-index --assume-unchanged .gitignore
blocks hidden_index=1 "assume-unchanged"
if [[ "$(id -u)" != 0 ]]; then
  mkdir "$V/tasks/t1/d"; chmod 000 "$V/tasks/t1/d"
  [[ "$(scan)" == *dirty=1* ]] || fail "avertissement de git non bloquant"
  chmod 700 "$V/tasks/t1/d"; mkdir "$HM/.npm/d"; chmod 000 "$HM/.npm/d"
  [[ "$(scan)" == SCAN=BLOCKED* ]] || fail "dossier illisible de home non bloqué"
  fresh_volume; scans=$((scans + 2))
fi

# Commits : branche du dépôt principal, HEAD de worktree, étiquette, stash.
g -C "$V/repo" branch local "$(g -C "$V/repo" commit-tree -p HEAD -m l "HEAD^{tree}")"; blocks unpushed=1 "branche locale"
commit "$V/repo/.git/worktrees/t1" "$V/tasks/t1"; blocks unpushed=1 "commit d'un worktree"
g -C "$V/repo" checkout -q --detach; commit "$V/repo/.git" "$V/repo"; blocks unpushed=1 "HEAD détachée du dépôt principal"
g -C "$V/repo" tag local "$(g -C "$V/repo" commit-tree -m l "HEAD^{tree}")"; blocks unpushed=1 "étiquette locale"
g -C "$V/repo" remote add autre https://example.invalid/a.git
g -C "$V/repo" update-ref refs/remotes/autre/x "$(g -C "$V/repo" commit-tree -m l "HEAD^{tree}")"; blocks config_unknown=2,unpushed=1 "référence d'un autre dépôt distant"

# Origine et réglages git : une seule URL, du dépôt attendu ; ni pushurl, ni réécriture, ni filtre.
for url in /tmp/r https://github.com/autre/kube-ops https://github.com/SmadjaPaul/inconnu https://github.com/SmadjaPaul/content-factory https://jeton-test@github.com/SmadjaPaul/kube-ops; do
  g -C "$V/repo" remote set-url origin "$url"; blocks origin_unknown=1 "origine inattendue"
done
g -C "$V/repo" remote set-url origin https://github.com/SmadjaPaul/agent-harness # voisin du suivant dans la liste
g -C "$V/repo" remote set-url --add origin https://github.com/SmadjaPaul/website; blocks origin_unknown=1 "deux URL"
g -C "$V/repo" config remote.origin.fetch '+refs/heads/*:refs/remotes/autre/*'; blocks origin_unknown=1 "refspec inattendu"
g -C "$V/repo" remote set-url --push origin /tmp/r; blocks config_unknown=1 "pushurl"
g -C "$V/repo" config url./tmp/r.insteadOf https://github.com/; blocks config_unknown=1 "insteadOf"
g -C "$V/repo" config url./tmp/r.pushInsteadOf https://github.com/; blocks config_unknown=1 "pushInsteadOf"
g -C "$V/repo" config filter.x.clean cat; blocks config_unknown=1 "filtre clean"
g config --file "$HM/.gitconfig" url./tmp/r.insteadOf https://github.com/; blocks home_config=1 "insteadOf global"

# Opération git en cours, dépôt principal et worktree ; puis un vrai rebase --autostash arrêté.
for m in rebase-merge rebase-apply sequencer MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
  touch "$V/repo/.git/$m";              [[ "$(scan)" == *git_operation=1* ]] || fail "$m non bloqué"; rm "$V/repo/.git/$m"
  touch "$V/repo/.git/worktrees/t1/$m"; [[ "$(scan)" == *git_operation=1* ]] || fail "$m d'un worktree non bloqué"; rm "$V/repo/.git/worktrees/t1/$m"
  scans=$((scans + 2))
done
g -C "$V/repo" commit -q --allow-empty -m 2; echo y >"$V/repo/s"; g -C "$V/repo" add s; g -C "$V/repo" commit -q -m 3
g -C "$V/repo" update-ref refs/remotes/origin/main HEAD; echo z >"$V/repo/s"
g -C "$V/repo" rebase -q --force-rebase --autostash --exec false HEAD~1 >/dev/null 2>&1 || true
[[ -e "$V/repo/.git/rebase-merge/autostash" ]] || fail "rebase non arrêté"
[[ "$(scan)" == *git_operation=1* ]] || fail "rebase --autostash arrêté non bloqué"; fresh_volume; scans=$((scans + 1))

# Contenu posé dans .git, référence propre à un worktree, nom avec un retour à la ligne.
echo x >"$V/repo/.git/notes.txt"; blocks git_unknown=1 "fichier dans .git"
mkdir -p "$V/repo/.git/worktrees/t1/refs/worktree"
g -C "$V/repo" commit-tree -m l "HEAD^{tree}" >"$V/repo/.git/worktrees/t1/refs/worktree/x"; blocks worktree_refs=1 "refs/worktree"
mkdir "$V/tasks"$'\n'; echo x >"$V/tasks"$'\n'/f; [[ "$(scan)" == *odd_name=1* ]] || fail "retour à la ligne non bloqué"
rm -rf "$V/tasks"$'\n'; fresh_volume; scans=$((scans + 1))

# lost+found : toléré seulement à la racine, à root (ici : l'UID du test) et illisible.
if [[ "$(id -u)" != 0 ]]; then
  mkdir "$HM/lost+found"; chmod 000 "$V/lost+found" "$HM/lost+found"
  SCAN_LF_UID="$(id -u)" verdict "SCAN=CLEAN" "lost+found de root illisible"
  verdict "SCAN=BLOCKED reason=lost_found=2" "lost+found illisible, autre propriétaire"
  chmod 700 "$V/lost+found" "$HM/lost+found"; mkdir "$V/tasks/t1/node_modules/lost+found"; chmod 000 "$V/tasks/t1/node_modules/lost+found"
  [[ "$(SCAN_LF_UID="$(id -u)" scan)" == SCAN=BLOCKED* ]] || fail "lost+found hors racine toléré"
  chmod 700 "$V/tasks/t1/node_modules/lost+found"; fresh_volume; scans=$((scans + 1))
fi
echo x >"$V/lost+found/f"; blocks lost_found=1 "lost+found non vide"
echo x >"$V/repo/f"; g -C "$V/repo" stash push -q -u
got="$(scan)"; [[ "$got" =~ stash=1 ]] || fail "stash : $got"; fresh_volume; scans=$((scans + 1))

# Dépôts et dossiers inconnus.
mkdir "$V/tasks/x"; echo x >"$V/tasks/x/f";     blocks no_git=1 "dossier de tâche sans .git"
mkdir "$V/autre"; g init -q "$V/autre/r";       blocks unknown_clone=1,ws_unknown=1 "clone ailleurs"
g init -q "$V/tasks/t1/node_modules/r";         blocks unknown_clone=1 "clone dans un cache"
g init -q --bare "$V/tasks/t1/node_modules/b";  blocks unknown_clone=1 "dépôt nu dans un cache"
g init -q "$V/tasks/t1/node_modules/lost+found/r"; blocks unknown_clone=1 "clone sous un lost+found hors racine"
wt repo/out/n n; g -C "$V/repo" --git-dir="$V/repo/.git/worktrees/n" --work-tree="$V/repo/out/n" checkout -q --detach
commit "$V/repo/.git/worktrees/n" "$V/repo/out/n"
got="$(scan)"; [[ "$got" =~ unpushed=1 ]] || fail "worktree imbriqué : $got"; fresh_volume; scans=$((scans + 1))
mkdir "$V/repo/.git/worktrees/z"; echo /tmp/z/.git >"$V/repo/.git/worktrees/z/gitdir"
[[ "$(scan)" == *worktree_missing=1* ]] || fail "worktree déclaré hors du volume non bloqué"; fresh_volume; scans=$((scans + 1))
rm -rf "$V/sessions/s1";                        blocks worktree_missing=1 "worktree déclaré absent"
echo x >"$V/.ready";                            blocks ws_unknown=1 "marqueur non vide"
mkdir -p "$V/repo/.git/modules/m";              blocks submodules=1 "sous-modules"
echo "gitdir: /workspace/repo/.git/worktrees/absent" >"$V/tasks/t1/.git"; blocks unknown_clone=1 "worktree mal déclaré"
echo x >"$V/repo/.git/worktrees/t1/HEAD"
got="$(scan)"; [[ "$got" =~ git_failed= ]] || fail "git en échec : $got"; fresh_volume; scans=$((scans + 1))
rm -rf "$V/repo"
got="$(scan)"; [[ "$got" =~ no_main_repo=1 ]] || fail "dépôt principal absent : $got"; fresh_volume; scans=$((scans + 1))

# Home : clone, fichier inconnu, script posé dans un dossier connu, sortie d'exécution non lue.
g init -q "$HM/.npm/r";                         blocks home_clone=1 "clone dans home"
g init -q --bare "$HM/.npm/b";                  blocks home_clone=1 "dépôt nu dans un cache de home"
echo x >"$HM/secret-nom";                       blocks home_unknown=1 "fichier inconnu de home"
ln -s /workspace/x "$HM/.local/bin/lien";        blocks home_unknown=1 "lien inconnu de home"
echo x >"$HM/.local/bin/outil";                 blocks home_unknown=1 "script inconnu de home"
mkdir "$HM/optio/runs/r"; echo x >"$HM/optio/runs/r/output.ndjson"; blocks home_unknown=1 "sortie d'exécution"
rm -rf "$HM"
got="$(scan)"; [[ "$got" =~ home_unreadable=1 ]] || fail "home absent : $got"; fresh_volume; scans=$((scans + 1))

touch "$work/wait.fail"; blocks pod_not_ready "pod non prêt"; rm -f "$work/wait.fail"
touch "$work/exec.fail"; blocks exec_failed "exec en échec"; rm -f "$work/exec.fail"
touch "$work/exec.stderr"; blocks unexpected_output "sortie d'erreur du script"; rm -f "$work/exec.stderr"

echo "ORPHAN_JANITOR_TEST=PASS scans=$scans"
