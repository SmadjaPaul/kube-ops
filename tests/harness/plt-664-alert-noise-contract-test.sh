#!/usr/bin/env bash
# PLT-664 : le top 5 du bruit d'alertes (KubeJobFailed, InfoInhibitor,
# ArgoCDOrphanedResourcesPresent, KubeJobNotCompleted, KubePdbNotEnoughHealthyPods).
#
# Pourquoi : le classement
# `topk(6, sum by (alertname) (count_over_time(ALERTS{alertstate="firing"}[24h])))`
# (30/11/2026, RUNTIME, Prometheus local) plaçait cinq alertes au-dessus de
# Watchdog. Les etats qu'elles mesurent ne se corrigent pas seuls : un Job en
# echec conserve garde l'alarme allumee des jours, une alerte meta n'a aucune
# action a offrir, un etat d'orphelins conserve est un etat de reference, une PDB
# d'un seul pod ne peut pas etre violee. Le depot porte donc des regles qui
# couvrent la fenetre utile (echec recent, PDB multi-pods) et des retenues qui
# empechent les vieux echecs de rester dans le cluster.
#
# Controles (hors ligne : yq, jq ; aucun reseau, aucune ecriture dans le
# depot, aucun port fixe) :
#   1. les regles du chart remplacees par des regles du depot sont desactivees
#      (defaultRules.disabled) ;
#   2. les regles du depot portent les gardes de fenetre et de PDB multi-pods ;
#   3. la regle d'orphelins permanente est retiree, la regle de croissance reste ;
#   4. les CronJob des namespaces ou l'alerte a sonne sont bornes (historique
#      d'echecs a 1, TTL, deadline) ;
#   5. le receiver racine d'Alertmanager reste 'null' (les alertes info ne
#      notifient personne).
#
# Exception documentee : les deux CronJob de fumee de Home Assistant
# (ha-agent-mcp-smoke, ha-agent-music-smoke) et le drill Velero gardent leurs
# objets Job (journaux a lire, contrat tests/harness/ha-*-test.sh) ; leur alerte
# est bornee par la regle du depot, pas par la suppression du Job.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/plt-664.XXXXXX")"
trap 'rm -rf "$work"' EXIT

for tool in yq jq; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "PLT664_ALERT_NOISE=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "PLT664_ALERT_NOISE=FAIL $*" >&2
  exit 1
}

values="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml"
rules="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/batch-pdb-rules.yaml"
kustomization="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/kustomization.yaml"
argocd="$repo_root/k8s/infrastructure/monitoring/scrape-targets/argocd-monitoring.yaml"

# 1. Regles du chart desactivees : le depot les porte (ou n'a pas d'action).
for alert in KubeJobFailed KubeJobNotCompleted KubePdbNotEnoughHealthyPods InfoInhibitor; do
  value="$(yq -r ".defaultRules.disabled.$alert // \"absent\"" "$values")"
  [ "$value" = true ] ||
    fail "defaultRules.disabled.$alert vaut '$value' : la regle du chart doit etre desactivee (elle est remplacee par le depot)"
done

# 2. Regles du depot : fenetre de l'echec, plafond du Job bloque, PDB multi-pods.
[ -f "$rules" ] || fail "le fichier de regles du depot est absent : $rules"
grep -q 'batch-pdb-rules.yaml' "$kustomization" ||
  fail "batch-pdb-rules.yaml n'est pas importe par la kustomization prometheus-stack"
yq -o=json -I=0 '[.]' "$rules" >"$work/rules.json"

rule_expr() { # <nom d'alerte> : expression de la regle du depot, ou vide
  jq -r --arg a "$1" \
    '[.[] | select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(.alert == $a) | .expr] | first // ""' \
    "$work/rules.json"
}

expr="$(rule_expr KubeJobFailed)"
[ -n "$expr" ] || fail "KubeJobFailed n'est pas porte par une regle du depot"
grep -q 'kube_job_failed' <<<"$expr" || fail "KubeJobFailed : la metrique kube_job_failed est absente de l'expression"
grep -q 'kube_job_status_start_time' <<<"$expr" || fail "KubeJobFailed : la fenetre de l'echec (kube_job_status_start_time) est absente"
grep -q '21600' <<<"$expr" || fail "KubeJobFailed : la fenetre de 6 h (21600 s) est absente"

expr="$(rule_expr KubeJobNotCompleted)"
[ -n "$expr" ] || fail "KubeJobNotCompleted n'est pas porte par une regle du depot"
grep -q 'kube_job_status_active' <<<"$expr" || fail "KubeJobNotCompleted : kube_job_status_active est absent"
grep -q '86400' <<<"$expr" || fail "KubeJobNotCompleted : le plafond de 24 h (86400 s) est absent"

expr="$(rule_expr KubePdbNotEnoughHealthyPods)"
[ -n "$expr" ] || fail "KubePdbNotEnoughHealthyPods n'est pas porte par une regle du depot"
grep -q 'kube_poddisruptionbudget_status_expected_pods' <<<"$expr" ||
  fail "KubePdbNotEnoughHealthyPods : la garde expected_pods est absente"
grep -q '> 1' <<<"$expr" ||
  fail "KubePdbNotEnoughHealthyPods : une PDB d'un seul pod doit etre exclue (expected_pods > 1)"

# Fragmentation etcd : une seule alerte pour un fait. La regle du chart n'est
# coupee que si celle du depot existe et est chargee.
control_plane="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/control-plane-rules.yaml"
value="$(yq -r '.defaultRules.disabled.etcdDatabaseHighFragmentationRatio // "absent"' "$values")"
[ "$value" = true ] ||
  fail "defaultRules.disabled.etcdDatabaseHighFragmentationRatio vaut '$value' : doublon de EtcdDatabaseFragmented"
yq -r 'select(.kind == "PrometheusRule") | .spec.groups[].rules[].alert' "$control_plane" |
  grep -x 'EtcdDatabaseFragmented' >/dev/null || fail "la regle EtcdDatabaseFragmented doit rester"
# Seul un warning entre dans le digest du telephone (local_warnings_digest, homelab-infra).
severity="$(yq -r 'select(.kind == "PrometheusRule") | .spec.groups[].rules[] | select(.alert == "EtcdDatabaseFragmented") | .labels.severity // "absent"' "$control_plane")"
[ "$severity" = warning ] ||
  fail "EtcdDatabaseFragmented : severity vaut '$severity', 'warning' attendu (remplace la regle warning du chart)"
grep -q '^  - control-plane-rules.yaml$' "$kustomization" ||
  fail "control-plane-rules.yaml n'est pas importe par la kustomization prometheus-stack"
for alert in etcdDatabaseQuotaLowSpace etcdExcessiveDatabaseGrowth; do
  value="$(yq -r ".defaultRules.disabled.$alert // \"absent\"" "$values")"
  [ "$value" = absent ] || fail "$alert doit rester active (quota etcd)"
done

# 3. Orphelins Argo CD : l'etat permanent n'a pas d'action, la croissance si.
alert_names() { # <fichier> : noms d'alertes d'un PrometheusRule, un par ligne
  yq -r 'select(.kind == "PrometheusRule") | .spec.groups[].rules[].alert' "$1" | grep -v '^null$'
}
if alert_names "$argocd" | grep -qx 'ArgoCDOrphanedResourcesPresent'; then
  fail "la regle ArgoCDOrphanedResourcesPresent doit etre retiree (etat conserve sans action)"
fi
if ! alert_names "$argocd" | grep -qx 'ArgoCDOrphanedResourcesGrowing'; then
  fail "la regle ArgoCDOrphanedResourcesGrowing doit rester (croissance actionnable)"
fi
grep -q 'kube_ops:argocd_orphaned_resources_unique' "$argocd" ||
  fail "la regle d'enregistrement kube_ops:argocd_orphaned_resources_unique doit rester"

# 4. CronJob bornes. Colonnes : <fichier>|<CronJob>|<ttl attendu ou none>.
# Le TTL est dans jobTemplate (spec.jobTemplate.spec.ttlSecondsAfterFinished).
cronjobs=(
  "k8s/applications/automation/music-assistant/reconcile/cronjobs.yaml|ma-reconcile-plan|86400"
  "k8s/applications/automation/music-assistant/reconcile/cronjobs.yaml|ma-reconcile-apply|86400"
  "k8s/applications/automation/music-assistant/reconcile/cronjobs.yaml|ma-reconcile-resync|86400"
  "k8s/applications/automation/music-assistant/reconcile/cronjobs.yaml|ma-sync|86400"
  "k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml|ha-mcp-token-rotate|86400"
  "k8s/infrastructure/previews/sweeper.yaml|preview-sweeper|86400"
  "k8s/infrastructure/controllers/velero-ha-restore-drill/cronjob.yaml|ha-restore-drill|none"
  "k8s/applications/platform/optio/secret-sync.yaml|optio-secret-sync|86400"
  "k8s/applications/platform/optio/triage-watch.yaml|optio-triage-watch|86400"
  "k8s/applications/business/invoice-ninja/backup-logical.yaml|invoice-ninja-mysql-logical-backup|86400"
  "k8s/applications/business/invoice-ninja/restore-drill.yaml|invoice-ninja-mysql-restore-drill|86400"
)
for entry in "${cronjobs[@]}"; do
  IFS='|' read -r rel name ttl <<<"$entry"
  file="$repo_root/$rel"
  [ -f "$file" ] || fail "manifeste absent : $rel"
  hist="$(yq -r "select(.kind == \"CronJob\" and .metadata.name == \"$name\") | .spec.failedJobsHistoryLimit // \"absent\"" "$file")"
  [ "$hist" = 1 ] ||
    fail "$rel ($name) : failedJobsHistoryLimit vaut '$hist', 1 attendu (un seul echec conserve)"
  deadline="$(yq -r "select(.kind == \"CronJob\" and .metadata.name == \"$name\") | .spec.jobTemplate.spec.activeDeadlineSeconds // \"absent\"" "$file")"
  [ "$deadline" != absent ] && [ "$deadline" -le 43200 ] ||
    fail "$rel ($name) : activeDeadlineSeconds vaut '$deadline', une deadline < 12 h est attendue"
  actual="$(yq -r "select(.kind == \"CronJob\" and .metadata.name == \"$name\") | .spec.jobTemplate.spec.ttlSecondsAfterFinished // \"none\"" "$file")"
  [ "$actual" = "$ttl" ] ||
    fail "$rel ($name) : ttlSecondsAfterFinished vaut '$actual', '$ttl' attendu"
done

# 5. Le receiver racine reste nul : les alertes info ne notifient personne.
receiver="$(yq -r '.alertmanager.config.route.receiver // "absent"' "$values")"
[ "$receiver" = null ] || fail "le receiver racine d'Alertmanager vaut '$receiver', 'null' attendu"

# 6. PLT-995 : durees mesurees sur 7 jours contre les alertes Argo CD qui battent.
duration() { # <alerte> <champ>
  yq -r "select(.kind == \"PrometheusRule\") | .spec.groups[].rules[] | select(.alert == \"$1\") | .$2 // \"absent\"" "$argocd"
}
for entry in ArgoCDOrphanedResourcesGrowing:keep_firing_for:6h \
  ArgoCDApplicationDegraded:for:15m ArgoCDApplicationOutOfSync:keep_firing_for:30m; do
  IFS=: read -r alert field want <<<"$entry"
  got="$(duration "$alert" "$field")"
  [ "$got" = "$want" ] || fail "$alert : $field vaut '$got', '$want' attendu (PLT-995)"
done

echo "PLT664_ALERT_NOISE=PASS cronjobs=${#cronjobs[@]}"
