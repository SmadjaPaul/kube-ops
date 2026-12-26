#!/usr/bin/env bash
# PLT-538 (lot 2a) : les familles cAdvisor et kubernetes_feature_enabled coupees
# n'ont aucun lecteur dans le depot.
#
# Perimetre (PLT-460 lot 2a) :
#   - cAdvisor (endpoint /metrics/cadvisor du ServiceMonitor kubelet) :
#     container_memory_failcnt, container_pressure_{cpu,io}_{stalled,waiting}_seconds_total,
#     container_oom_events_total, container_memory_kernel_usage,
#     container_memory_total_inactive_file_bytes ;
#   - kubernetes_feature_enabled (kubelet /metrics et apiserver).
#
# Contrat verifie (statique, aucun acces cluster, aucun rendu Helm) :
#   1. chaque famille du perimetre est couverte par une relabeling `drop`
#      ancree (Prometheus ancre la regex) sur le bon endpoint :
#      - les familles cAdvisor par kubelet-cardinality-patch.json, dont l'op
#        `test` garantit que l'endpoint 1 est bien /metrics/cadvisor ;
#      - kubernetes_feature_enabled par les values Helm du kubelet ET par
#        kube-apiserver-cardinality-patch.json ;
#   2. aucune de ces familles n'est lue par une regle, une alerte, un tableau
#      de bord, un autoscaler ou un script du depot (docs/operations/telemetry-policy.md,
#      principe 4). Les seules mentions autorisees sont les regles de drop
#      verifiees en 1 et la documentation de la politique de telemetrie.
#
# Lot 2b (PLT-470) : memes deux garanties pour des familles cAdvisor, sondes
# kubelet, apiserver (etcd client, flowcontrol), Longhorn, Loki et Optio.
#
# Lot 3 (PLT-663) : une source peut etre coupee par une allow-list de relabeling
# (action `keep`) au lieu d'une liste de `drop` : la famille qui n'est pas dans
# l'allow-list n'est plus ingeree. Le contrat couvre alors les deux formes :
#   - passerelle Agentgateway : le tableau de bord lit les sommes de
#     l'histogramme de jetons et le compteur de requetes, la mesure de bascule
#     Pi (agent-harness docs/optio-pi-bascule.md) lit son compteur
#     d'observations ; seuls les buckets n'ont plus de lecteur ;
#   - Longhorn : seules les familles lues (etat de sauvegarde, robustesse et
#     debit des volumes, profondeur de workqueue) survivent a l'allow-list.
#
# Lot 4 (PLT-702) : les metriques Hubble (Cilium 1.20), 36 % du head series.
# Le contrat couvre deux formes de coupe et un interdit :
#   - a la source : un groupe de metriques de l'agent n'est plus active
#     (port-distribution), la famille n'est donc plus produite ;
#   - par relabeling : une regle `drop` du ServiceMonitor hubble retire une
#     famille entiere (les deux familles DNS sans lecteur) ;
#   - interdit : aucune regle `labeldrop` sur le ServiceMonitor hubble. Deux
#     compteurs qui ne different que par l'etiquette retiree deviennent la meme
#     serie, et Prometheus rejette l'un des deux au lieu de les additionner.
# Les familles et etiquettes lues par les lecteurs du depot (scripts,
# skills, runbooks, documentation) sont verifiees comme survivantes, et les
# tableaux de bord embarques du chart Cilium (qui lisent les familles coupees)
# sont desactives.
#
# L'endpoint cAdvisor sort du perimetre : le chart kube-prometheus-stack coupe
# deja par defaut `container_spec_*`, `container_tasks_state` et
# `container_cpu_cfs_throttled_seconds_total` (valeurs rendues du chart), et
# les familles qui survivent sont lues ou citees par le depot.
#
# PLT-1115 : a l'inverse, la serie des jetons par cle doit rester produite (regle chargee par Kustomize) et exportee
# vers Grafana Cloud (match[] d'Alloy) sous le meme nom.
#
# Les cas negatifs (famille lue, famille non coupee, regex non ancree) doivent
# etre refuses.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

command -v python3 >/dev/null 2>&1 || { echo 'MONITORING_CARDINALITY_DROP=BLOCKED missing_tool=python3' >&2; exit 2; }
command -v git >/dev/null 2>&1 || { echo 'MONITORING_CARDINALITY_DROP=BLOCKED missing_tool=git' >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/monitoring-cardinality-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

python3 -I - "$repo_root" <<'PY'
import json
import re
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1])

PROM_ROOT = "k8s/infrastructure/monitoring/prometheus-stack"
KUBELET_PATCH = f"{PROM_ROOT}/kubelet-cardinality-patch.json"
APISERVER_PATCH = f"{PROM_ROOT}/kube-apiserver-cardinality-patch.json"
VALUES = f"{PROM_ROOT}/values.yaml"
KUSTOMIZATION = f"{PROM_ROOT}/kustomization.yaml"
THIS_TEST = "tests/harness/monitoring-cardinality-drop-test.sh"
POLICY_DOC = "docs/operations/telemetry-policy.md"
GATEWAY_MONITOR = "k8s/infrastructure/monitoring/scrape-targets/agentgateway-podmonitor.yaml"

# --- perimetre PLT-538 lot 2a ------------------------------------------------

CADVISOR_FAMILIES = (
    "container_memory_failcnt",
    "container_pressure_cpu_stalled_seconds_total",
    "container_pressure_cpu_waiting_seconds_total",
    "container_pressure_io_stalled_seconds_total",
    "container_pressure_io_waiting_seconds_total",
    "container_oom_events_total",
    "container_memory_kernel_usage",
    "container_memory_total_inactive_file_bytes",
)
FEATURE_FAMILIES = ("kubernetes_feature_enabled",)
# --- perimetre PLT-470 lot 2b -------------------------------------------------

LOT2B_CADVISOR = (
    "container_fs_reads_total",
    "container_fs_writes_total",
    "container_memory_cache",
    "container_memory_rss",
    "container_memory_swap",
    "container_pressure_memory_stalled_seconds_total",
    "container_pressure_memory_waiting_seconds_total",
)
LOT2B_APISERVER = (
    "etcd_requests_total",
    "etcd_request_duration_seconds_sum",
    "etcd_request_duration_seconds_count",
    "apiserver_flowcontrol_request_execution_seconds_bucket",
    "apiserver_flowcontrol_request_wait_duration_seconds_bucket",
)
LOT2B_PROBES = (
    "prober_probe_duration_seconds_bucket",
    "prober_probe_duration_seconds_sum",
    "prober_probe_duration_seconds_count",
)
LOT2B_LONGHORN = (
    "longhorn_workqueue_queue_duration_seconds_bucket",
    "longhorn_workqueue_work_duration_seconds_bucket",
)
LOT2B_LOKI = (
    "loki_request_message_bytes_bucket",
    "loki_response_message_bytes_bucket",
    "loki_tsdb_shipper_table_sync_latency_seconds_bucket",
    "loki_tsdb_shipper_query_wait_time_seconds_bucket",
)
LOT2B_OPTIO = (
    "http_server_request_duration_seconds_bucket",
    "http_server_request_duration_bucket",
    "http_client_request_duration_bucket",
    "optio_task_cost_usd_bucket",
    "optio_task_tokens_bucket",
)
# --- perimetre PLT-663 lot 3 -------------------------------------------------

# cAdvisor : plus dans le perimetre (le chart coupe deja ces familles).
# Passerelle Agentgateway : le tableau de bord lit les sommes de
# l'histogramme de jetons et le compteur de requetes. La mesure de bascule Pi
# (agent-harness docs/optio-pi-bascule.md, lecteur hors de ce depot) lit le
# compteur d'observations : requetes et entree moyenne par requete (sum/count).
# Les buckets, qui portent le poids de l'histogramme, restent coupes.
GATEWAY_CUT = (
    "agentgateway_gen_ai_client_token_usage_bucket",
)
GATEWAY_KEPT = (
    "agentgateway_gen_ai_client_token_usage_count",
    "agentgateway_gen_ai_client_token_usage_sum",
    "agentgateway_requests_total",
)
# Longhorn : allow-list, seules les familles lues par le depot survivent.
LONGHORN_CUT = (
    "longhorn_backup_actual_size_bytes",
    "longhorn_backup_uploaded_data_size_bytes",
    "longhorn_engine_state",
    "longhorn_replica_state",
    "longhorn_rest_client_request_duration_seconds_bucket",
    "longhorn_setting",
    "longhorn_volume_frontend",
    "longhorn_volume_replica_count",
    "longhorn_volume_state",
)
LONGHORN_KEPT = (
    "longhorn_backup_state",
    # PLT-997 : le niveau de remplissage du cache de providers OpenTofu des
    # jobs homelab-infra (ci-tf-plugin-cache-rules.yaml).
    "longhorn_volume_actual_size_bytes",
    "longhorn_volume_capacity_bytes",
    "longhorn_volume_read_throughput",
    "longhorn_volume_robustness",
    "longhorn_volume_write_throughput",
    "longhorn_workqueue_depth",
)
# --- perimetre PLT-702 lot 4 : Hubble ---------------------------------------

CILIUM_VALUES = "k8s/infrastructure/network/cilium/values.yaml"

# Groupes de metriques Hubble (Cilium 1.20) et familles qu'ils produisent.
HUBBLE_GROUP_FAMILIES = {
    "dns": (
        "hubble_dns_queries_total",
        "hubble_dns_responses_total",
        "hubble_dns_response_types_total",
    ),
    "drop": ("hubble_drop_total",),
    "flow": ("hubble_flows_processed_total",),
    "port-distribution": ("hubble_port_distribution_total",),
    "tcp": ("hubble_tcp_flags_total",),
}
# Familles coupees : aucun lecteur dans le depot (regles, alertes, tableaux de
# bord, autoscalers, scripts, skills et documentation). port-distribution
# disparait a la source (groupe desactive), les deux familles DNS par une
# regle `drop` du ServiceMonitor hubble.
HUBBLE_CUT = (
    "hubble_dns_queries_total",
    "hubble_dns_response_types_total",
    "hubble_port_distribution_total",
)
# Familles conservees : lues par scripts/egress-why.sh, le skill cilium-hubble
# et les runbooks (docs/runbooks/egress-why.md, music-assistant-polyfin.md).
HUBBLE_KEPT = (
    "hubble_drop_total",
    "hubble_dns_responses_total",
    "hubble_flows_processed_total",
    "hubble_lost_events_total",
)
# PLT-876 : la seule coupe partielle de flows_processed. La regle est figee :
# l'elargir a un verdict de refus ou a un autre namespace doit echouer ici.
HUBBLE_KOPIA_RULE = (
    "hubble_flows_processed_total;velero;"
    ".*-kopia-maintain-job-[0-9]+;(FORWARDED|REDIRECTED)"
)
# Options d'export exigees par les lecteurs (labelsContext, destinationContext).
HUBBLE_REQUIRED_OPTIONS = {
    "hubble_drop_total": {
        "labelsContext": ("source_namespace", "source_workload"),
        "destinationContext": ("dns",),
    },
    "hubble_dns_responses_total": {
        "labelsContext": ("source_namespace", "source_workload"),
    },
    "hubble_flows_processed_total": {
        "labelsContext": ("source_namespace", "source_workload"),
    },
}

# fichier -> (cle des relabelings, familles coupees, familles conservees)
RELABEL_FILES = {
    "k8s/infrastructure/storage/longhorn/values.yaml": (
        "metrics.serviceMonitor.metricRelabelings",
        LOT2B_LONGHORN + LONGHORN_CUT,
        LONGHORN_KEPT,
    ),
    "k8s/infrastructure/monitoring/loki/values.yaml": (
        "monitoring.serviceMonitor.metricRelabelings",
        LOT2B_LOKI,
        ("loki_request_duration_seconds_bucket",),
    ),
    "k8s/applications/platform/optio/servicemonitor.yaml": (
        "spec.endpoints.0.metricRelabelings",
        LOT2B_OPTIO,
        (
            "optio_task_duration_seconds_bucket",
            "optio_task_cost_usd_sum",
            "optio_task_tokens_sum",
        ),
    ),
    GATEWAY_MONITOR: (
        "spec.podMetricsEndpoints.0.metricRelabelings",
        GATEWAY_CUT,
        GATEWAY_KEPT,
    ),
    # Hubble : les deux familles DNS sans lecteur sont retirees par une regle
    # `drop` ; port-distribution est coupe a la source (groupe desactive,
    # verifie dans le bloc Hubble plus bas).
    CILIUM_VALUES: (
        "hubble.metrics.serviceMonitor.metricRelabelings",
        ("hubble_dns_queries_total", "hubble_dns_response_types_total"),
        HUBBLE_KEPT,
    ),
}
# Familles voisines qui ont un lecteur : aucune regle ci-dessus ne les coupe.
KEPT_FAMILIES = (
    "container_fs_writes_bytes_total",
    "container_memory_working_set_bytes",
    "container_cpu_usage_seconds_total",
    "container_cpu_cfs_periods_total",
    "container_cpu_cfs_throttled_periods_total",
    "prober_probe_total",
    "loki_request_duration_seconds_bucket",
    "optio_task_duration_seconds_bucket",
    "optio_task_cost_usd_sum",
    "optio_task_tokens_sum",
    "etcd_request_errors_total",
) + GATEWAY_KEPT + LONGHORN_KEPT + HUBBLE_KEPT
SCOPED_FAMILIES = (
    CADVISOR_FAMILIES
    + FEATURE_FAMILIES
    + LOT2B_CADVISOR
    + LOT2B_APISERVER
    + LOT2B_PROBES
    + HUBBLE_CUT
    + tuple(f for _, cut, _ in RELABEL_FILES.values() for f in cut)
)

# Racines ou un lecteur (PromQL) peut vivre.
CORPUS_ROOTS = (
    "k8s",
    "scripts",
    "docs",
    "website",
    "tests",
    "integrations",
    "policy",
    ".github",
    ".agents",
)
# Fichiers exclus du corpus de lecteurs : ils portent les regles de drop
# (verifiees par la couverture), ou ils nomment les familles sans les lire.
CORPUS_EXCLUDED = {
    KUBELET_PATCH,
    APISERVER_PATCH,
    POLICY_DOC,
    THIS_TEST,
}
# Cles Helm qui ne portent que des relabelings (metricRelabelings et
# variantes) : leur contenu est une regle de drop, jamais une lecture.
RELABELING_KEYS = (
    "metricRelabelings",
    "cAdvisorMetricRelabelings",
    "probesMetricRelabelings",
    "resourceMetricRelabelings",
    "relabelings",
)

failures = []


def fail(message):
    failures.append(message)


# --- 1. les regles de drop ---------------------------------------------------


def rules_from_ops(ops, endpoint):
    """Regles `drop` ajoutees par un patch JSON sur un endpoint donne.

    Leve ValueError si l'endpoint porte autre chose qu'un drop : une regle de
    relabeling qui n'est pas un drop ne retire pas la serie.
    """
    rules = []
    for op in ops:
        if op.get("op") != "add":
            continue
        if op.get("path") != f"/spec/endpoints/{endpoint}/metricRelabelings/-":
            continue
        value = op.get("value") or {}
        if value.get("action") != "drop":
            raise ValueError(f"relabeling non-drop sur l'endpoint {endpoint} : {value}")
        if not value.get("regex"):
            raise ValueError(f"regle drop sans regex sur l'endpoint {endpoint} : {value}")
        rules.append(value["regex"])
    return rules


def patch_drop_rules(path, endpoint):
    ops = json.loads((ROOT / path).read_text())
    return rules_from_ops(ops, endpoint)


def patch_tested_path(path, endpoint):
    """Chemin garanti par un op `test` du patch JSON (None si absent)."""
    for op in json.loads((ROOT / path).read_text()):
        if op.get("op") == "test" and op.get("path") == f"/spec/endpoints/{endpoint}/path":
            return op.get("value")
    return None


def values_node(dotted_path, source=VALUES):
    """Noeud d'un chemin Helm (values.yaml) ou d'un manifeste."""
    node = yaml.safe_load((ROOT / source).read_text())
    for part in dotted_path.split("."):
        if isinstance(node, list) and part.isdigit() and int(part) < len(node):
            node = node[int(part)]
            continue
        if not isinstance(node, dict) or part not in node:
            raise ValueError(f"{source}: cle absente : {dotted_path}")
        node = node[part]
    return node


def values_relabelings(dotted_path, source=VALUES):
    """Entrees de relabeling d'un chemin Helm (values.yaml) ou d'un manifeste."""
    return list(values_node(dotted_path, source) or [])


def split_rules(entries):
    """(regles drop, regles keep, regles labeldrop) d'une liste de relabelings.

    Leve ValueError sur une action inconnue ou une regle sans regex : une
    relabeling qui ne porte ni `drop` ni `keep` ni `labeldrop` ne retire pas
    la serie et ne prouve rien.
    """
    drops = []
    keeps = []
    labeldrops = []
    for entry in entries:
        action = entry.get("action")
        if action not in ("drop", "keep", "labeldrop"):
            raise ValueError(f"action de relabeling inconnue : {entry}")
        if not entry.get("regex"):
            raise ValueError(f"regle {action} sans regex : {entry}")
        if action == "drop":
            drops.append(entry["regex"])
        elif action == "keep":
            keeps.append(entry["regex"])
        else:
            labeldrops.append(entry["regex"])
    return drops, keeps, labeldrops


def values_drop_rules(dotted_path, source=VALUES):
    drops, _, _ = split_rules(values_relabelings(dotted_path, source))
    return drops


def families_without_drop(rules, families):
    """Familles non couvertes par une regex ancree (Prometheus ancre la regex)."""
    return [f for f in families if not any(re.fullmatch(rule, f) for rule in rules)]


def families_cut(drops, keeps, families):
    """Familles qui ne sont plus ingerees par un jeu de regles.

    Une famille est coupee si une regle `drop` la couvre ou si une allow-list
    (`keep`) existe sans la garder : une allow-list coupe tout ce qu'elle ne
    liste pas. Une regle `labeldrop` ne coupe pas la famille : elle retire une
    etiquette, et les series qui ne differaient que par elle entrent en collision.
    """
    cut = []
    for family in families:
        if any(re.fullmatch(rule, family) for rule in drops):
            cut.append(family)
        elif keeps and not any(re.fullmatch(rule, family) for rule in keeps):
            cut.append(family)
    return cut


def hubble_groups(entries):
    """Groupes de metriques Hubble actifs et leurs options.

    Une entree de `hubble.metrics.enabled` vaut "groupe" ou
    "groupe:option=valeur;option=valeur".
    """
    groups = {}
    for entry in entries or []:
        name, _, options = str(entry).partition(":")
        opts = {}
        for option in options.split(";"):
            if not option:
                continue
            key, _, value = option.partition("=")
            opts[key.strip()] = value
        groups[name.strip()] = opts
    return groups


# --- 2. le corpus de lecteurs ------------------------------------------------


def strip_relabelings(node):
    if isinstance(node, dict):
        return {k: strip_relabelings(v) for k, v in node.items() if k not in RELABELING_KEYS}
    if isinstance(node, list):
        return [strip_relabelings(v) for v in node]
    return node


def tracked_files():
    try:
        out = subprocess.run(
            ["git", "-C", str(ROOT), "ls-files", "-z"],
            check=True,
            capture_output=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError) as exc:
        raise ValueError(f"git ls-files impossible : {exc}")
    return [p for p in out.decode().split("\0") if p]


def reader_corpus():
    """Contenu des fichiers du depot ou un lecteur PromQL peut se trouver."""
    corpus = {}
    for path in tracked_files():
        top = path.split("/", 1)[0]
        if top not in CORPUS_ROOTS:
            continue
        if path in CORPUS_EXCLUDED:
            continue
        if path == VALUES or path in RELABEL_FILES:
            # Les valeurs Helm ne portent que des drop : on retire les cles de
            # relabeling avant de chercher un lecteur dans le reste du fichier.
            data = yaml.safe_load((ROOT / path).read_text())
            corpus[path] = yaml.safe_dump(strip_relabelings(data), allow_unicode=True, sort_keys=True)
            continue
        try:
            corpus[path] = (ROOT / path).read_text(errors="ignore")
        except OSError:
            continue
    return corpus


def families_with_reader(corpus, families):
    """Familles citees dans le corpus, avec les fichiers qui les citent."""
    hits = {}
    for family in families:
        paths = sorted(p for p, text in corpus.items() if family in text)
        if paths:
            hits[family] = paths
    return hits


# --- verifications ------------------------------------------------------------

# Le patch kubelet cible bien l'endpoint cAdvisor (sinon les drop tomberaient
# sur le mauvais endpoint : le `test` du patch fait echouer le build).
tested = patch_tested_path(KUBELET_PATCH, 1)
if tested != "/metrics/cadvisor":
    fail(f"{KUBELET_PATCH}: l'endpoint 1 n'est pas /metrics/cadvisor (test = {tested!r})")

# La kustomization cible les deux ServiceMonitor attendus.
kustomization = yaml.safe_load((ROOT / KUSTOMIZATION).read_text())
targets = {
    patch["target"]["name"]: patch["path"]
    for patch in kustomization.get("patches", [])
    if isinstance(patch, dict) and "target" in patch
}
for name, path in (
    ("kube-prometheus-stack-kubelet", KUBELET_PATCH),
    ("kube-prometheus-stack-apiserver", APISERVER_PATCH),
):
    if targets.get(name) != Path(path).name:
        fail(f"{KUSTOMIZATION}: le patch {path} ne cible pas le ServiceMonitor {name}")

try:
    cadvisor_rules = patch_drop_rules(KUBELET_PATCH, 1)
except ValueError as exc:
    fail(f"{KUBELET_PATCH}: {exc}")
    cadvisor_rules = []
try:
    apiserver_rules = patch_drop_rules(APISERVER_PATCH, 0)
except ValueError as exc:
    fail(f"{APISERVER_PATCH}: {exc}")
    apiserver_rules = []
try:
    kubelet_rules = values_drop_rules("kubelet.serviceMonitor.metricRelabelings")
except ValueError as exc:
    fail(f"{VALUES}: {exc}")
    kubelet_rules = []

for family in families_without_drop(cadvisor_rules, CADVISOR_FAMILIES):
    fail(f"famille cAdvisor non coupee : {family}")

for family in families_without_drop(kubelet_rules, FEATURE_FAMILIES):
    fail(f"famille non coupee sur le kubelet /metrics : {family}")

for family in families_without_drop(apiserver_rules, FEATURE_FAMILIES):
    fail(f"famille non coupee sur l'apiserver : {family}")

for family in families_without_drop(cadvisor_rules, LOT2B_CADVISOR):
    fail(f"famille cAdvisor non coupee (lot 2b) : {family}")
for family in families_without_drop(apiserver_rules, LOT2B_APISERVER):
    fail(f"famille apiserver non coupee (lot 2b) : {family}")
try:
    probe_rules = values_drop_rules("kubelet.serviceMonitor.probesMetricRelabelings")
except ValueError as exc:
    fail(str(exc))
    probe_rules = []
for family in families_without_drop(probe_rules, LOT2B_PROBES):
    fail(f"famille de sonde non coupee (lot 2b) : {family}")

# Les sources relabelisees (drop ou allow-list) : les familles coupees le
# sont vraiment, les familles lues survivent.
all_drop_rules = list(cadvisor_rules) + list(apiserver_rules) + list(probe_rules)
for source, (key, cut_families, kept_families) in RELABEL_FILES.items():
    try:
        drops, keeps, _ = split_rules(values_relabelings(key, source))
    except ValueError as exc:
        fail(f"{source}: {exc}")
        drops, keeps = [], []
    all_drop_rules += drops
    for family in cut_families:
        if family not in families_cut(drops, keeps, [family]):
            fail(f"{source}: famille non coupee : {family}")
    for family in kept_families:
        if family in families_cut(drops, keeps, [family]):
            fail(f"{source}: famille avec lecteur coupee : {family}")

# Aucune famille qui a un lecteur n'est coupee par une regle `drop`.
for family in KEPT_FAMILIES:
    if len(families_without_drop(all_drop_rules, [family])) != 1:
        fail(f"famille avec lecteur coupee : {family}")

try:
    corpus = reader_corpus()
except ValueError as exc:
    fail(f"corpus de lecteurs illisible : {exc}")
    corpus = {}
for family, paths in sorted(families_with_reader(corpus, SCOPED_FAMILIES).items()):
    fail(f"famille avec lecteur : {family} ({', '.join(paths)})")

# --- lot 4 : Hubble (PLT-702) ------------------------------------------------

# Les tableaux de bord embarques du chart Cilium lisent les familles coupees
# (hubble_port_distribution_total, hubble_dns_queries_total,
# hubble_dns_response_types_total). Ils sont desactives : le catalogue
# Grafana du depot reste la seule source de tableaux de bord
# (grafana.defaultDashboardsEnabled: false, sidecar sur le namespace
# monitoring), et le chart ne pose pas le label grafana_dashboard.
try:
    hubble_dashboards = values_node("hubble.metrics.dashboards.enabled", CILIUM_VALUES)
except ValueError as exc:
    fail(f"{CILIUM_VALUES}: {exc}")
    hubble_dashboards = None
if hubble_dashboards is not False:
    fail(f"{CILIUM_VALUES}: les tableaux de bord Hubble du chart Cilium restent actifs")

try:
    hubble_enabled = values_node("hubble.metrics.enabled", CILIUM_VALUES)
except ValueError as exc:
    fail(f"{CILIUM_VALUES}: {exc}")
    hubble_enabled = []
groups = hubble_groups(hubble_enabled)

try:
    hubble_drops, hubble_keeps, hubble_labeldrops = split_rules(
        values_relabelings("hubble.metrics.serviceMonitor.metricRelabelings", CILIUM_VALUES)
    )
except ValueError as exc:
    fail(f"{CILIUM_VALUES}: {exc}")
    hubble_drops, hubble_keeps, hubble_labeldrops = [], [], []

# 1. Une famille coupee n'est plus produite : son groupe est desactive (coupe a
#    la source) ou une regle `drop` du ServiceMonitor la retire.
produced = {family for group in groups for family in HUBBLE_GROUP_FAMILIES.get(group, ())}
for family in HUBBLE_CUT:
    if family in produced and family not in families_cut(hubble_drops, hubble_keeps, [family]):
        fail(f"famille Hubble non coupee : {family}")

# 2. Une famille lue reste produite et garde les etiquettes lues par les
#    lecteurs du depot (labelsContext, destinationContext).
for family in HUBBLE_KEPT:
    if family in families_cut(hubble_drops, hubble_keeps, [family]):
        fail(f"famille Hubble avec lecteur coupee : {family}")
    group = next((g for g, fams in HUBBLE_GROUP_FAMILIES.items() if family in fams), None)
    if group is None:
        # hubble_lost_events_total vient de l'observateur Hubble, pas d'un groupe.
        continue
    if group not in groups:
        fail(f"famille Hubble avec lecteur non produite (groupe desactive) : {family}")
        continue
    for option, tokens in HUBBLE_REQUIRED_OPTIONS.get(family, {}).items():
        given = [token for token in groups[group].get(option, "").split(",") if token]
        missing = [token for token in tokens if token not in given]
        if missing:
            fail(
                f"{CILIUM_VALUES}: groupe {group} sans {option}="
                f"{','.join(missing)} ({family} perd une etiquette lue)"
            )

# 3. Aucune regle `labeldrop` : elle fusionnerait des compteurs distincts en une
#    serie, et Prometheus rejetterait les echantillons en double.
if hubble_labeldrops:
    fail(f"{CILIUM_VALUES}: labeldrop interdit sur hubble : {hubble_labeldrops}")

# 4. PLT-876 : toute regle qui touche flows_processed est exactement la regle
#    figee (memes etiquettes sources, memes verdicts, namespace velero).
if hubble_drops:
    partial = [
        (entry.get("sourceLabels"), entry.get("regex"))
        for entry in values_relabelings("hubble.metrics.serviceMonitor.metricRelabelings", CILIUM_VALUES)
        if "flows_processed" in str(entry.get("regex"))
    ]
    expected = [(["__name__", "source_namespace", "source_workload", "verdict"], HUBBLE_KOPIA_RULE)]
    if partial != expected:
        fail(f"{CILIUM_VALUES}: coupe partielle de hubble_flows_processed_total non admise : {partial}")

# --- cas negatifs : les garde-fous doivent refuser un cas casse ---------------

if families_without_drop(["container_oom_events"], ["container_oom_events_total"]) != [
    "container_oom_events_total"
]:
    fail("self-test: une regex non ancree a ete acceptee comme couverture")

if families_without_drop(["container_oom_events_total"], ["container_oom_events_total"]) != []:
    fail("self-test: une famille couverte a ete refusee")

if not families_with_reader({"k8s/demo/rule.yaml": "expr: container_oom_events_total > 0"}, ["container_oom_events_total"]):
    fail("self-test: un lecteur de famille a ete accepte")

if families_with_reader({"k8s/demo/rule.yaml": "expr: container_oom_events_total > 0"}, ["container_memory_failcnt"]):
    fail("self-test: une famille non lue a ete signalee comme lue")

try:
    rules_from_ops(
        [
            {
                "op": "add",
                "path": "/spec/endpoints/1/metricRelabelings/-",
                "value": {"action": "keep", "regex": "container_.*"},
            }
        ],
        1,
    )
except ValueError:
    pass
else:
    fail("self-test: une regle non-drop a ete acceptee")

# Une allow-list coupe tout ce qu'elle ne liste pas.
if families_cut([], ["^longhorn_backup_state$"], ["longhorn_backup_state"]) != []:
    fail("self-test: une allow-list a coupe une famille qu'elle garde")

if families_cut([], ["^longhorn_backup_state$"], ["longhorn_volume_robustness"]) != [
    "longhorn_volume_robustness"
]:
    fail("self-test: une allow-list a garde une famille qu'elle ne liste pas")

if families_cut(["^longhorn_setting$"], [], ["longhorn_setting"]) != ["longhorn_setting"]:
    fail("self-test: une regle drop a ete acceptee comme ineffective")

if families_cut(["^longhorn_setting$"], ["^longhorn_setting$"], ["longhorn_setting"]) != [
    "longhorn_setting"
]:
    fail("self-test: une regle drop et une allow-list qui garde la famille ont ete acceptees")

# Une regle `labeldrop` retire une etiquette, pas la famille.
if split_rules([{"action": "labeldrop", "regex": "^subtype$"}])[2] != ["^subtype$"]:
    fail("self-test: une action labeldrop a ete refusee")

try:
    split_rules([{"action": "labelkeep", "regex": ".*"}])
except ValueError:
    pass
else:
    fail("self-test: une action inconnue a ete acceptee")

if hubble_groups(
    ["drop:destinationContext=dns;labelsContext=source_namespace,source_workload"]
).get("drop", {}).get("labelsContext") != "source_namespace,source_workload":
    fail("self-test: les options d'un groupe Hubble n'ont pas ete lues")

# PLT-1115 : jetons par cle, de la regle d'enregistrement a l'export Grafana Cloud.
USAGE_RULES = "agentgateway-usage-rules.yaml"
USAGE_SERIES = "api_key:agentgateway_tokens:increase1d"


def usage_export_gaps(rules, kustomization, alloy):
    """Ce qui manque entre la regle, son chargement et l'export ; vide si tout concorde."""
    groups = ((yaml.safe_load(rules) or {}).get("spec") or {}).get("groups") or []
    records = [rule.get("record") for group in groups for rule in group.get("rules") or []]
    loaded = (yaml.safe_load(kustomization) or {}).get("resources") or []
    exported = [line.strip() for line in alloy.splitlines()]
    return [
        gap
        for gap, ok in (
            (f"{USAGE_RULES} ne produit pas {USAGE_SERIES}", USAGE_SERIES in records),
            (f"{USAGE_RULES} absent de kustomization.yaml", USAGE_RULES in loaded),
            (f"{USAGE_SERIES} absent de l'export (alloy/values.yaml)", f'"{USAGE_SERIES}",' in exported),
        )
        if not ok
    ]


usage_rules = ROOT / PROM_ROOT / USAGE_RULES
usage = [
    usage_rules.read_text() if usage_rules.is_file() else "",
    (ROOT / KUSTOMIZATION).read_text(),
    (ROOT / "k8s/infrastructure/monitoring/alloy/values.yaml").read_text(),
]
usage_gaps = usage_export_gaps(*usage)
for gap in usage_gaps:
    fail(f"jetons par cle : {gap}")
if not usage_gaps:
    for index, (old, new) in enumerate(
        ((USAGE_SERIES, "autre:nom"), (USAGE_RULES, "autre.yaml"), (f'"{USAGE_SERIES}",', f'// "{USAGE_SERIES}",'))
    ):
        broken = list(usage)
        broken[index] = broken[index].replace(old, new)
        if len(usage_export_gaps(*broken)) != 1:
            fail(f"self-test: jetons par cle, copie cassee acceptee ({old} -> {new})")

if failures:
    for message in failures:
        print(f"MONITORING_CARDINALITY_DROP=FAIL {message}", file=sys.stderr)
    sys.exit(1)

print("MONITORING_CARDINALITY_DROP=PASS")
PY
