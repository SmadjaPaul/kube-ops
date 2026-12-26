#!/usr/bin/env bash
# PLT-666 : contrat de l'alerte VeleroBackupWithoutPodVolumes (backup Completed
# sans aucun PodVolumeBackup alors que des volumes sont attendus).
#
# Pourquoi : l'alerte VeleroBackupSkippedVolumes compte les avertissements
# "Skip pod volume" du serveur Velero (compteur Alloy). Un pod absent au moment
# du backup ne produit ni avertissement ni PodVolumeBackup : le backup est
# Completed et aucun volume n'est sauvegarde (cas reel du 25/11).
#
# Controles (statiques : python3, et le rendu partage de Authentik par
# kustomize/helm ; aucune ecriture dans le depot, aucun port fixe) : la regle existe, porte le label
# `release: kube-prometheus-stack` (sans lui Prometheus ne la charge pas) et un
# `runbook_url` dont l'ancre existe dans docs/operations/alert-runbooks.md ;
# son expression lit les deux compteurs Velero ; le matcher de Schedule couvre
# tous les Schedule de Git (seuls les Schedule sans volume sont exclus ; pour
# auth, la preuve est refaite sur le rendu a chaque passage) ; le
# PodMonitor du node-agent est active et garde la metrique lue (une regle qui
# lit une metrique coupee ne peut jamais sonner).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

command -v python3 >/dev/null 2>&1 || {
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES=BLOCKED missing_tool=python3" >&2
  exit 2
}

auth_render="$(cd "$repo_root" && bash scripts/lib/render-cache.sh render k8s/infrastructure/auth/authentik)" || {
  echo "VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL rendu de k8s/infrastructure/auth/authentik impossible" >&2
  exit 1
}

python3 -I - "$repo_root" "$auth_render" <<'PY'
import copy
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1])
AUTH_RENDER = Path(sys.argv[2])
AUTH_SCHEDULE = "velero-daily-auth"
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
EXCLUDE_ANNOTATION = "backup.velero.io/backup-volumes-excludes"
# Volumes que le fs-backup de Velero ne copie jamais (GetVolumesByPod, 1.18.5).
NEVER_COPIED = ("hostPath", "secret", "configMap", "projected", "downwardAPI")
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


def auth_docs():
    """Objets du namespace auth : rendu d'Authentik, plus tout manifeste brut qui le vise."""
    docs = [d for d in documents(AUTH_RENDER) if (d.get("metadata") or {}).get("namespace") == "auth"]
    for path in sorted(ROOT.glob("k8s/**/*.yaml")):
        if "/charts/" in str(path) or not re.search(r"namespace: *[\"']?auth\b", path.read_text(errors="ignore")):
            continue
        docs += [d for d in documents(path) if (d.get("metadata") or {}).get("namespace") == "auth"]
    return docs


def auth_copied_volumes(docs, template):
    """Volumes que le Schedule auth copierait (fs-backup par defaut) ; vide = aucun attendu."""
    if template.get("includedNamespaces") != ["auth"] or template.get("excludedNamespaces"):
        return ["namespaces du Schedule differents de [auth] : preuve a refaire"]
    if template.get("orLabelSelectors"):
        return ["orLabelSelectors ajoute au Schedule : preuve a refaire"]
    selector = template.get("labelSelector") or {}
    if selector != {"matchExpressions": [{"key": "cnpg.io/cluster", "operator": "DoesNotExist"}]}:
        return ["labelSelector du Schedule modifie : preuve a refaire"]
    copied, workloads = [], 0
    for doc in docs:
        kind, name = doc.get("kind"), (doc.get("metadata") or {}).get("name")
        if kind == "PersistentVolumeClaim":
            copied.append("PersistentVolumeClaim/%s" % name)
        if kind not in WORKLOAD_KINDS:
            continue
        workloads += 1
        spec = doc.get("spec") or {}
        if kind == "CronJob":
            spec = spec["jobTemplate"]["spec"]
        pod = doc if kind == "Pod" else spec.get("template") or {}
        annotations = (pod.get("metadata") or {}).get("annotations") or {}
        excluded = (annotations.get(EXCLUDE_ANNOTATION) or "").split(",")
        copied += ["%s/%s:volumeClaimTemplates" % (kind, name)] if spec.get("volumeClaimTemplates") else []
        for volume in (pod.get("spec") or {}).get("volumes") or []:
            if volume["name"] not in excluded and not any(key in volume for key in NEVER_COPIED):
                copied.append("%s/%s:%s" % (kind, name, volume["name"]))
    return copied if workloads else ["aucun workload dans le rendu d'Authentik : preuve impossible"]


def librechat_stopped():
    """Vrai tant que Git tient LibreChat et sa base a zero replica (D-2026-12-24-03)."""
    app = ROOT / "k8s/bootstrap/argocd-root/personal-librechat-application.yaml"
    values = next(documents(app))["spec"]["source"]["helm"]["valuesObject"]
    return values.get("replicaCount") == 0 and values["mongodb"].get("replicaCount") == 0


def vikunja_stopped():
    """Vrai tant que Git tient Vikunja a zero replica (PLT-1110)."""
    app = ROOT / "k8s/applications/catalog/vikunja/deployment.yaml"
    return next(d for d in documents(app) if d.get("kind") == "Deployment")["spec"].get("replicas") == 0


def schedules():
    """Schedule de Git : nom, application (backup-app) et volumes attendus."""
    optin = volume_optin_apps()
    auth = auth_docs()
    found = {}
    for path in sorted(SCHEDULE_DIR.glob("*.yaml")):
        for doc in documents(path):
            if doc.get("kind") != "Schedule":
                continue
            meta = doc.get("metadata") or {}
            template = (doc.get("spec") or {}).get("template") or {}
            app = (meta.get("labels") or {}).get("backup-app")
            fs = template.get("defaultVolumesToFsBackup") is True
            expects = fs or app in optin
            if meta.get("name") == AUTH_SCHEDULE:
                copied = auth_copied_volumes(auth, template)
                if copied:
                    print("%s attend des volumes : %s" % (AUTH_SCHEDULE, ", ".join(copied)), file=sys.stderr)
                expects = bool(copied)
            if meta.get("name") == "velero-daily-librechat" and librechat_stopped():
                expects = False
            if meta.get("name") == "velero-daily-vikunja" and vikunja_stopped():
                expects = False
            found[meta.get("name")] = {"app": app, "expects": expects}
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
    # Le compteur de PVB est ne a 1 par l'observation elle-meme : increase() y
    # vaut toujours 0. Un PVB recent se detecte par le nombre de series.
    if re.search(r"increase\(\s*%s" % re.escape(PVB_METRIC), expr):
        problems.append("alerte %s : increase() sur %s vaut toujours 0" % (ALERT, PVB_METRIC))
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
    relabelings = monitor.get("metricRelabelings") or []
    # Sans sourceLabels, la regex est comparee a une chaine vide : tout est jete (PLT-995).
    if any(r.get("action") == "keep" and r.get("sourceLabels") != ["__name__"] for r in relabelings):
        problems.append("metricRelabelings du PodMonitor node-agent : keep sans sourceLabels [__name__], toutes les series sont jetees")
    keeps = [r.get("regex") for r in relabelings if r.get("action") == "keep" and r.get("regex")]
    if keeps and not any(re.fullmatch(pattern, PVB_METRIC) for pattern in keeps):
        problems.append("%s est coupe par les metricRelabelings du PodMonitor : la regle ne peut jamais sonner" % PVB_METRIC)
    return problems


rule_docs = [d for d in documents(RULE_FILE) if d.get("kind") == "PrometheusRule"]
rule_doc = next((d for d in rule_docs if alert_rule(d)), rule_docs[0] if rule_docs else {})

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
without_monitor = copy.deepcopy(values)
without_monitor["metrics"]["nodeAgentPodMonitor"]["enabled"] = False
without_source = copy.deepcopy(values)
for relabeling in without_source["metrics"]["nodeAgentPodMonitor"]["metricRelabelings"]:
    relabeling.pop("sourceLabels", None)
for doc, vals, why in ((without_alert, values, "une regle absente"), (rule_doc, without_monitor, "un node-agent non scrape"), (rule_doc, without_source, "un keep sans sourceLabels")):
    if not check(doc, vals, sched, anchor_set):
        print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL self-test : %s a ete accepte" % why, file=sys.stderr)
        sys.exit(1)

# La preuve de auth tombe si le Schedule vise autre chose que le seul namespace auth.
auth_template = next(
    d["spec"]["template"] for p in sorted(SCHEDULE_DIR.glob("*.yaml")) for d in documents(p)
    if d.get("kind") == "Schedule" and d["metadata"]["name"] == AUTH_SCHEDULE
)
auth_objects = auth_docs()
if auth_copied_volumes(auth_objects, auth_template):
    print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL self-test : la preuve de auth ne tient plus", file=sys.stderr)
    sys.exit(1)
for change in (
    {"includedNamespaces": ["auth", "immich"]}, {"includedNamespaces": ["*"]}, {"includedNamespaces": None},
    {"excludedNamespaces": ["immich"]}, {"labelSelector": None}, {"orLabelSelectors": [{"matchLabels": {"a": "b"}}]},
):
    if not auth_copied_volumes(auth_objects, {**auth_template, **change}):
        print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=FAIL self-test : Schedule auth accepte avec %s" % change, file=sys.stderr)
        sys.exit(1)

print("VELERO_BACKUP_WITHOUT_POD_VOLUMES=PASS schedules=%d" % len(sched))
PY
