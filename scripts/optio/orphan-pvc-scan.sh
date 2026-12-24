#!/usr/bin/env bash
# PLT-942 : garde « travail non poussé » d'un volume Optio orphelin, en lecture seule.
#
# Usage : orphan-pvc-scan.sh <statefulset>   (ex. optio-repo-1c26f288001d1a0a32605b62)
# Monte `workspace-<sts>-0` et `home-<sts>-0` en lecture seule dans un pod temporaire (sans PVC créé, sans
# écriture, sans jeton de compte de service), les contrôle, puis supprime son pod.
# Dernière ligne : `SCAN=CLEAN` ou `SCAN=BLOCKED reason=<motif>=<compte>,…` (jamais un nom ni un contenu de fichier).
#
# Liste fermée : tout ce qui n'est pas reconnu, et toute erreur ou sortie d'erreur, bloque.
#   workspace : le dépôt principal, ses worktrees déclarés et les marqueurs vides d'Optio seulement. Chaque
#     commit (branche, étiquette, HEAD de worktree, stash) doit être atteint par une référence `origin` du
#     volume ; aucun fichier modifié, non suivi ou ignoré, sauf les caches et fichiers d'Optio de `admis` ;
#     aucune opération git en cours, aucun réglage git ni fichier de `.git` inconnu. `origin` est un dépôt de
#     pi-release.json (le volume ne dit pas lequel : ni label, ni nom réversible).
#   home : seuls les fichiers qu'Optio 0.30 et .optio/setup.sh recréent (repo-init.sh, repo-pool-service.ts,
#     claude-code.ts) et des caches d'outils. Un clone ou un journal de session d'agent bloque.
# Limites : un commit qu'aucune référence n'atteint plus (après `git reset`) n'est pas vu ; une branche
# supprimée sur GitHub reste « poussée » dans les références du volume.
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
origins="$(jq -er '.owner as $o | .repos[] | "https://github.com/\($o)/\(.name)" | ascii_downcase' \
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
W=${SCAN_WS:-/ws} H=${SCAN_HOME:-/hm} R=$W/repo G=$W/repo/.git
export GIT_OPTIONAL_LOCKS=0 GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1 GIT_CONFIG_GLOBAL=/dev/null LC_ALL=C
bad=""
b() { bad="$bad$1 ${2:-1}
"; }
admis='^$|^(\?\?|!!) \.optio-run-token$|^!! \.optio/(task|review-context)\.md$|^!! ([^"]*/)?(node_modules|\.venv|venv|__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache)/'

vide() { # vide <motif> <commande…> : bloque si la commande échoue ou écrit quoi que ce soit
  motif=$1; shift
  if ! o=$("$@" 2>&1); then b git_failed; elif [ -n "$o" ]; then b "$motif" "$(printf '%s\n' "$o" | wc -l)"; fi
}
arbre() { # arbre <répertoire git> <répertoire de travail>
  if ! o=$(git -C "$2" --git-dir="$1" --work-tree="$2" -c safe.directory='*' -c core.fileMode=true -c core.fsmonitor=false \
    status --porcelain --untracked-files=all --ignored=traditional --ignore-submodules=none 2>&1); then b git_failed; return; fi
  o=$(printf '%s\n' "$o" | grep -vE "$admis")
  n=$(printf '%s\n' "$o" | grep -c '^!!'); [ "$n" = 0 ] || b ignored "$n"
  n=$(printf '%s\n' "$o" | grep -v '^!!' | grep -c .); [ "$n" = 0 ] || b dirty "$n"
  # Un fichier marqué assume-unchanged ou skip-worktree échappe à `git status`.
  if ! o=$(git -C "$2" --git-dir="$1" --work-tree="$2" -c safe.directory='*' ls-files -v 2>&1); then b git_failed; return; fi
  n=$(printf '%s\n' "$o" | grep -v '^H ' | grep -c .); [ "$n" = 0 ] || b hidden_index "$n"
}
entrees() { find "$1" -mindepth 1 -maxdepth 1 2>&1; }
perdus() { # lost+found d'un volume : vide, ou à root et illisible ; les autres parcours l'ignorent
  [ -e "$1" ] || [ -L "$1" ] || return 0
  [ -d "$1" ] && [ ! -L "$1" ] || { b lost_found; return; }
  [ ! -r "$1" ] && [ "$(ls -ldn "$1" | awk '{ print $3 }')" = "${SCAN_LF_UID:-0}" ] || [ -z "$(entrees "$1")" ] || b lost_found
}
cles() { # cles <motif> <clés admises> <options de git config…> : liste fermée, sans afficher ni clé ni valeur
  motif=$1 admises=$2; shift 2
  if ! o=$(git -c safe.directory='*' config "$@" --name-only --list 2>&1); then b git_failed; return; fi
  n=$(printf '%s\n' "$o" | grep -vE "$admises" | grep -c .); [ "$n" = 0 ] || b "$motif" "$n"
}
repertoire_git() { # repertoire_git <répertoire git> : opération en cours, fichier inconnu
  while IFS= read -r e; do
    case "${e#"$1"/}" in
      rebase-merge | rebase-apply | sequencer | MERGE_HEAD | MERGE_AUTOSTASH | CHERRY_PICK_HEAD | REVERT_HEAD | BISECT_LOG) b git_operation ;;
      modules) b submodules ;;
      "" | HEAD | ORIG_HEAD | FETCH_HEAD | COMMIT_EDITMSG | index | logs | refs) ;;
      config | description | hooks | info | objects | packed-refs | branches | worktrees) [ "$1" = "$G" ] || b git_unknown ;;
      commondir | gitdir) [ "$1" != "$G" ] || b git_unknown ;;
      *) b git_unknown ;;
    esac
  done <<EOF
$(entrees "$1")
EOF
}
perdus "$W/lost+found"; perdus "$H/lost+found"
# Un nom qui contient un retour à la ligne fausserait les parcours ligne à ligne.
nl='
'
n=$(find "$W" "$H" \( -path "$W/lost+found" -o -path "$H/lost+found" \) -prune -o -name "*$nl*" -print 2>/dev/null | grep -c .); [ "$n" = 0 ] || b odd_name

while IFS= read -r e; do
  [ -n "$e" ] || continue
  case "${e#"$W"/}" in
    repo | tasks | sessions) [ -d "$e" ] && [ ! -L "$e" ] || b ws_unknown ;;
    lost+found) ;;
    .ready | .setup-started | .setup-complete | .session-ended | .repo-lock | .session-shell.lock | .session-checkout.lock | .task-*.lock | .run-*.lock)
      [ -f "$e" ] && [ ! -L "$e" ] && [ ! -s "$e" ] || b ws_unknown ;;
    *) b ws_unknown ;;
  esac
done <<EOF
$(entrees "$W")
EOF

if [ -L "$R" ] || [ -L "$G" ] || [ ! -d "$G" ]; then
  b no_main_repo
else
  # Une seule URL, de la liste : une valeur sur plusieurs lignes n'y est jamais.
  u=$(git --git-dir="$G" -c safe.directory='*' config --get-all remote.origin.url 2>&1 | tr '[:upper:]' '[:lower:]')
  case "$nl$1$nl" in *"$nl${u%.git}$nl"*) case "$u" in *"$nl"*) b origin_unknown ;; esac ;; *) b origin_unknown ;; esac
  [ "$(git --git-dir="$G" -c safe.directory='*' config --get-all remote.origin.fetch 2>&1)" = '+refs/heads/*:refs/remotes/origin/*' ] || b origin_unknown
  # Ni pushurl, ni url.*, ni filter.*, ni include.*.
  cles config_unknown '^(core\.(repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode)|remote\.origin\.(url|fetch|gh-resolved)|branch\..*\.(remote|merge)|user\.(name|email)|credential\.helper|submodule\.active)$' --file "$G/config"
  repertoire_git "$G"
  vide stash git --git-dir="$G" -c safe.directory='*' for-each-ref refs/stash
  vide unpushed git --git-dir="$G" -c safe.directory='*' rev-list --all --not --remotes=origin
  arbre "$G" "$R"
  # Tout `.git` du volume est celui d'un worktree déclaré, au même chemin.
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
$(find "$W" -path "$W/lost+found" -prune -o \( -name .git -prune -o -type f -name HEAD \) -print 2>&1)
EOF
  # Tout worktree déclaré est présent sur le volume.
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    repertoire_git "$m"
    # refs/worktree et refs/bisect d'un worktree : `rev-list --all` ne les lit pas.
    [ -z "$(find "$m/refs" ! -type d 2>/dev/null)" ] || b worktree_refs
    p=$(cat "$m/gitdir" 2>/dev/null)
    case "$p" in /workspace/*) [ -f "$W/${p#/workspace/}" ] || b worktree_missing ;; *) b worktree_missing ;; esac
  done <<EOF
$([ ! -e "$G/worktrees" ] || entrees "$G/worktrees")
EOF
fi
for d in "$W/tasks" "$W/sessions"; do
  [ -e "$d" ] || continue
  while IFS= read -r e; do
    [ -z "$e" ] || [ -f "$e/.git" ] || b no_git
  done <<EOF
$(entrees "$d")
EOF
done

n=$(find "$H" -path "$H/lost+found" -prune -o \( -name .git -prune -o -type f -name HEAD \) -print 2>&1 | grep -c .); [ "$n" = 0 ] || b home_clone "$n"
[ -d "$H" ] || b home_unreadable
# Réglages globaux de l'agent : une réécriture d'URL ou un filtre changerait le sens de « poussé ».
[ ! -e "$H/.gitconfig" ] || cles home_config '^(user|credential|http|https|safe|init)\.' --file "$H/.gitconfig"
n=$(find "$H" -mindepth 1 -path "$H/lost+found" -prune -o \
  -type d \( -path "$H/.npm" -o -path "$H/.cache/mise" -o -path "$H/.cache/pip" -o -path "$H/.cache/uv" \
    -o -path "$H/.local/share/mise" -o -path "$H/.local/state/mise" \) -prune -o \
  -type l -path "$H/.local/bin/*" -lname '/home/agent/.local/share/mise/*' -o \
  ! -type d -print 2>&1 | sed "s#^$H/##" | grep -vxF -e .gitconfig -e .git-credentials -e .optio-env-ready \
  -e .claude/settings.json -e .optio-mcp/mcp-http-bridge.py -e .config/gh/hosts.yml -e .config/gh/config.yml \
  -e .config/glab-cli/config.yml -e .local/bin/mise -e .local/bin/gh -e .local/bin/glab | grep -c .)
[ "$n" = 0 ] || b home_unknown "$n"

if [ -n "$bad" ]; then
  echo "SCAN=BLOCKED reason=$(printf '%s' "$bad" | awk '{ c[$1] += $2 } END { for (k in c) print k "=" c[k] }' | sort | paste -sd, -)"
else
  echo "SCAN=CLEAN"
fi
EOS

raw="$(k exec -n "$ns" "$pod" -- sh -c "$remote_script" scan "$origins" 2>&1)" || { echo "SCAN=BLOCKED reason=exec_failed"; exit 0; }
# Une seule ligne attendue : toute autre sortie, erreur comprise, bloque sans être recopiée.
case "$raw" in
  *$'\n'*) echo "SCAN=BLOCKED reason=unexpected_output" ;;
  SCAN=CLEAN | SCAN=BLOCKED*) echo "$raw" ;;
  *) echo "SCAN=BLOCKED reason=scan_failed" ;;
esac
