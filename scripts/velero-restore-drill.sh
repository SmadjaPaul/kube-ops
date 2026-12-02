#!/usr/bin/env bash
# Drill Velero paramétrable vers un namespace isolé, sans jamais pouvoir écraser la source.
#
# Trois sous-commandes, aucune n'écrit dans le cluster :
#   render    : écrit sur stdout les manifestes du drill (Namespace jetable, réseau
#               coupé, Restore avec namespaceMapping). Hors ligne, aucune lecture.
#   preflight : lecture seule (scripts/kubectl-ro.sh) : Backup Completed qui couvre la
#               source, namespace cible absent, modifier d'isolation PVC applicable.
#   verify    : lecture seule : Restore Completed sans erreur, chaque PodVolumeRestore
#               Completed avec autant d'octets que son PodVolumeBackup.
# L'application du rendu (kubectl create -f -) est un geste d'écriture, hors de ce script.
#
# Usage :
#   bash scripts/velero-restore-drill.sh render    --source NS --backup NOM [--target NS] [--stamp AAAAMMJJhhmmss]
#   bash scripts/velero-restore-drill.sh preflight --source NS --backup NOM [--target NS]
#   bash scripts/velero-restore-drill.sh verify    --restore NOM
# Cible par défaut : restore-<source>. Garde-fous (render et preflight) : cible différente
# de la source, cible de la forme restore-<nom>, source hors namespaces système, Backup
# d'un Schedule quotidien (velero-daily-<nom>-<horodatage>).
# Codes de sortie : 0 PASS, 1 FAIL, 2 usage refusé ou BLOCKED (lecture impossible).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VELERO_NS=velero
MODIFIER="restore-pvc-isolation"
# Ressources restaurées : de quoi recréer les pods et leurs volumes, pas les contrôleurs
# (aucun Deployment ni StatefulSet ne recrée de pod dans la cible), ni Service, ni route.
RESOURCES='["pods","persistentvolumeclaims","persistentvolumes","secrets","configmaps","serviceaccounts"]'
SYSTEM_NS_RE='^(kube-.*|velero|argocd|cnpg-system|cert-manager|external-secrets|longhorn-system|monitoring|gateway|cloudflared|default)$'

die() {
  echo "velero-restore-drill: $*" >&2
  exit 2
}

cmd="${1:-}"
[ -n "$cmd" ] || die "sous-commande requise : render | preflight | verify"
shift
source_ns=""
target_ns=""
backup=""
restore=""
stamp=""
while [ $# -gt 0 ]; do
  case "$1" in
    --source) [ $# -ge 2 ] || die "--source sans valeur"; source_ns="$2"; shift 2 ;;
    --target) [ $# -ge 2 ] || die "--target sans valeur"; target_ns="$2"; shift 2 ;;
    --backup) [ $# -ge 2 ] || die "--backup sans valeur"; backup="$2"; shift 2 ;;
    --restore) [ $# -ge 2 ] || die "--restore sans valeur"; restore="$2"; shift 2 ;;
    --stamp) [ $# -ge 2 ] || die "--stamp sans valeur"; stamp="$2"; shift 2 ;;
    *) die "argument inconnu : $1" ;;
  esac
done

# Garde-fous communs à render et preflight. Toute violation refuse (code 2) avant
# toute sortie de manifeste.
guard() {
  [ -n "$source_ns" ] || die "--source requis"
  [ -n "$backup" ] || die "--backup requis"
  [ -n "$target_ns" ] || target_ns="restore-$source_ns"
  [[ "$source_ns" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "source invalide : $source_ns"
  [[ "$source_ns" =~ $SYSTEM_NS_RE ]] && die "source système refusée : $source_ns"
  [[ "$source_ns" == restore-* ]] && die "source déjà jetable refusée : $source_ns"
  [ "$target_ns" != "$source_ns" ] && [ "$target_ns" != "$VELERO_NS" ] ||
    die "REFUS : la cible ($target_ns) ne peut pas être la source ni $VELERO_NS"
  [[ "$target_ns" =~ ^restore-[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] && [ "${#target_ns}" -le 63 ] ||
    die "REFUS : cible hors forme restore-<nom> : $target_ns"
  [[ "$backup" =~ ^velero-daily-[a-z0-9-]+-[0-9]{14}$ ]] ||
    die "backup hors forme velero-daily-<nom>-<AAAAMMJJhhmmss> : $backup"
}

render() {
  guard
  [ -n "$stamp" ] || stamp="$(date -u +%Y%m%d%H%M%S)"
  [[ "$stamp" =~ ^[0-9]{14}$ ]] || die "--stamp invalide : $stamp"
  local manifest
  manifest="$(jq -n --arg src "$source_ns" --arg dst "$target_ns" --arg b "$backup" --arg st "$stamp" \
    --arg vns "$VELERO_NS" --arg mod "$MODIFIER" --argjson res "$RESOURCES" '
    {apiVersion: "v1", kind: "List", items: [
      {apiVersion: "v1", kind: "Namespace",
       metadata: {name: $dst, labels: {
         "backup.smadja.dev/restore-drill": "true",
         "backup.smadja.dev/restore-source": $src,
         "pod-security.kubernetes.io/enforce": "baseline"}}},
      # Réseau coupé : aucun pod restauré ne joint la production ni Internet.
      {apiVersion: "cilium.io/v2", kind: "CiliumNetworkPolicy",
       metadata: {name: "restore-drill-deny-all", namespace: $dst},
       spec: {endpointSelector: {}, ingress: [{}], egress: [{}],
              enableDefaultDeny: {ingress: true, egress: true}}},
      {apiVersion: "velero.io/v1", kind: "Restore",
       metadata: {name: ("drill-" + $src + "-" + $st), namespace: $vns,
                  labels: {"backup.smadja.dev/restore-drill": "true",
                           "backup.smadja.dev/restore-source": $src}},
       spec: {
         backupName: $b,
         includedNamespaces: [$src],
         namespaceMapping: {($src): $dst},
         includedResources: $res,
         labelSelector: {matchExpressions: [{key: "cnpg.io/cluster", operator: "DoesNotExist"}]},
         restorePVs: true,
         existingResourcePolicy: "none",
         resourceModifier: {kind: "ConfigMap", name: $mod}}}]}')"
  # Contrôle final du rendu : un seul Restore, limité à la source, toujours remappé ailleurs.
  jq -e --arg src "$source_ns" '
    [.items[] | select(.kind == "Restore")] as $r
    | ($r | length) == 1
      and ($r[0].spec.includedNamespaces == [$src])
      and (($r[0].spec.namespaceMapping | keys) == [$src])
      and ($r[0].spec.namespaceMapping[$src] != $src)' <<<"$manifest" >/dev/null ||
    die "REFUS : rendu non sûr"
  printf '%s\n' "$manifest"
}

read_session() {
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/kube-read.sh"
  work="$(mktemp -d "${TMPDIR:-/tmp}/velero-restore-drill.XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  kro_session_begin "$work"
}

blocked() {
  printf 'VELERO_DRILL_REASON=blocked_%s\n%s=BLOCKED\n' "$1" "$2"
  exit 2
}

preflight() {
  guard
  read_session
  local fails=0
  fail() { echo "VELERO_DRILL_CHECK=FAIL $*"; fails=$((fails + 1)); }
  pass() { echo "VELERO_DRILL_CHECK=PASS $*"; }

  kro get backups.velero.io "$backup" -n "$VELERO_NS" -o json >"$work/backup.json" 2>/dev/null ||
    blocked lecture_backup PREFLIGHT
  if [ "$(jq -r '.status.phase // ""' "$work/backup.json")" = Completed ]; then
    pass "backup $backup Completed"
  else
    fail "backup $backup phase=$(jq -r '.status.phase // "absent"' "$work/backup.json")"
  fi
  if jq -e --arg s "$source_ns" '(.spec.includedNamespaces // []) | index($s) != null' "$work/backup.json" >/dev/null; then
    pass "backup couvre $source_ns"
  else
    fail "backup ne couvre pas $source_ns"
  fi

  kro get namespaces -o json >"$work/ns.json" 2>/dev/null || blocked lecture_namespaces PREFLIGHT
  if jq -e --arg t "$target_ns" 'any(.items[]; .metadata.name == $t)' "$work/ns.json" >/dev/null; then
    fail "namespace cible $target_ns existe déjà (nettoyer le drill précédent)"
  else
    pass "namespace cible $target_ns absent"
  fi

  kro get configmap "$MODIFIER" -n "$VELERO_NS" -o json >"$work/modifier.json" 2>/dev/null ||
    blocked lecture_modifier PREFLIGHT
  # La règle PVC (volumeName retiré) s applique au namespace d origine des objets.
  if jq -r '.data["resource-modifier.yaml"] // ""' "$work/modifier.json" |
    yq -o=json '.' | jq -e --arg s "$source_ns" '
      any(.resourceModifierRules[];
        .conditions.groupResource == "persistentvolumeclaims"
        and ((.conditions.namespaces // []) | index($s) != null)
        and ((.mergePatches // []) | any(.patchData | test("\"volumeName\"[[:space:]]*:[[:space:]]*null"))))' >/dev/null; then
    pass "$MODIFIER retire volumeName pour $source_ns"
  else
    fail "$MODIFIER ne retire pas volumeName pour $source_ns (le PVC restauré pourrait viser le PV de production)"
  fi

  if [ "$fails" -eq 0 ]; then
    echo "PREFLIGHT=PASS"
  else
    echo "PREFLIGHT=FAIL"
    exit 1
  fi
}

verify() {
  [ -n "$restore" ] || die "--restore requis"
  [[ "$restore" =~ ^drill-[a-z0-9-]+-[0-9]{14}$ ]] || die "restore hors forme drill-<source>-<horodatage> : $restore"
  read_session
  kro get restores.velero.io "$restore" -n "$VELERO_NS" -o json >"$work/restore.json" 2>/dev/null ||
    blocked lecture_restore VERIFY
  local b phase errors
  b="$(jq -r '.spec.backupName // ""' "$work/restore.json")"
  phase="$(jq -r '.status.phase // ""' "$work/restore.json")"
  errors="$(jq -r '.status.errors // 0' "$work/restore.json")"
  kro get podvolumerestores.velero.io -n "$VELERO_NS" -l "velero.io/restore-name=$restore" -o json \
    >"$work/pvr.json" 2>/dev/null || blocked lecture_pvr VERIFY
  kro get podvolumebackups.velero.io -n "$VELERO_NS" -l "velero.io/backup-name=$b" -o json \
    >"$work/pvb.json" 2>/dev/null || blocked lecture_pvb VERIFY
  jq -n --slurpfile r "$work/pvr.json" --slurpfile p "$work/pvb.json" \
    --arg restore "$restore" --arg phase "$phase" --argjson errors "$errors" '
    ($p[0].items // [] | map({key: ((.spec.pod.name // "") + "/" + (.spec.volume // "")),
       value: (.status.progress.totalBytes // 0)}) | from_entries) as $pvb
    | ($r[0].items // [] | map({pod: (.spec.pod.name // ""), volume: (.spec.volume // ""),
        phase: (.status.phase // ""), bytes: (.status.progress.totalBytes // 0)})) as $pvr
    | [$pvr[] | . + {backup_bytes: ($pvb[.pod + "/" + .volume] // null)}
        | . + {ok: (.phase == "Completed" and .backup_bytes != null and .bytes == .backup_bytes)}] as $vols
    | {restore: $restore, phase: $phase, errors: $errors, volumes: $vols,
       status: (if $phase == "Completed" and $errors == 0 and ($vols | length) > 0 and all($vols[]; .ok)
                then "PASS" else "FAIL" end)}' >"$work/verdict.json"
  jq -c '.volumes[]' "$work/verdict.json" | sed 's/^/VELERO_DRILL_VOLUME=/'
  printf 'VELERO_DRILL_RESTORE=%s\nVELERO_DRILL_RESTORE_PHASE=%s\nVELERO_DRILL_RESTORE_ERRORS=%s\n' \
    "$restore" "$phase" "$errors"
  local status
  status="$(jq -r '.status' "$work/verdict.json")"
  echo "VERIFY=$status"
  [ "$status" = PASS ]
}

case "$cmd" in
  render) render ;;
  preflight) preflight ;;
  verify) verify ;;
  *) die "sous-commande inconnue : $cmd" ;;
esac
