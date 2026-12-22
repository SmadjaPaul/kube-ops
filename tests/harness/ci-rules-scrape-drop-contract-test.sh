#!/usr/bin/env bash
# PLT-1000 : les regles CI lisent deux series kube_pod_* des namespaces
# arc-runners.*, coupees a la collecte par la coupe PLT-470.
#
# Constat (21/12, STATIC) : k8s/infrastructure/monitoring/prometheus-stack/
# values.yaml supprimait a la collecte toutes les series
# `kube_pod_.*;arc-runners.*` alors que ci-writes-rules.yaml calcule
# kubeops:ci_oom_kills:1d et kubeops:ci_evictions:1d depuis
# kube_pod_container_status_last_terminated_reason et kube_pod_status_reason
# dans ces namespaces : CIRunnerOOMKilled et CIRunnerEvicted ne pouvaient
# jamais se declencher, et un resultat vide ne prouvait pas zero OOM.
#
# Contrat verifie (statique, aucun acces cluster, aucun rendu Helm) :
#   1. la chaine metricRelabelings de kube-state-metrics
#      (`kube-state-metrics.prometheus.monitor.metricRelabelings` des
#      values du chart prometheus-stack) garde toute serie `kube_pod_*` d'un
#      namespace `arc-runners.*` lue par une regle CI, sans etiquette
#      supplementaire ;
#   2. aucune autre serie `kube_pod_*` de ces namespaces ne survit : la coupe
#      de cardinalite de PLT-470 tient, seules les series lues restent ;
#   3. une serie hors du perimetre (autre namespace, famille hors
#      `kube_pod_*`) traverse la chaine intacte : la coupe reste ciblee.
#
# Une regle CI = tout PrometheusRule du depot dont le nom commence par `ci-`
# (aujourd'hui `ci-writes`, prometheus-stack/ci-writes-rules.yaml). Le contrat
# refuse un corpus de regles CI vide : sans lecteur trouve, il ne prouverait
# rien.
#
# Le simulateur de relabeling applique les actions `keep`, `drop`, `replace`,
# `labeldrop` et `labelkeep` comme Prometheus (regex ancrees, separateur `;`
# par defaut) et refuse toute autre action : une action non prouvee fait
# echouer le contrat.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

command -v python3 >/dev/null 2>&1 || { echo 'CI_RULES_SCRAPE_DROP=BLOCKED missing_tool=python3' >&2; exit 2; }

python3 -I - "$repo_root" <<'PY'
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1])

PROM_ROOT = "k8s/infrastructure/monitoring/prometheus-stack"
VALUES = f"{PROM_ROOT}/values.yaml"
RELABEL_PATH = (
    "kube-state-metrics",
    "prometheus",
    "monitor",
    "metricRelabelings",
)
CI_RULE_NAME = re.compile(r"^ci-")
# Namespaces des scale sets ARC (ci-writes-rules.yaml). Le contrat y ajoute les
# namespaces arc-runners.* d'un futur scale set : la regex de collecte les vise
# tous.
ARC_RUNNERS_NAMESPACES = (
    "arc-runners",
    "arc-runners-website",
    "arc-runners-agent-harness",
    "arc-runners-kube-ops-pr",
    "arc-runners-kube-ops",
)
# Valeurs de l'etiquette reason prises en echantillon : vide (etiquette
# absente) et les raisons emises par kube-state-metrics pour les familles
# kube_pod_container_status_last_terminated_reason et kube_pod_status_reason.
REASON_POOL = ("", "OOMKilled", "Evicted", "Error", "Completed", "NodeAffinity")
# Familles kube_pod_* que kube-state-metrics expose encore apres le
# metricDenylist des values (PLT-212). Toutes tombent dans le perimetre de la
# coupe arc-runners.*.
FAMILY_POOL = (
    "kube_pod_info",
    "kube_pod_labels",
    "kube_pod_owner",
    "kube_pod_status_phase",
    "kube_pod_status_reason",
    "kube_pod_status_unschedulable",
    "kube_pod_container_status_ready",
    "kube_pod_container_status_restarts_total",
    "kube_pod_container_status_waiting_reason",
    "kube_pod_container_status_last_terminated_reason",
)
# Series hors du perimetre de la coupe : elles doivent traverser la chaine
# intactes.
OUT_OF_SCOPE_SAMPLES = (
    {"__name__": "kube_pod_info", "namespace": "monitoring"},
    {"__name__": "kube_pod_status_reason", "namespace": "monitoring", "reason": "NodeAffinity"},
    {"__name__": "kube_pod_container_status_last_terminated_reason", "namespace": "default", "reason": "Error"},
    {"__name__": "kube_deployment_status_replicas", "namespace": "arc-runners"},
    {"__name__": "kube_job_status_failed", "namespace": "arc-runners-kube-ops"},
    {"__name__": "container_memory_usage_bytes", "namespace": "arc-runners", "reason": "OOMKilled"},
)

failures = []


def fail(message):
    failures.append(message)


def anchored(regex):
    """Prometheus ancre ses regex de relabeling (correspondance totale)."""
    return re.compile(f"^(?:{regex})$")


def expand(replacement, match):
    """Remplace `$1` .. `$9` par les groupes captures, comme Prometheus."""
    return re.sub(
        r"\$(\d+)",
        lambda m: match.group(int(m.group(1))) or "",
        replacement,
    )


def apply_chain(rules, labels):
    """Applique une chaine metricRelabelings a un jeu d'etiquettes.

    Retourne (serie gardee, etiquettes finales). Leve ValueError sur une
    action ou une forme que le contrat ne sait pas prouver.
    """
    current = dict(labels)
    for index, rule in enumerate(rules):
        if not isinstance(rule, dict):
            raise ValueError(f"regle {index} illisible : {rule!r}")
        action = str(rule.get("action", "replace")).lower()
        source_labels = list(rule.get("sourceLabels") or rule.get("source_labels") or [])
        separator = rule.get("separator", ";")
        if separator != ";":
            raise ValueError(f"regle {index} :separateur `{separator}` non prouve")
        regex = str(rule.get("regex", "(.*)"))
        value = separator.join(str(current.get(label, "")) for label in source_labels)
        match = anchored(regex).fullmatch(value)
        if action == "drop":
            if match:
                return False, {}
        elif action == "keep":
            if not match:
                return False, {}
        elif action == "replace":
            target = rule.get("targetLabel") or rule.get("target_label")
            if not target:
                raise ValueError(f"regle {index} : replace sans targetLabel")
            if match:
                current[target] = expand(str(rule.get("replacement", "$1")), match)
        elif action == "labeldrop":
            pattern = anchored(regex)
            current = {k: v for k, v in current.items() if not pattern.fullmatch(k)}
        elif action == "labelkeep":
            pattern = anchored(regex)
            current = {k: v for k, v in current.items() if pattern.fullmatch(k)}
        else:
            raise ValueError(f"regle {index} : action `{action}` non prouvee")
    return True, current


def relabel_chain():
    try:
        data = yaml.safe_load((ROOT / VALUES).read_text())
    except (OSError, yaml.YAMLError) as exc:
        raise ValueError(f"{VALUES} illisible : {exc}")
    node = data
    for key in RELABEL_PATH:
        if not isinstance(node, dict) or key not in node:
            raise ValueError(
                f"{VALUES} : chemin {'.'.join(RELABEL_PATH)} absent (cle `{key}`)"
            )
        node = node[key]
    if not isinstance(node, list) or not node:
        raise ValueError(f"{VALUES} : {'.'.join(RELABEL_PATH)} vide ou non liste")
    return node


SELECTOR_RE = re.compile(r"([a-zA-Z_:][a-zA-Z0-9_:]*)\s*\{([^{}]*)\}")
MATCHER_RE = re.compile(
    r"([a-zA-Z_][a-zA-Z0-9_]*)\s*(=~|!=|!~|=)\s*\"((?:[^\"\\]|\\.)*)\""
)
BARE_RE = re.compile(r"\b(kube_pod_[a-z0-9_]*)\b")
RULE_ID_RE = re.compile(r"(?:alert|record)\s*:\s*([A-Za-z0-9_:]+)")


def parse_matchers(text):
    return [
        (name, op, value) for name, op, value in MATCHER_RE.findall(text or "")
    ]


def satisfies(matchers, label, value):
    for name, op, wanted in matchers:
        if name != label:
            continue
        if op == "=":
            if value != wanted:
                return False
        elif op == "!=":
            if value == wanted:
                return False
        elif op == "=~":
            if not anchored(wanted).fullmatch(value):
                return False
        elif op == "!~":
            if anchored(wanted).fullmatch(value):
                return False
    return True


def rule_documents():
    """PrometheusRule du depot dont le nom commence par `ci-`."""
    documents = []
    for path in sorted(ROOT.rglob("*.yaml")):
        rel = path.relative_to(ROOT).as_posix()
        if rel.startswith((".git/", "website/", "node_modules/")):
            continue
        try:
            text = path.read_text(errors="ignore")
        except OSError:
            continue
        if "PrometheusRule" not in text:
            continue
        try:
            docs = list(yaml.safe_load_all(text))
        except yaml.YAMLError:
            continue
        for doc in docs:
            if not isinstance(doc, dict) or doc.get("kind") != "PrometheusRule":
                continue
            name = str((doc.get("metadata") or {}).get("name", ""))
            if CI_RULE_NAME.match(name):
                documents.append((rel, doc))
    return documents


def ci_readers():
    """Series `kube_pod_*` d'un namespace arc-runners.* lues par une regle CI.

    Retourne une liste de (source, nom de regle, etiquettes d'echantillon) :
    chaque echantillon est une serie que la regle lit et qui doit donc exister
    dans Prometheus.
    """
    readers = []
    for rel, doc in rule_documents():
        for group in (doc.get("spec") or {}).get("groups") or []:
            for rule in group.get("rules") or []:
                expr = rule.get("expr")
                if not isinstance(expr, str):
                    continue
                label = rule.get("alert") or rule.get("record") or "?"
                selectors = [
                    (name, parse_matchers(matchers))
                    for name, matchers in SELECTOR_RE.findall(expr)
                ]
                # Familles citees sans accolade (kube_pod_x sans filtre).
                bare = BARE_RE.findall(
                    SELECTOR_RE.sub(lambda m: " " * len(m.group(0)), expr)
                )
                selectors += [(name, []) for name in bare]
                for name, matchers in selectors:
                    if not name.startswith("kube_pod_"):
                        continue
                    has_namespace = any(m[0] == "namespace" for m in matchers)
                    spaces = [
                        space
                        for space in ARC_RUNNERS_NAMESPACES
                        if not has_namespace
                        or satisfies(matchers, "namespace", space)
                    ]
                    reasons = [
                        reason
                        for reason in REASON_POOL
                        if satisfies(matchers, "reason", reason)
                    ]
                    if not spaces or not reasons:
                        continue
                    for space in spaces:
                        for reason in reasons:
                            sample = {
                                "__name__": name,
                                "namespace": space,
                            }
                            for m_name, m_op, m_value in matchers:
                                if m_op == "=" and m_name not in ("__name__", "namespace", "reason"):
                                    sample[m_name] = m_value
                            if reason:
                                sample["reason"] = reason
                            readers.append((f"{rel}:{label}", sample))
    return readers


def check_chain(chain, readers):
    """Verifie une chaine de relabeling ; retourne la liste des manquements."""
    problems = []
    required = set()
    for source, sample in readers:
        kept, final = apply_chain(chain, sample)
        key = (
            sample["namespace"],
            sample["__name__"],
            sample.get("reason", ""),
        )
        required.add(key)
        if not kept:
            problems.append(
                "serie lue par une regle CI coupee a la collecte : "
                f"{sample['__name__']}"
                + (f"{{reason={sample['reason']}}}" if sample.get("reason") else "")
                + f" dans {sample['namespace']} (lue par {source})"
            )
        elif final != sample:
            added = {k: v for k, v in final.items() if sample.get(k) != v}
            problems.append(
                "etiquette ajoutee par la chaine sur une serie lue : "
                f"{sample['__name__']} dans {sample['namespace']} -> {added}"
            )
    # Le reste de kube_pod_* dans arc-runners.* continue d'etre coupe.
    for name in FAMILY_POOL:
        for space in ARC_RUNNERS_NAMESPACES:
            for reason in REASON_POOL:
                if (space, name, reason) in required:
                    continue
                sample = {"__name__": name, "namespace": space}
                if reason:
                    sample["reason"] = reason
                kept, final = apply_chain(chain, sample)
                if kept:
                    problems.append(
                        "serie kube_pod_* non lue par une regle CI et non coupee : "
                        f"{name}"
                        + (f"{{reason={reason}}}" if reason else "")
                        + f" dans {space}"
                    )
                elif final:
                    problems.append(
                        "etiquettes modifiees sur une serie coupee : "
                        f"{name} dans {space}"
                    )
    # Hors perimetre : intact.
    for sample in OUT_OF_SCOPE_SAMPLES:
        kept, final = apply_chain(chain, sample)
        if not kept:
            problems.append(
                "serie hors perimetre coupee a la collecte : "
                f"{sample['__name__']} dans {sample['namespace']}"
            )
        elif final != sample:
            problems.append(
                "serie hors perimetre modifiee : "
                f"{sample['__name__']} dans {sample['namespace']} -> {final}"
            )
    return problems


# --- 1. la chaine de collecte ------------------------------------------------

chain = None
try:
    chain = relabel_chain()
except ValueError as exc:
    fail(str(exc))

# --- 2. les lecteurs des regles CI ------------------------------------------

readers = []
try:
    readers = ci_readers()
except ValueError as exc:
    fail(f"corpus des regles CI illisible : {exc}")

if chain is not None:
    if not readers:
        fail("aucune regle CI ne lit de serie kube_pod_* dans arc-runners.*")
    else:
        for problem in check_chain(chain, readers):
            fail(problem)

# --- 3. self-tests du simulateur --------------------------------------------

# La regex de relabeling est ancree : `kube_pod_status` ne coupe pas
# `kube_pod_status_reason`.
kept, _ = apply_chain(
    [{"action": "drop", "sourceLabels": ["__name__"], "regex": "kube_pod_status"}],
    {"__name__": "kube_pod_status_reason", "namespace": "arc-runners"},
)
if not kept:
    fail("self-test: une regex de drop non ancree a ete acceptee")

# Un drop large sur __name__+namespace coupe bien les lecteurs CI : le controle
# de survie doit le voir.
broad = [
    {
        "action": "drop",
        "sourceLabels": ["__name__", "namespace"],
        "separator": ";",
        "regex": "kube_pod_.*;arc-runners.*",
    }
]
if not any("coupee a la collecte" in p for p in check_chain(broad, readers)):
    fail("self-test: un drop large des series CI n'a pas ete signale")

# Un marqueur non retire est signale comme etiquette ajoutee.
leaky = [
    {
        "action": "replace",
        "sourceLabels": ["__name__", "namespace", "reason"],
        "separator": ";",
        "regex": "kube_pod_status_reason;arc-runners.*;Evicted",
        "targetLabel": "plt1000_kept_ci_reason",
        "replacement": "1",
    },
    {
        "action": "drop",
        "sourceLabels": ["__name__", "namespace", "plt1000_kept_ci_reason"],
        "separator": ";",
        "regex": "kube_pod_.*;arc-runners.*;",
    },
]
if not any("etiquette ajoutee" in p for p in check_chain(leaky, readers)):
    fail("self-test: un marqueur de relabeling non retire n'a pas ete signale")

# Le `labeldrop` retire bien le marqueur.
cleaned, final = apply_chain(
    leaky + [{"action": "labeldrop", "regex": "plt1000_kept_ci_reason"}],
    {"__name__": "kube_pod_status_reason", "namespace": "arc-runners", "reason": "Evicted"},
)
if not cleaned or final != {
    "__name__": "kube_pod_status_reason",
    "namespace": "arc-runners",
    "reason": "Evicted",
}:
    fail("self-test: le labeldrop du marqueur n'a pas rendu la serie intacte")

# Une action inconnue n'est pas prouvee : elle doit lever.
try:
    apply_chain([{"action": "hashmod", "sourceLabels": ["__name__"]}], {"__name__": "x"})
except ValueError:
    pass
else:
    fail("self-test: une action de relabeling inconnue a ete acceptee")

# Un `keep` qui ne garde rien coupe la serie : le controle de survie le voit.
kept, _ = apply_chain(
    [{"action": "keep", "sourceLabels": ["__name__"], "regex": "kube_deployment_.*"}],
    {"__name__": "kube_pod_status_reason", "namespace": "arc-runners"},
)
if kept:
    fail("self-test: un keep qui exclut la serie l'a laissee passer")

if failures:
    for message in failures:
        print(f"CI_RULES_SCRAPE_DROP=FAIL {message}", file=sys.stderr)
    sys.exit(1)

print("CI_RULES_SCRAPE_DROP=PASS")
PY
