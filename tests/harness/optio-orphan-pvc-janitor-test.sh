#!/usr/bin/env bash
# PLT-942 : le janitor de PVC orphelins Optio ne supprime que l'orphelin propre.
# kubectl est un faux (états JSON dans un répertoire temporaire) : aucun accès au cluster.
# Cas : orphelin propre (supprimé) ; orphelin avec travail non poussé, sans verdict, trop récent,
# monté par un pod, StatefulSet recréé entre le scan et la suppression (tous conservés) ; volume
# d'un StatefulSet vivant (conservé) ; simulation sans --apply (rien supprimé) ; aucun appel au quota ;
# pod de scan en Terminating ignoré ; lecture ou relecture des pods en échec ; volumes inattendus, dernier usage
# récent ou inconnu ; scan des deux volumes : le travail Git bloque, le reste est annoncé.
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

# Copie du janitor à côté d'un faux scan, et horloge fixe : `--apply` refuse toute variable de remplacement.
mkdir "$work/s"; cp "$janitor" "$repo_root/scripts/optio/pi-release.json" "$work/s/"
printf '#!/bin/sh\necho %s\n' "$now" >"$work/bin/date"; chmod +x "$work/bin/date"
cat >"$work/s/orphan-pvc-scan.sh" <<'EOF'
#!/usr/bin/env bash
# Faux scan : verdict lu dans $FIX/scan-<sts>, rien si absent.
case "$1" in *aaaaaaaa*) touch "$FIX/scanned" ;; esac
echo "$1" >>"$FIX/scans.log"
[ -f "$FIX/scan-$1" ] && cat "$FIX/scan-$1"
exit 0
EOF
chmod +x "$work/s/orphan-pvc-scan.sh"
printf 'LOSES=home/.npm:1:5\nREFLOG=\nCHECK_ON_GITHUB=0a\nSCAN=CLEAN\n' >"$work/scan-$clean"
echo "SCAN=BLOCKED reason=unpushed=0a7a456a dirty=0a7a456a" >"$work/scan-$dirty"
printf 'LOSES=home/.npm:1:5\nREFLOG=\nCHECK_ON_GITHUB=0a\nSCAN=CLEAN\n' >"$work/scan-$back"
printf 'LOSES=home/.npm:1:5\nREFLOG=\nCHECK_ON_GITHUB=0a\nSCAN=CLEAN\n' >"$work/scan-$used"
printf 'LOSES=home/.npm:1:5\nREFLOG=\nCHECK_ON_GITHUB=0a\nSCAN=CLEAN\n' >"$work/scan-$fresh"
# $blind : pas de fichier, donc aucun verdict

# Empreinte des trois lignes à approuver, calculée ici sans le janitor.
print_of() { # print_of <sts> <LOSES> <CHECK_ON_GITHUB> [REFLOG]
  printf "ORPHAN_PVC=REVIEW sts=$1 %s\n" "LOSES=$2" "REFLOG=${4:-}" "CHECK_ON_GITHUB=$3" |
    if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1
}
ok="$(print_of "$clean" home/.npm:1:5 0a)"

run() {
  rm -f "$work/sts.count" "$work/deleted.log" "$work/calls.log" "$work/unexpected.log" "$work/scanned" "$work/scans.log"
  PATH="$work/bin:$PATH" KUBECTL="$work/bin/kubectl" bash "$work/s/orphan-pvc-janitor.sh" "$@"
}
expect() { grep -qxF -- "$1" <<<"$out" || fail "sortie sans « $1 » :
$out"; }

# 1. Simulation : rien n'est supprimé, l'orphelin propre est seul annoncé.
out="$(run)"
expect "ORPHAN_PVC=WOULD_DELETE sts=$clean reason=clean_orphan fingerprint=$ok"
expect "ORPHAN_JANITOR=PASS deleted=1 skipped=5 mode=dry-run"
# Empreinte en première ligne ; elle suit le contenu des deux scripts et de pi.admit, pas le reste du fichier.
print="$(head -n 1 <<<"$out")"
[[ "$print" =~ ^ORPHAN_SCRIPTS=[0-9a-f]{64}$ ]] || fail "empreinte absente : $out"
changes() { # changes <fichier> <oui|non> <commande qui modifie…>
  local file="$1" want="$2" got=oui; shift 2
  cp -p "$file" "$work/copie"; "$@"
  [[ "$(run "$dirty" | head -n 1)" != "$print" ]] || got=non
  cp -p "$work/copie" "$file"
  [[ "$got" == "$want" ]] || fail "empreinte : changement de $file, attendu $want"
}
edit_json() { jq "$1" "$work/copie" >"$work/s/pi-release.json"; }
changes "$work/s/orphan-pvc-janitor.sh" oui sh -c 'echo "# x" >>"$1"' _ "$work/s/orphan-pvc-janitor.sh"
changes "$work/s/orphan-pvc-scan.sh" oui sh -c 'echo "# x" >>"$1"' _ "$work/s/orphan-pvc-scan.sh"
changes "$work/s/pi-release.json" oui edit_json '.pi.admit += ["x"]'
changes "$work/s/pi-release.json" non edit_json '.pi.image = "x"'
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
expect "ORPHAN_PVC=WOULD_DELETE sts=$back reason=clean_orphan fingerprint=$(print_of "$back" home/.npm:1:5 0a)"
out="$(run --apply "$clean" "$ok")"
mv "$work/sts-after.bak" "$work/sts-after.json"
expect "ORPHAN_PVC=DELETED sts=$clean reason=clean_orphan"
[[ "$(grep -A 3 -xF "ORPHAN_PVC=REVIEW sts=$clean LOSES=home/.npm:1:5" <<<"$out" | tail -n 2)" == "ORPHAN_PVC=REVIEW sts=$clean CHECK_ON_GITHUB=0a"$'\n'ORPHAN_PVC=DELETED* ]] || fail "perte non annoncée avant la suppression : $out"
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
  [[ "$out" == *"ORPHAN_JANITOR=FAIL reason=$reason"* ]] || fail "refus « $reason » attendu pour « $* » : $out"
  [[ ! -e "$work/scans.log" && ! -e "$work/deleted.log" ]] || fail "scan ou suppression malgré le refus : $*"
}
refused missing_name --apply
refused missing_fingerprint --apply "$clean"
for bad in "" "${ok}0" "${ok%?}" "$back"; do refused bad_fingerprint --apply "$clean" "$bad"; done
refused bad_name --apply "" "$ok"
refused bad_name --apply "${clean}0" "$ok"
refused bad_name --apply "workspace-$clean-0" "$ok"
refused bad_name --force
refused too_many_arguments --apply "$clean" "$ok" "$back"
refused too_many_arguments "$clean" "$ok"
refused unknown_instance --apply optio-repo-999999999999999999999999 "$ok"
refused not_orphan --apply "$live" "$ok"
refused not_orphan "$live"
for v in ORPHAN_SCAN_CMD MIN_AGE_HOURS NOW_EPOCH OPTIO_NS SCAN_IMAGE; do
  export "$v="; refused override_with_apply --apply "$clean" "$ok"; unset "$v"
done

# 5. Lecture des pods en échec : échec fermé, aucun volume supprimé.
touch "$work/pods.fail"
out="$(run --apply "$clean" "$ok")"
rm -f "$work/pods.fail"
expect "ORPHAN_PVC=SKIP sts=$clean reason=pods_unreadable"
expect "ORPHAN_JANITOR=PASS deleted=0 skipped=1 mode=apply"
[[ ! -e "$work/deleted.log" ]] || fail "suppression malgré des pods illisibles : $(cat "$work/deleted.log")"

# 5 bis. Relecture en échec, ou pod apparu pendant le scan : rien n'est supprimé.
touch "$work/pods.fail-after"
out="$(run --apply "$clean" "$ok")"
rm -f "$work/pods.fail-after"
expect "ORPHAN_PVC=SKIP sts=$clean reason=pods_unreadable_recheck"
jq --arg c "home-$clean-0" '.items += [{metadata:{name:"agent-1"}, spec:{volumes:[{persistentVolumeClaim:{claimName:$c}}]}}]' \
  "$work/pods.json" >"$work/pods-after.json"
out="$(run --apply "$clean" "$ok")"
rm -f "$work/pods-after.json"
expect "ORPHAN_PVC=SKIP sts=$clean reason=mounted_by_pod_recheck"
[[ ! -e "$work/deleted.log" ]] || fail "suppression malgré un pod apparu : $(cat "$work/deleted.log")"

# 5 bis. Ligne à approuver absente, ou différente de la simulation approuvée : rien n'est supprimé.
for review in '' 'LOSES=home/.npm:1:5\nREFLOG=\n' 'REFLOG=\nCHECK_ON_GITHUB=0a\n' 'LOSES=home/.npm:1:5\nCHECK_ON_GITHUB=0a\n'; do
  # shellcheck disable=SC2059 # les \n du cas sont voulus
  printf "${review}SCAN=CLEAN\n" >"$work/scan-$clean"
  out="$(run --apply "$clean" "$ok")"
  expect "ORPHAN_PVC=SKIP sts=$clean reason=review_unknown"
  [[ ! -e "$work/deleted.log" ]] || fail "suppression sans perte annoncée"
done
for review in home/.npm:1:6=0a= home/.npm:1:5=0b= home/.npm:1:5=0a=0c; do
  IFS='=' read -r loses check reflog <<<"$review"
  printf 'LOSES=%s\nREFLOG=%s\nCHECK_ON_GITHUB=%s\nSCAN=CLEAN\n' "$loses" "$reflog" "$check" >"$work/scan-$clean"
  out="$(run --apply "$clean" "$ok")"
  expect "ORPHAN_PVC=SKIP sts=$clean reason=review_changed fingerprint=$(print_of "$clean" "$loses" "$check" "$reflog")"
  [[ ! -e "$work/deleted.log" ]] || fail "suppression d'une perte non approuvée"
done
printf 'LOSES=home/.npm:1:5\nREFLOG=\nCHECK_ON_GITHUB=0a\nSCAN=CLEAN\n' >"$work/scan-$clean"

# 5 ter. Variantes de l'orphelin propre : chacune le fait garder.
kept() { # kept <raison> <fichier> <filtre jq> (variable $c : le StatefulSet propre)
  cp "$work/$2" "$work/$2.bak"
  jq --arg c "$clean" "$3" "$work/$2.bak" >"$work/$2"
  out="$(run --apply "$clean" "$ok")"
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

# 5 quater. Dernier pod = pod de scan sur les deux volumes : la simulation de tous les orphelins ne rescanne pas ;
# une instance nommée, un seul volume, un pod d'agent, un autre nom ou un second pod : rescannée.
last_pod() { # last_pod <pod de home> <pod de workspace> [second pod] ; $seen : dernier usage
  jq --arg d "$seen" --arg c "$clean" --arg h "$1" --arg w "$2" --arg x "${3:-}" '
    (.items[] | select(.metadata.name == "pv-home-\($c)-0") | .status.kubernetesStatus.workloadsStatus) = [{podName: $h}]
    | (.items[] | select(.metadata.name | endswith("\($c)-0")) | .status.kubernetesStatus.lastPodRefAt) = $d
    | (.items[] | select(.metadata.name == "pv-workspace-\($c)-0") | .status.kubernetesStatus.workloadsStatus) =
      ([{podName: $w}] + if $x == "" then [] else [{podName: $x}] end)' "$work/longhorn.bak" >"$work/longhorn.json"
}
cp "$work/longhorn.json" "$work/longhorn.bak"
pod="orphan-scan-${clean#optio-repo-}"
seen=2026-12-15T00:00:00Z; last_pod "$pod" "$pod"
out="$(run)"
expect "ORPHAN_PVC=SKIP sts=$clean reason=already_simulated at=2026-12-15T00:00:00Z"
if grep -qxF "$clean" "$work/scans.log"; then fail "instance inchangée rescannée"; fi
out="$(run "$clean")"
expect "ORPHAN_PVC=WOULD_DELETE sts=$clean reason=clean_orphan fingerprint=$ok"
out="$(run --apply "$clean" "$ok")"
expect "ORPHAN_PVC=DELETED sts=$clean reason=clean_orphan"
for pods in "$clean-0 $pod" "$pod $clean-0" "orphan-scan-x $pod" "$pod $pod $clean-0"; do
  # shellcheck disable=SC2086 # un mot par pod
  last_pod $pods
  out="$(run)"
  expect "ORPHAN_PVC=WOULD_DELETE sts=$clean reason=clean_orphan fingerprint=$ok"
done
seen="$old"; last_pod "$pod" "$pod" # simulée il y a plus de 6 jours
out="$(run)"
expect "ORPHAN_PVC=WOULD_DELETE sts=$clean reason=clean_orphan fingerprint=$ok"
mv "$work/longhorn.bak" "$work/longhorn.json"

# 5 quinquies. Aucun scan n'a pu lire son volume : échec visible ; un seul, même bloqué : passage réussi.
mkdir "$work/verdicts"; mv "$work"/scan-* "$work/verdicts/"
if out="$(run 2>&1)"; then fail "passage sans aucun scan abouti accepté"; fi
expect "ORPHAN_JANITOR=FAIL reason=no_scan_completed"
printf 'LOSES=\nREFLOG=\nCHECK_ON_GITHUB=\nSCAN=BLOCKED reason=dirty=1\n' >"$work/scan-$dirty"
out="$(run)"
mv "$work/verdicts"/scan-* "$work/"

# 6. Scan : seul le travail Git bloque. Faux kubectl qui exécute le script du pod en local, sur de vrais dépôts git.
scanner="$repo_root/scripts/optio/orphan-pvc-scan.sh"
command -v git >/dev/null 2>&1 || { echo "ORPHAN_JANITOR_TEST=BLOCKED missing_tool=git" >&2; exit 2; }
cat >"$work/bin/kubectl-scan" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  apply) cat >"$FIX/pod.yaml" ;;
  wait) [ ! -e "$FIX/wait.fail" ] ;;
  delete) ;;
  exec)
    [ ! -e "$FIX/exec.fail" ] || { printf 'LOSES=\nREFLOG=\nCHECK_ON_GITHUB=\nSCAN=CLEAN\n'; exit 1; }
    [ ! -e "$FIX/exec.stderr" ] || echo "erreur" >&2
    while [ "$#" -gt 0 ] && [ "$1" != "-c" ]; do shift; done
    exec sh "$@" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/bin/kubectl-scan"
g() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main "$@"; }
V="$work/v" HM="$work/hm" C="$work/v/repo/.git" T1="$work/v/tasks/t1"
wt() { # wt <chemin sous /workspace> : worktree déclaré, au format Optio (/workspace)
  g -C "$V/repo" worktree add -q "$V/$1" -b "${1##*/}" >/dev/null 2>&1
  echo "gitdir: /workspace/repo/.git/worktrees/${1##*/}" >"$V/$1/.git"
  echo "/workspace/$1/.git" >"$C/worktrees/${1##*/}/gitdir"
}
commit() { g --git-dir="$1" --work-tree="$2" commit -q --allow-empty -m local; }
orphan_commit() { g -C "$V/repo" commit-tree -m l "HEAD^{tree}"; }
fresh_volume() { # volume propre, tel qu'Optio le laisse : dépôt poussé, une tâche, une session
  chmod -R u+rwx "$V" "$HM" 2>/dev/null || true
  rm -rf "$V" "$HM"; mkdir -p "$V/tasks" "$V/sessions" "$V/lost+found" "$HM/.npm"
  touch "$V/.ready" "$V/.task-t1.lock"
  g init -q "$V/repo"; printf '%s\n' node_modules/ '.env*' '*.db' out/ .optio/ '*.sqlite3' '*.sql' '*.dump' prod.env '*.duckdb' '*.pem' '*.tfstate*' >"$V/repo/.gitignore"
  rm "$V/repo/.git/hooks"/* 2>/dev/null || true; g -C "$V/repo" add .gitignore; g -C "$V/repo" commit -q -m init
  g -C "$V/repo" remote add origin https://github.com/SmadjaPaul/kube-ops.git
  g -C "$V/repo" update-ref refs/remotes/origin/main HEAD
  wt tasks/t1; wt sessions/s1
  touch "$T1/.optio-run-token"
  main="$(g -C "$V/repo" rev-parse HEAD)"
  printf '[user]\n\tname = t\n' >"$HM/.gitconfig"
}
scan() { KUBECTL="$work/bin/kubectl-scan" SCAN_WS="$V" SCAN_HOME="$HM" bash "$scanner" "$clean"; }
scans=0
verdict() { # verdict <motif attendu dans la dernière ligne> <cas>
  local got; got="$(scan)"; scans=$((scans + 1))
  [[ "$(tail -n 1 <<<"$got")" =~ ^SCAN=$1$ ]] || fail "scan « $2 » : attendu « $1 », obtenu « $got »"
}
blocks() { verdict "BLOCKED reason=([a-z_0-9=]+,)*$1(,.*)?" "$2"; fresh_volume; }

fresh_volume
verdict CLEAN "volume propre"
grep -qF "claimName: home-$clean-0, readOnly: true" "$work/pod.yaml" || fail "home non monté en lecture seule"

# Annoncé sans bloquer : dossiers de tête, nombre et octets, jamais un nom de fichier.
mkdir -p "$T1/node_modules/x" "$T1/.optio" "$HM/.claude/projects" "$HM/optio/runs/r" "$HM/un dossier" "$V/.pnpm-store/v11" "$C/worktrees/t1/optio-pi-sessions"
printf 12345 | tee "$T1/node_modules/x/i.js" "$T1/node_modules/x/é b.js" "$T1/.optio/task.md" "$HM/.claude/projects/s.jsonl" "$HM/optio/runs/r/output.ndjson" \
  "$HM/un dossier/f" "$HM/secret-nom" "$V/.pnpm-store/v11/x" "$C/worktrees/t1/optio-pi-sessions/s.jsonl" >/dev/null
ln -s /cible/secrete "$HM/lien"
rm "$HM/.gitconfig"; got="$(scan)"; scans=$((scans + 1))
want="LOSES=claude_sessions:1:5,home/fichiers:2:19,home/optio:1:5,home/un?dossier:1:5,ignored/.optio:1:5,ignored/node_modules:2:10,pi_sessions:1:5,workspace/.pnpm-store:1:5
REFLOG=
CHECK_ON_GITHUB=$main
SCAN=CLEAN"
[[ "$got" == "$want" ]] || fail "LOSES attendu « $want », obtenu « $got »"
fresh_volume

# Commits joignables par le seul reflog (dépôt, puis worktree), fichiers inconnus dans `.git`, pointes à contrôler.
announced() { # announced <LOSES sans home> <REFLOG> <CHECK_ON_GITHUB> <cas>
  got="$(scan)"; scans=$((scans + 1))
  [[ "$(sed -E '1s/,?home[^,]*//g' <<<"$got")" == "LOSES=$1"$'\n'"REFLOG=$2"$'\n'"CHECK_ON_GITHUB=$3"$'\n'SCAN=CLEAN ]] || fail "$4 : obtenu « $got »"
}
sorted() { printf '%s\n' "$@" | sort | paste -sd, -; }
g -C "$V/repo" commit -q --allow-empty -m perdu; lost="$(g -C "$V/repo" rev-parse HEAD)"; g -C "$V/repo" reset -q --hard HEAD~1
announced git/reflog:1 "$lost" "$main" "reflog du dépôt"
for _ in 1 2; do commit "$C/worktrees/t1" "$T1"; lost="$lost $(g --git-dir="$C/worktrees/t1" rev-parse HEAD)"; done
g --git-dir="$C/worktrees/t1" --work-tree="$T1" reset -q --hard HEAD~2
# shellcheck disable=SC2086 # un mot par SHA
announced git/reflog:3 "$(sorted $lost)" "$main" "reflog d'un worktree"
fresh_volume
printf 12345 | tee "$C/note secrete" "$C/hooks/pre-commit" "$C/objects/x" "$C/worktrees/t1/note.index" >/dev/null
announced git/inconnu:4:20 "" "$main" "fichiers inconnus dans .git"
fresh_volume
tip="$(orphan_commit)"; old_tip="$(g -C "$V/repo" rev-parse HEAD)"
main="$(g -C "$V/repo" commit-tree -m 2 -p HEAD "HEAD^{tree}")"; g -C "$V/repo" update-ref refs/remotes/origin/main "$main"
g -C "$V/repo" update-ref refs/remotes/origin/a "$tip"; g -C "$V/repo" update-ref refs/remotes/origin/b "$tip"
g -C "$V/repo" update-ref refs/remotes/origin/fusionnee "$old_tip"
announced "" "" "$(sorted "$tip" "$main")" "origin/main et pointe absente de origin/main"
g -C "$V/repo" update-ref -d refs/remotes/origin/main; blocks 'git_failed=[0-9]+' "origin/main absent"
printf '%s\n' .optio/ /.mcp.json /.claude/skills/x/SKILL.md .claude/settings.local.json >>"$C/info/exclude"
verdict CLEAN "exclusions d'Optio"
echo notes.md >>"$C/info/exclude"; blocks exclude_unknown=1 "exclusion locale inconnue"

# Fichiers : modifiés, masqués par la configuration ou l'index, ignorés qui ressemblent à un secret ou à une base.
echo x >"$T1/f";                                blocks dirty=1 "worktree"
echo x >"$V/repo/f";                            blocks dirty=1 "dépôt principal"
echo x >"$V/sessions/s1/f";                     blocks dirty=1 "session"
chmod +x "$V/repo/.gitignore"; g -C "$V/repo" config core.fileMode false; blocks dirty=1 "mode"
g -C "$V/repo" config status.showUntrackedFiles no; echo x >"$T1/f"; blocks dirty=1 "showUntrackedFiles=no"
echo x >>"$T1/.gitignore"; g --git-dir="$C/worktrees/t1" --work-tree="$T1" update-index --assume-unchanged .gitignore
blocks hidden_index=1 "assume-unchanged"
for f in .env .env.local out/prod.env a.db out/A.DB b.sqlite3 c.sql d.dump e.duckdb f.pem g.tfstate.backup; do
  mkdir -p "$T1/out"; echo x >"$T1/$f"; verdict "BLOCKED reason=ignored_data=1" "$f ignoré"; rm "$T1/$f"
done
fresh_volume

# Illisible, types inattendus, noms qui faussent la lecture.
if [[ "$(id -u)" != 0 ]]; then
  for d in "$T1/d" "$HM/.npm/d" "$V/d"; do mkdir "$d"; chmod 000 "$d"; blocks 'unreadable=[0-9]+' "$d illisible"; done
  mkdir "$HM/lost+found"; chmod 000 "$V/lost+found" "$HM/lost+found"
  SCAN_LF_UID="$(id -u)" verdict CLEAN "lost+found de root illisible"
  blocks lost_found=2 "lost+found illisible, autre propriétaire"
fi
echo x >"$V/lost+found/f";                      blocks lost_found=1 "lost+found non vide"
mkdir "$V/tasks"$'\n';                          blocks 'unreadable=[0-9]+' "retour à la ligne"
mkdir "$V/tasks/x"; echo x >"$V/tasks/x/f";     blocks no_git=1 "tâche sans .git"
echo x >"$V/tasks/..x";                         blocks no_git=1 "nom en ..x"
echo x >"$V/tasks/x";                           blocks no_git=1 "fichier à la place d'une tâche"
rm -rf "$V/sessions"; ln -s /tmp "$V/sessions"; blocks not_a_directory=1 "sessions en lien"
rm -rf "$V/repo"; echo x >"$V/repo";            blocks no_main_repo=1 "dépôt principal remplacé par un fichier"
rm -rf "$HM";                                   blocks 'unreadable=[0-9]+' "home absent"

# Commits : branche, HEAD de worktree et du dépôt, étiquette, autre dépôt distant, refs/worktree, stash.
g -C "$V/repo" branch local "$(orphan_commit)"; blocks unpushed=1 "branche locale"
g --git-dir="$C/worktrees/t1" --work-tree="$T1" checkout -q --detach; commit "$C/worktrees/t1" "$T1"; blocks unpushed=1 "HEAD détachée d'un worktree"
g -C "$V/repo" checkout -q --detach; commit "$C" "$V/repo"; blocks unpushed=1 "HEAD détachée du dépôt"
g -C "$V/repo" tag local "$(orphan_commit)";    blocks unpushed=1 "étiquette locale"
g -C "$V/repo" update-ref refs/remotes/autre/x "$(orphan_commit)"; blocks unpushed=1 "autre dépôt distant"
mkdir -p "$C/worktrees/t1/refs/worktree"; orphan_commit >"$C/worktrees/t1/refs/worktree/x"; blocks worktree_refs=1 "refs/worktree"
echo x >"$V/repo/f"; g -C "$V/repo" stash push -q -u; blocks stash=1 "stash"
echo x >"$C/worktrees/t1/HEAD";                 blocks 'git_failed=[0-9]+' "git en échec"

# Origine et réglages git : une seule URL admise ; ni pushurl, ni réécriture, ni filtre.
for url in /tmp/r https://github.com/autre/kube-ops https://github.com/SmadjaPaul/content-factory https://jeton-test@github.com/SmadjaPaul/kube-ops; do
  g -C "$V/repo" remote set-url origin "$url"; blocks origin_unknown=1 "origine inattendue"
done
g -C "$V/repo" remote set-url origin https://github.com/SmadjaPaul/agent-harness # voisin du suivant dans la liste
g -C "$V/repo" remote set-url --add origin https://github.com/SmadjaPaul/website; blocks origin_unknown=1 "deux URL"
g -C "$V/repo" config remote.origin.fetch '+refs/heads/*:refs/remotes/autre/*'; blocks origin_unknown=1 "refspec inattendu"
for key in remote.origin.pushurl url./tmp/r.insteadOf url./tmp/r.pushInsteadOf filter.x.clean; do
  g -C "$V/repo" config "$key" x;               blocks config_unknown=1 "$key"
done
g config --file "$HM/.gitconfig" url./tmp/r.insteadOf x; blocks home_config=1 "insteadOf global"

# Opération git en cours, dépôt principal et worktree ; puis un vrai rebase --autostash arrêté.
for m in rebase-merge rebase-apply sequencer MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
  touch "$C/$m" "$C/worktrees/t1/$m"; verdict 'BLOCKED reason=(.*,)?git_operation=2.*' "$m"; rm "$C/$m" "$C/worktrees/t1/$m"
done
g -C "$V/repo" commit -q --allow-empty -m 2; echo y >"$V/repo/s"; g -C "$V/repo" add s; g -C "$V/repo" commit -q -m 3
g -C "$V/repo" update-ref refs/remotes/origin/main HEAD; echo z >"$V/repo/s"
g -C "$V/repo" rebase -q --force-rebase --autostash --exec false HEAD~1 >/dev/null 2>&1 || true
[[ -e "$C/rebase-merge/autostash" ]] || fail "rebase non arrêté"
blocks git_operation=1 "rebase --autostash arrêté"

# Dépôts hors des emplacements connus.
for d in "$V/autre/r" "$T1/node_modules/r" "$HM/.npm/r"; do
  g init -q "$d";                               blocks unknown_clone=1 "clone : $d"
  g init -q --bare "$d";                        blocks unknown_clone=1 "dépôt nu : $d"
done
mkdir -p "$C/modules/m";                        blocks unknown_clone=1 "sous-modules"
echo "gitdir: /workspace/repo/.git/worktrees/absent" >"$T1/.git"; blocks unknown_clone=1 "worktree mal déclaré"
wt repo/out/n; echo x >"$V/repo/out/n/f";       blocks dirty=1 "worktree imbriqué sous un dossier ignoré"
rm -rf "$V/sessions/s1";                        blocks worktree_missing=1 "worktree déclaré absent"
echo /tmp/z/.git >"$C/worktrees/t1/gitdir";     blocks worktree_missing=1 "worktree déclaré hors du volume"

touch "$work/wait.fail"; blocks pod_not_ready "pod non prêt"; rm -f "$work/wait.fail"
touch "$work/exec.fail"; blocks exec_failed "exec en échec"; rm -f "$work/exec.fail"
touch "$work/exec.stderr"; blocks unexpected_output "sortie d'erreur du script"; rm -f "$work/exec.stderr"

echo "ORPHAN_JANITOR_TEST=PASS scans=$scans"
