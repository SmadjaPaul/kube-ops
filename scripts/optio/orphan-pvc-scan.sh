#!/usr/bin/env bash
# PLT-942 : contrôle d'un volume Optio orphelin, en lecture seule. Seul le travail Git bloque ; le reste est annoncé.
#
# Usage : orphan-pvc-scan.sh <statefulset>   (ex. optio-repo-1c26f288001d1a0a32605b62)
# Monte `workspace-<sts>-0` et `home-<sts>-0` en lecture seule dans un pod temporaire (sans jeton de compte de
# service), les contrôle, puis supprime son pod. Jamais un contenu ni un nom de fichier dans la sortie :
#   LOSES=<étiquette>:<fichiers>:<octets>,…   ce que la suppression perd, sans bloquer : transcriptions Claude Code
#       (`claude_sessions`) et Pi (`pi_sessions`), fichiers ignorés par Git, contenu de home et du volume, commits
#       que seul un reflog atteint (`git/reflog:<n>`), fichiers inconnus dans `.git` (`git/inconnu`)
#   REFLOG=<sha>,…            commits de `git/reflog`
#   CHECK_ON_GITHUB=<sha>,…   `origin/main` et pointes `origin/*` qu'elle ne contient pas, à retrouver sur GitHub
#   SCAN=CLEAN | SCAN=BLOCKED reason=<motif>=<compte>,…
# Bloque : commit absent de `origin/*`, stash, fichier modifié ou non suivi, fichier ignoré qui ressemble à un
# .env ou à une base, opération git en cours, dépôt hors des worktrees déclarés ou dans home, `origin` hors de
# `pi.admit` (le volume ne dit pas quel dépôt est le sien), réglage git inconnu, toute erreur de lecture.
# Limites : un commit que ni référence ni reflog n'atteint n'est pas vu (le reflog d'un worktree déjà retiré est
# perdu) ; une branche supprimée sur GitHub reste « poussée » dans le volume ; un `lost+found` à root est toléré.
# Variables : OPTIO_NS (optio), KUBECTL (kubectl), SCAN_IMAGE (image des pods d'agents), SCAN_TIMEOUT (180s).
set -euo pipefail

sts="${1:?usage: $0 <statefulset>}"
[[ "$sts" =~ ^optio-repo-[0-9a-f]{24}$ ]] || { echo "SCAN=BLOCKED reason=bad_name"; exit 0; }
ns="${OPTIO_NS:-optio}"
kubectl_bin="${KUBECTL:-kubectl}"
image="${SCAN_IMAGE:-ghcr.io/jonwiggins/optio-agent-node:0.30.0}"
timeout="${SCAN_TIMEOUT:-180s}"
pod="orphan-scan-${sts#optio-repo-}"
pod="${pod:0:40}"

k() { "$kubectl_bin" "$@"; }
# URL `origin` admises, en minuscules, une par ligne.
origins="$(jq -er '.owner as $o | .pi.admit[] | "https://github.com/\($o)/\(.)" | ascii_downcase' \
  "$(dirname "${BASH_SOURCE[0]}")/pi-release.json" 2>/dev/null)" || { echo "SCAN=BLOCKED reason=origins_unreadable"; exit 0; }
# Suppression attendue : un pod de scan encore en Terminating ne doit pas survivre au scan (le janitor
# l'exclut aussi, par son nom et son label).
cleanup() { k delete pod "$pod" -n "$ns" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1 || true; }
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
      volumeMounts: [{name: ws, mountPath: /ws, readOnly: true}, {name: hm, mountPath: /hm, readOnly: true}]
  volumes:
    - name: ws
      persistentVolumeClaim: {claimName: workspace-$sts-0, readOnly: true}
    - name: hm
      persistentVolumeClaim: {claimName: home-$sts-0, readOnly: true}
EOF

k wait --for=condition=Ready "pod/$pod" -n "$ns" --timeout="$timeout" >/dev/null 2>&1 || { echo "SCAN=BLOCKED reason=pod_not_ready"; exit 0; }

# Script exécuté dans le pod ; $1 : URL admises (SCAN_WS, SCAN_HOME et SCAN_LF_UID : tests seulement).
read -r -d '' remote_script <<'EOS' || true
W=${SCAN_WS:-/ws} H=${SCAN_HOME:-/hm} R=$W/repo G=$W/repo/.git bad="" loses="" check="" reflog="" nl='
'
export GIT_OPTIONAL_LOCKS=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 LC_ALL=C
b() { bad="$bad$1 ${2:-1}$nl"; }
compte() { [ -z "$2" ] || b "$1" "$(printf '%s\n' "$2" | wc -l)"; } # compte <motif> <lignes> : bloque s'il y en a
gt() { d=$1 t=$2; shift 2; git -C "$t" --git-dir="$d" --work-tree="$t" -c safe.directory='*' -c core.fileMode=true -c core.fsmonitor=false "$@" 2>&1; }
vide() { motif=$1; shift; if o=$(gt "$@"); then compte "$motif" "$o"; else b git_failed; fi; } # sortie attendue vide
pertes() { # pertes <étiquette> <racine> : lignes de `ls -ldn` -> « étiquette/dossier fichiers octets »
  sed -E -e 's/^(l.*) -> .*/\1/' -e 's/^([^ ]+ +){4}([0-9]+) +([^ ]+ +){3}/\2 /' | awk -v e="$1" -v r="$2" '{ s = $1; p = $0; sub(/^[0-9]+ /, "", p)
    if (index(p, r) == 1) p = substr(p, length(r) + 1)
    i = index(p, "/"); d = i ? substr(p, 1, i - 1) : "fichiers"; gsub(/[^A-Za-z0-9._-]/, "?", d); n[d]++; t[d] += s }
    END { for (d in n) printf "%s/%s %d %.0f\n", e, d, n[d], t[d] }'
}
perd() { loses="$loses$1$nl"; }
arbre() { # arbre <répertoire git> <répertoire de travail>
  if o=$(gt "$1" "$2" status --porcelain --untracked-files=all --ignore-submodules=none); then
    compte dirty "$(printf '%s\n' "$o" | grep -vxF -e '' -e '?? .optio-run-token')" # jeton écrit par Optio
  else b git_failed; fi
  # Un fichier marqué assume-unchanged ou skip-worktree échappe à `git status`.
  if o=$(gt "$1" "$2" ls-files -v); then compte hidden_index "$(printf '%s\n' "$o" | grep -v -e '^H ' -e '^$')"; else b git_failed; fi
  if ! o=$(gt "$1" "$2" -c core.quotePath=false ls-files --others --ignored --exclude-standard); then b git_failed; return; fi
  [ -n "$o" ] || return 0
  compte ignored_data "$(printf '%s\n' "$o" | grep -iE '(^|/)(\.env[^/]*|[^/]*\.(env|db|duckdb|sqlite[^/]*|sql|dump|pem|tfstate[^/]*))$')"
  if o=$(cd "$2" && printf '%s\n' "$o" | tr '\n' '\0' | xargs -0 ls -ldn -- 2>&1); then perd "$(printf '%s\n' "$o" | pertes ignored "")"; else b unreadable; fi
}
cles() { # cles <motif> <fichier> <clés admises> : ni pushurl, ni url.*, ni filter.*, ni include.*
  if o=$(git config --file "$2" --name-only --list 2>&1); then compte "$1" "$(printf '%s\n' "$o" | grep -vE "$3")"; else b git_failed; fi
}

# lost+found : vide, ou à root et illisible ; les parcours l'ignorent.
for l in "$W/lost+found" "$H/lost+found"; do
  [ -e "$l" ] || [ -L "$l" ] || continue
  if [ ! -d "$l" ] || [ -L "$l" ]; then b lost_found
  elif [ -r "$l" ] || [ "$(ls -ldn "$l" | awk '{ print $3 }')" != "${SCAN_LF_UID:-0}" ]; then
    [ -z "$(find "$l" -mindepth 1 2>&1)" ] || b lost_found
  fi
done
f() { r=$1; shift; find "$r" -path "$r/lost+found" -prune -o "$@"; }
# Dossier illisible, ou nom avec un retour à la ligne (il fausserait les parcours ligne à ligne).
compte unreadable "$(f "$W" -name "*$nl*" -print 2>&1; f "$H" -name "*$nl*" -print 2>&1)"

for d in "$W/tasks" "$W/sessions"; do
  [ -e "$d" ] || [ -L "$d" ] || continue
  if [ ! -d "$d" ] || [ -L "$d" ]; then b not_a_directory; continue; fi
  for e in "$d"/* "$d"/.[!.]* "$d"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    [ -f "$e/.git" ] && [ ! -L "$e" ] || b no_git
  done
done
if [ -L "$R" ] || [ -L "$G" ] || [ ! -d "$G" ]; then
  b no_main_repo
else
  # Une seule URL, de la liste : une valeur sur plusieurs lignes n'y est jamais.
  u=$(git config --file "$G/config" --get-all remote.origin.url 2>&1 | tr '[:upper:]' '[:lower:]')
  case "$u" in *"$nl"*) b origin_unknown ;; *) case "$nl$1$nl" in *"$nl${u%.git}$nl"*) ;; *) b origin_unknown ;; esac ;; esac
  [ "$(git config --file "$G/config" --get-all remote.origin.fetch 2>&1)" = '+refs/heads/*:refs/remotes/origin/*' ] || b origin_unknown
  cles config_unknown "$G/config" '^(core\.(repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode)|remote\.origin\.(url|fetch|gh-resolved)|branch\..*\.(remote|merge)|user\.(name|email)|credential\.helper|submodule\.active)$'
  vide stash "$G" "$R" for-each-ref refs/stash
  vide unpushed "$G" "$R" rev-list --all --not --remotes=origin
  arbre "$G" "$R"
  # Motif d'exclusion local autre que ceux d'Optio et du bootstrap : il cacherait un fichier non suivi.
  compte exclude_unknown "$(grep -vE '^(#.*|/?\.(mcp\.json|optio(-cache)?/.*|optio-run-token|claude/((skills|commands)/.*|settings\.local\.json|\.harness-pod-settings)))?$' "$G/info/exclude" 2>/dev/null)"
  if o=$(gt "$G" "$R" for-each-ref --no-merged=refs/remotes/origin/main --format='%(objectname)' refs/remotes/origin) && m=$(gt "$G" "$R" rev-parse --verify refs/remotes/origin/main); then
    check=$(printf '%s\n' "$m" "$o" | grep . | sort -u | paste -sd, -)
  else b git_failed; fi
  # Reflogs du dépôt et de chaque worktree ; un avertissement (commit déjà purgé) n'est pas un commit.
  if o=$(gt "$G" "$R" rev-list --reflog --not --all --remotes=origin); then
    o=$(printf '%s\n' "$o" | grep -E '^[0-9a-f]{40}$')
    [ -z "$o" ] || { perd "git/reflog $(printf '%s\n' "$o" | wc -l)"; reflog=$(printf '%s\n' "$o" | sort | paste -sd, -); }
  else b git_failed; fi
  for g in "$G" "$G"/worktrees/*; do
    [ -e "$g" ] || continue
    for m in rebase-merge rebase-apply sequencer MERGE_HEAD MERGE_AUTOSTASH CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
      [ ! -e "$g/$m" ] || b git_operation
    done
    [ "$g" != "$G" ] || continue
    # refs/worktree et refs/bisect d'un worktree : `rev-list --all` ne les lit pas.
    [ ! -e "$g/refs" ] || compte worktree_refs "$(find "$g/refs" ! -type d 2>&1)"
    p=$(cat "$g/gitdir" 2>/dev/null)
    case "$p" in /workspace/*) [ -f "$W/${p#/workspace/}" ] || b worktree_missing ;; *) b worktree_missing ;; esac
  done
  perd "$(find "$G" -path '*/optio-pi-sessions/*' ! -type d -exec ls -ldn {} + 2>/dev/null | pertes pi_sessions '*' | sed 's#/[^ ]*##')"
  o=$(find "$G" ! -type d 2>/dev/null | grep -vE "^$G/(worktrees/[^/]+/)?((HEAD|ORIG_HEAD|FETCH_HEAD|COMMIT_EDITMSG|index|config|description|packed-refs|gitdir|commondir|info/exclude|hooks/[^/]+\.sample)\$|(logs|refs|optio-pi-sessions)/|objects/([0-9a-f]{2}/[0-9a-f]{38}|pack/pack-[0-9a-f]{40}\.[a-z]+|info/(packs|commit-graph))\$)")
  [ -z "$o" ] || perd "$(printf '%s\n' "$o" | tr '\n' '\0' | xargs -0 ls -ldn -- 2>/dev/null | pertes git/inconnu '*' | sed 's#^git/inconnu/[^ ]*#git/inconnu#')"
fi
# Tout autre `.git` ou dépôt nu : un worktree déclaré, au même chemin, sinon inconnu.
while IFS= read -r g; do
  [ -n "$g" ] && [ "$g" != "$G" ] || continue
  m=""
  [ ! -f "$g" ] || [ -L "$g" ] || m=$(sed -n 's#^gitdir: /workspace/repo/\.git/worktrees/\([A-Za-z0-9._-]*\)$#\1#p' "$g" 2>/dev/null)
  if [ -n "$m" ] && [ "$(cat "$G/worktrees/$m/gitdir" 2>/dev/null)" = "/workspace/${g#"$W"/}" ]; then
    arbre "$G/worktrees/$m" "${g%/.git}"
  else
    b unknown_clone
  fi
done <<EOF
$(f "$W" \( -name .git -prune -o -type f -name HEAD \) -print 2>&1)
$(f "$H" \( -name .git -prune -o -type f -name HEAD \) -print 2>&1)
EOF
[ ! -e "$G/modules" ] || b unknown_clone # sous-modules

# Réglages globaux de l'agent : une réécriture d'URL ou un filtre changerait le sens de « poussé ».
[ ! -e "$H/.gitconfig" ] || cles home_config "$H/.gitconfig" '^(user|credential|http|https|safe|init)\.'
perd "$(find "$H/.claude/projects" ! -type d -exec ls -ldn {} + 2>/dev/null | pertes claude_sessions '*' | sed 's#/[^ ]*##')"
perd "$(f "$H" -path "$H/.claude/projects" -prune -o ! -type d -exec ls -ldn {} + 2>/dev/null | pertes home "$H/")"
perd "$(find "$W" \( -path "$R" -o -path "$W/tasks" -o -path "$W/sessions" -o -path "$W/lost+found" \) -prune -o \
  ! -type d -size +0c -exec ls -ldn {} + 2>/dev/null | pertes workspace "$W/")"

echo "LOSES=$(printf '%s' "$loses" | awk 'NF { n[$1] += $2; t[$1] += $3 } END { for (k in n) print k ":" n[k] (k == "git/reflog" ? "" : sprintf(":%.0f", t[k])) }' | sort | paste -sd, -)"
echo "REFLOG=$reflog"
echo "CHECK_ON_GITHUB=$check"
if [ -n "$bad" ]; then
  echo "SCAN=BLOCKED reason=$(printf '%s' "$bad" | awk '{ c[$1] += $2 } END { for (k in c) print k "=" c[k] }' | sort | paste -sd, -)"
else
  echo "SCAN=CLEAN"
fi
EOS

raw="$(k exec -n "$ns" "$pod" -- sh -c "$remote_script" scan "$origins" 2>&1)" || { echo "SCAN=BLOCKED reason=exec_failed"; exit 0; }
# Quatre lignes attendues : toute autre sortie, erreur comprise, bloque sans être recopiée.
expected='^LOSES=[A-Za-z0-9._?:,/-]*
REFLOG=[0-9a-f,]*
CHECK_ON_GITHUB=[0-9a-f,]*
SCAN=(CLEAN|BLOCKED reason=[a-z_0-9=,]+)$'
if [[ "$raw" =~ $expected ]]; then echo "$raw"; else echo "SCAN=BLOCKED reason=unexpected_output"; fi
