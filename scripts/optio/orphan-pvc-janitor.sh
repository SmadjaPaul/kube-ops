#!/usr/bin/env bash
# PLT-942 : libérer les PVC d'agents Optio dont le StatefulSet n'existe plus (PLT-661, whenDeleted: Retain).
#
# Un PVC `home-<sts>-<n>` ou `workspace-<sts>-<n>` dont `<sts>` n'est plus un StatefulSet est orphelin.
# Le script ne supprime un orphelin que si TOUTES les gardes passent :
#   0. ses PVC sont exactement `home-<sts>-0` et `workspace-<sts>-0`, les deux volumes que le scan lit ;
#   1. âge : créés, et libérés par leur dernier pod (`lastPodRefAt` du volume Longhorn), depuis au moins
#      MIN_AGE_HOURS heures (défaut 48). Un scan compte comme un usage et relance ce délai. La simulation
#      de tous les orphelins saute donc une instance dont le dernier pod, d'après Longhorn, est celui du scan :
#      rien ne l'a montée depuis, son résultat n'a pas changé. Elle la rejoue après 6 jours (Loki garde 7 jours).
#      Une instance nommée est toujours rescannée ;
#   2. aucun pod ne monte l'un de ses PVC ;
#   3. aucun travail non poussé : ORPHAN_SCAN_CMD <sts> doit afficher `SCAN=CLEAN`
#      (défaut scripts/optio/orphan-pvc-scan.sh : les deux volumes, en lecture seule). Ce qui serait perdu
#      sans être du travail Git est annoncé (`LOSES=`) sans bloquer, avec les SHA du reflog (`REFLOG=`) et ceux à retrouver sur
#      GitHub (`CHECK_ON_GITHUB=`) : `--apply` exige l'empreinte de ces trois lignes, donnée par la simulation, et refuse si elle a changé ;
#   4. relecture juste avant la suppression : le StatefulSet n'a pas été recréé et aucun pod
#      ne monte le volume entre-temps (Optio recrée un StatefulSet au même nom, 19/12/2026).
# Échec fermé : une garde illisible ou inconnue bloque la suppression.
#
# Usage : orphan-pvc-janitor.sh [<sts>]        simulation (aucune suppression), tous les orphelins ou un seul
#         orphan-pvc-janitor.sh --apply <sts> <empreinte>  supprime les deux volumes de cette seule instance ;
#                                              <empreinte> : `fingerprint=` de la simulation approuvée
# Un nom ou une empreinte absent ou invalide, un nom inconnu ou non orphelin sont refusés avant tout scan.
# Ce script ne lit ni ne modifie jamais un ResourceQuota : le quota ne se relève pas pour masquer une fuite.
#
# Sortie : `ORPHAN_SCRIPTS=<empreinte>` (contenu du janitor, du scan et de `pi.admit`), une ligne `ORPHAN_PVC=DELETED|WOULD_DELETE|SKIP sts=<nom> reason=<raison>` par orphelin,
# puis `ORPHAN_JANITOR=PASS|FAIL deleted=<n> skipped=<n> mode=dry-run|apply`.
# Variables : KUBECTL (kubectl) ; en simulation seulement : OPTIO_NS (optio), MIN_AGE_HOURS (48), NOW_EPOCH,
# ORPHAN_SCAN_CMD. `--apply` refuse ces quatre dernières et SCAN_IMAGE : elles changeraient les gardes.
set -euo pipefail

ns="${OPTIO_NS:-optio}"
kubectl_bin="${KUBECTL:-kubectl}"
min_age_hours="${MIN_AGE_HOURS:-48}"
now="${NOW_EPOCH:-$(date +%s)}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scan_cmd="${ORPHAN_SCAN_CMD:-$here/orphan-pvc-scan.sh}"
usage() { echo "ORPHAN_JANITOR=FAIL reason=$1 usage: $0 [<sts>] | --apply <sts> <empreinte>" >&2; exit 64; }
apply=0 mode=dry-run approved=""
if [[ "${1:-}" == --apply ]]; then
  apply=1 mode=apply
  shift
  (($# > 0)) || usage missing_name
  (($# > 1)) || usage missing_fingerprint
  (($# <= 2)) || usage too_many_arguments
  approved="$2"
  [[ "$approved" =~ ^[0-9a-f]{64}$ ]] || usage bad_fingerprint
  set -- "$1"
  [[ -z "${ORPHAN_SCAN_CMD+x}${MIN_AGE_HOURS+x}${NOW_EPOCH+x}${OPTIO_NS+x}${SCAN_IMAGE+x}" ]] || usage override_with_apply
fi
(($# <= 1)) || usage too_many_arguments
only="${1:-}"
(($# == 0)) || [[ "$only" =~ ^optio-repo-[0-9a-f]{24}$ ]] || usage bad_name

k() { "$kubectl_bin" "$@"; }

fail() {
  echo "ORPHAN_JANITOR=FAIL reason=$*" >&2
  exit 1
}

# StatefulSets vivants (noms, un par ligne), relus à chaque appel.
live_statefulsets() {
  k get statefulset -n "$ns" -l managed-by=optio -o json | jq -r '.items[].metadata.name'
}

# PVC montés par un pod (noms, un par ligne), relus à chaque appel. Échoue si la lecture échoue.
# Les pods de scan (orphan-pvc-scan.sh : nom `orphan-scan-*` ET label app=orphan-pvc-scan, montage en
# lecture seule) sont exclus, y compris en Terminating. Tout autre pod compte, même en Terminating :
# il peut encore écrire sur le volume.
mounted_claims() {
  k get pods -n "$ns" -o json | jq -r '.items[]
    | select(((.metadata.name // "") | startswith("orphan-scan-")) and (.metadata.labels.app // "") == "orphan-pvc-scan" | not)
    | .spec.volumes[]? | .persistentVolumeClaim.claimName // empty'
}

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }
print_fingerprint() {
  local admit
  admit="$(jq -ceS '[.owner, .pi.admit]' "$here/pi-release.json")" || return 1
  printf 'ORPHAN_SCRIPTS=%s\n' "$({ cat "$here/orphan-pvc-janitor.sh" "$here/orphan-pvc-scan.sh" && printf '%s' "$admit"; } | sha)"
}
print_fingerprint 2>/dev/null || fail "empreinte des scripts illisible"

pvc_json="$(k get pvc -n "$ns" -l managed-by=optio -o json)" || fail "lecture des PVC impossible"
lh_json="$(k get volumes.longhorn.io -n longhorn-system -o json)" || fail "lecture des volumes Longhorn impossible"
live="$(live_statefulsets)" || fail "lecture des StatefulSets impossible"

# instance<TAB>nom du PVC<TAB>epoch de création<TAB>suppression en cours (true/false)
rows="$(jq -r '.items[] | [(.metadata.labels["app.kubernetes.io/instance"] // ""), .metadata.name, (.metadata.creationTimestamp | fromdateiso8601), (.metadata.deletionTimestamp != null)] | @tsv' <<<"$pvc_json")"

deleted=0
skipped=0 broken=""
instances="$(cut -f1 <<<"$rows" | sort -u)"
if [[ -n "$only" ]]; then
  grep -qxF "$only" <<<"$instances" || fail unknown_instance
  if grep -qxF "$only" <<<"$live"; then fail not_orphan; fi
  instances="$only"
fi

while IFS= read -r sts; do
  [[ -n "$sts" ]] || continue
  if grep -qxF "$sts" <<<"$live"; then
    continue # volume d'un StatefulSet vivant : jamais orphelin
  fi
  claims="$(awk -F '\t' -v s="$sts" '$1 == s { print $2 }' <<<"$rows")"
  newest="$(awk -F '\t' -v s="$sts" '$1 == s && $3 > m { m = $3 } END { print m + 0 }' <<<"$rows")"
  # Dernier usage par un pod : epoch le plus récent, ou « inconnu » si un volume n'en a pas.
  last_use="$(jq -r --arg s "$sts" --slurpfile lh <(printf '%s' "$lh_json") '
    ($lh[0].items | map({(.metadata.name): .status.kubernetesStatus.lastPodRefAt}) | add // {}) as $t
    | [.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == $s) | $t[.spec.volumeName // ""] // ""]
    | if any(. == "") then "inconnu" else map(fromdateiso8601) | max end' <<<"$pvc_json" 2>/dev/null)" || last_use=inconnu
  already_deleting="$(awk -F '\t' -v s="$sts" '$1 == s && $4 == "true" { n++ } END { print n + 0 }' <<<"$rows")"

  skip() {
    echo "ORPHAN_PVC=SKIP sts=$sts reason=$1"
    skipped=$((skipped + 1))
  }

  if ((already_deleting > 0)); then skip deletion_in_progress; continue; fi
  if [[ "$(sort <<<"$claims")" != "home-$sts-0"$'\n'"workspace-$sts-0" ]]; then skip unexpected_volumes; continue; fi
  if [[ ! "$last_use" =~ ^[0-9]+$ ]]; then skip last_use_unknown; continue; fi
  # Nom du dernier pod, écrit par Longhorn et gardé après la fin du pod. S'il était faux, une simulation manquerait
  # et rien ne serait supprimé : ce saut n'autorise jamais une suppression.
  if [[ -z "$only" ]] && ((now - last_use < 6 * 86400)); then
    simulated="$(jq -r --arg s "$sts" --slurpfile lh <(printf '%s' "$lh_json") '
      ($lh[0].items | map({(.metadata.name): .status.kubernetesStatus}) | add // {}) as $t
      | [.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == $s) | $t[.spec.volumeName // ""]]
      | if all([.workloadsStatus[]?.podName] == ["orphan-scan-" + ($s | ltrimstr("optio-repo-"))] and (.lastPodRefAt // "") != "")
        then map(.lastPodRefAt) | max else "" end' <<<"$pvc_json" 2>/dev/null)" || simulated=""
    if [[ -n "$simulated" ]]; then skip "already_simulated at=$simulated"; continue; fi
  fi
  ((last_use <= newest)) || newest="$last_use"
  if ((now - newest < min_age_hours * 3600)); then skip too_recent; continue; fi
  # Lecture des pods séparée du filtre : une lecture en échec bloque (échec fermé), elle ne vaut pas « non monté ».
  if ! mounted="$(mounted_claims)"; then skip pods_unreadable; continue; fi
  if grep -qFx -f <(printf '%s\n' "$claims") <<<"$mounted"; then skip mounted_by_pod; continue; fi

  report="$("$scan_cmd" "$sts" 2>/dev/null)" || report=""
  verdict="$(grep '^SCAN=' <<<"$report" | tail -n 1 || true)"
  loses="$(grep -E '^(LOSES|REFLOG|CHECK_ON_GITHUB)=' <<<"$report" | sed "s/^/ORPHAN_PVC=REVIEW sts=$sts /" || true)"
  if [[ -n "$loses" ]]; then echo "$loses"; broken=0; else broken="${broken:-1}"; fi
  if [[ "$verdict" != "SCAN=CLEAN" ]]; then skip "unpushed_work_or_unreadable(${verdict:-no_verdict})"; continue; fi
  if [[ "$(wc -l <<<"$loses" | tr -d ' ')" != 3 ]]; then skip review_unknown; continue; fi
  fingerprint="$(sha <<<"$loses")"
  if ((apply)) && [[ "$fingerprint" != "$approved" ]]; then skip "review_changed fingerprint=$fingerprint"; continue; fi

  # Relecture juste avant la suppression : l'état d'il y a quelques minutes ne vaut pas garde.
  live_now="$(live_statefulsets)" || { skip recheck_unreadable; continue; }
  if grep -qxF "$sts" <<<"$live_now"; then skip statefulset_recreated; continue; fi
  if ! mounted="$(mounted_claims)"; then skip pods_unreadable_recheck; continue; fi
  if grep -qFx -f <(printf '%s\n' "$claims") <<<"$mounted"; then skip mounted_by_pod_recheck; continue; fi

  if ((apply)); then
    claim_list=()
    while IFS= read -r claim; do claim_list+=("$claim"); done <<<"$claims"
    k delete pvc -n "$ns" "${claim_list[@]}" --wait=false >/dev/null
    echo "ORPHAN_PVC=DELETED sts=$sts reason=clean_orphan"
    deleted=$((deleted + 1))
  else
    echo "ORPHAN_PVC=WOULD_DELETE sts=$sts reason=clean_orphan fingerprint=$fingerprint"
    deleted=$((deleted + 1))
  fi
done <<<"$instances"

[[ -n "$only" || "$broken" != 1 ]] || fail no_scan_completed # aucun scan n'a pu lire son volume : Job en échec
echo "ORPHAN_JANITOR=PASS deleted=$deleted skipped=$skipped mode=$mode"
