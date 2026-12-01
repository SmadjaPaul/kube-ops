#!/usr/bin/env bash
# PLT-666 : contrat de l'alerte VeleroBackupWithoutPodVolumes (backup Completed
# sans aucun PodVolumeBackup alors que des volumes sont attendus).
#
# Pourquoi : l'alerte VeleroBackupSkippedVolumes compte les avertissements
# "Skip pod volume" du serveur Velero (compteur Alloy). Un pod absent au moment
# du backup ne produit ni avertissement ni PodVolumeBackup : le backup est
# Completed et aucun volume n'est sauvegarde (cas reel du 25/11).
#
# Controles (statiques, hors ligne : python3 ; aucun reseau, aucune ecriture
# dans le depot, aucun port fixe) :
#   1. la regle existe, porte le label `release: kube-prometheus-stack` (sans
#      lui Prometheus ne la charge pas), un `runbook_url` dont l'ancre existe
#      dans docs/operations/alert-runbooks.md, et un `severity` ;
#   2. son expression lit le compteur de backups reussis du serveur Velero et le
#      compteur de PodVolumeBackup termines du node-agent ;
#   3. le matcher de Schedule couvre tous les Schedule de Git, et le seul
#      Schedule qui n'attend aucun volume (velero-daily-databases) est exclu ;
#   4. le PodMonitor du node-agent est active et garde la metrique lue par la
#      regle : une regle qui lit une metrique coupee ne peut jamais sonner.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

command -v python3 >/dev/null 2>&1 || {
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES=BLOCKED missing_tool=python3" >&2
  exit 2
}

python3 -I - "$repo_root" <<'PY'
import copy
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1])
RULE_FILE = ROOT / "k8s/infrastructure/controllers/velero/prometheusrule.yaml"
VALUES_FILE = ROOT / "k8s/infrastructure/controllers/velero/values.yaml"
SCHEDULE_DIR = ROOT / "k8s/infrastructure/controllers/velero/schedules"
RUNBOOK_FILE = ROOT / "docs/operations/alert-runbooks.md"

ALERT = "VeleroBackupWithoutPodVolumes"
SERVER_METRIC = "velero_backup_success_total"
PVB_METRIC = "podVolume_pod_volume_operation_latency_seconds_count"
# Un Schedule attend des volumes si son backup les demande tous
# (defaultVolumesToFsBackup) ou si un de ses pods les demande (annotation de
# pod backup.velero.io/backup-volumes).
VOLUME_ANNOTATION = "backup.velero.io/backup-volumes"
WORKLOAD_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job", "CronJob", "Pod")


def documents(path):
    """Documents YAML d'un fichier ; un fichier illisible (template Helm) est ignore."""
    try:
        for doc in yaml.safe_load_all(path.read_text(errors="ignore")):
            if isinstance(doc, dict):
                yield doc
    except yaml.YAMLError:
        return


def volume_optin_apps():
    """Applications dont un pod demande la sauvegarde de volumes (annotation)."""
    apps = set()
    for path in sorted(ROOT.glob("k8s/**/*.yaml")):
        text = path.read_text(errors="ignore")
        if VOLUME_ANNOTATION not in text:
            continue
        for doc in documents(path):
            if doc.get("kind") not in WORKLOAD_KINDS:
                continue
            meta = (doc.get("spec") or {}).get("template", {}).get("metadata") or {}
            if doc.get("kind") == "Pod":
                meta = doc.get("metadata") or {}
            annotations = meta.get("annotations") or {}
            if VOLUME_ANNOTATION not in annotations:
                continue
            labels = meta.get("labels") or {}
            name = labels.get("app.kubernetes.io/name")
            if name:
                apps.add(name)
    return apps


def schedules():
    """Schedule de Git : nom, application (backup-app) et volumes attendus."""
    optin = volume_optin_apps()
    found = {}
    for path in sorted(SCHEDULE_DIR.glob("*.yaml")):
        for doc in documents(path):
            if doc.get("kind") != "Schedule":
                continue
            meta = doc.get("metadata") or {}
            template = (doc.get("spec") or {}).get("template") or {}
            app = (meta.get("labels") or {}).get("backup-app")
            fs = template.get("defaultVolumesToFsBackup") is True
            found[meta.get("name")] = {"app": app, "expects": fs or app in optin}
    return found


def anchors():
    """Ancres GitHub des titres de docs/operations/alert-runbooks.md."""
    found = set()
    for line in RUNBOOK_FILE.read_text().splitlines():
        match = re.match(r"^#{1,6}\s+(.*?)\s*$", line)
        if match:
            found.add(re.sub(r"[^\w\- ]", "", match.group(1).lower()).replace(" ", "-"))
    return found


def alert_rule(rule_doc):
    for group in ((rule_doc.get("spec") or {}).get("groups") or []):
        for rule in group.get("rules") or []:
            if rule.get("alert") == ALERT:
                return rule
    return None


def check(rule_doc, values, sched, anchor_set):
    problems = []
    meta = (rule_doc or {}).get("metadata") or {}
    if (meta.get("labels") or {}).get("release") != "kube-prometheus-stack":
        problems.append("PrometheusRule sans label release=kube-prometheus-stack : Prometheus ne la chargerait pas")
    rule = alert_rule(rule_doc)
    if rule is None:
        problems.append("alerte %s absente de %s" % (ALERT, RULE_FILE.relative_to(ROOT)))
        return problems
    annotations = rule.get("annotations") or {}
    url = annotations.get("runbook_url") or ""
    if "alert-runbooks.md#" not in url:
        problems.append("alerte %s : runbook_url sans ancre vers alert-runbooks.md" % ALERT)
    elif url.split("#", 1)[1] not in anchor_set:
        problems.append("alerte %s : ancre #%s absente de docs/operations/alert-runbooks.md" % (ALERT, url.split("#", 1)[1]))
    if not (rule.get("labels") or {}).get("severity"):
        problems.append("alerte %s : aucun label severity" % ALERT)
    expr = rule.get("expr") or ""
    if SERVER_METRIC not in expr:
        problems.append("alerte %s : l'expression ne lit pas %s" % (ALERT, SERVER_METRIC))
    if PVB_METRIC not in expr:
        problems.append("alerte %s : l'expression ne lit pas %s" % (ALERT, PVB_METRIC))
    # 3. le matcher de Schedule couvre tous les Schedule de Git.
    positive = re.search(r'schedule=~"([^"]+)"', expr)
    negative = re.findall(r'schedule!="([^"]+)"', expr)
    if not positive:
        problems.append("alerte %s : aucun matcher schedule=~ dans l'expression" % ALERT)
    else:
        pattern = re.compile(positive.group(1))
        for name in sorted(sched):
            if not pattern.fullmatch(name):
                problems.append("alerte %s : le Schedule %s de Git n'est pas couvert par %s" % (ALERT, name, positive.group(1)))
    excluded = {name for name, info in sched.items() if not info["expects"]}
    if set(negative) != excluded:
        problems.append("alerte %s : schedules exclus %s, attendu %s (seuls les schedules sans volume sont exclus)" % (ALERT, sorted(negative), sorted(excluded)))
    # 4. le node-agent est scrape et la metrique lue survit aux relabelings.
    metrics = (values or {}).get("metrics") or {}
    monitor = metrics.get("nodeAgentPodMonitor") or {}
    if monitor.get("enabled") is not True:
        problems.append("metrics.nodeAgentPodMonitor n'est pas active : %s n'est jamais scrape" % PVB_METRIC)
    if (monitor.get("additionalLabels") or {}).get("release") != "kube-prometheus-stack":
        problems.append("metrics.nodeAgentPodMonitor : label release=kube-prometheus-stack absent, Prometheus ne le selectionnerait pas")
    keeps = [r.get("regex") for r in (monitor.get("metricRelabelings") or []) if r.get("action") == "keep" and r.get("regex")]
    if keeps and not any(re.fullmatch(pattern, PVB_METRIC) for pattern in keeps):
        problems.append("%s est coupe par les metricRelabelings du PodMonitor : la regle ne peut jamais sonner" % PVB_METRIC)
    return problems


rule_docs = [d for d in documents(RULE_FILE) if d.get("kind") == "PrometheusRule"]
rule_doc = None
for candidate in rule_docs:
    if alert_rule(candidate):
        rule_doc = candidate
        break
if rule_doc is None:
    rule_doc = rule_docs[0] if rule_docs else {}

values = yaml.safe_load(VALUES_FILE.read_text()) or {}
sched = schedules()
anchor_set = anchors()

problems = check(rule_doc, values, sched, anchor_set)
if problems:
    for problem in problems:
        print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL %s" % problem, file=sys.stderr)
    sys.exit(1)

# Cas negatifs : les garde-fous doivent refuser un cas casse.
without_alert = copy.deepcopy(rule_doc)
for group in without_alert["spec"]["groups"]:
    group["rules"] = [r for r in group["rules"] if r.get("alert") != ALERT]
if not check(without_alert, values, sched, anchor_set):
    print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL self-test : une regle absente a ete acceptee", file=sys.stderr)
    sys.exit(1)

without_monitor = copy.deepcopy(values)
without_monitor["metrics"]["nodeAgentPodMonitor"]["enabled"] = False
if not check(rule_doc, without_monitor, sched, anchor_set):
    print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL self-test : un node-agent non scrape a ete accepte", file=sys.stderr)
    sys.exit(1)

print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=PASS schedules=%d" % len(sched))
PY
