#!/usr/bin/env bash
# PLT-630 : les PrometheusRule ecrits dans k8s/ sont charges par Prometheus et
# chaque alerte porte un runbook.
#
# Pourquoi ce test :
#   - le chart kube-prometheus-stack ne selectionne que les PrometheusRule
#     portant le label `release: kube-prometheus-stack` (ruleSelector du
#     Prometheus). Sans ce label, la regle est dans Git, Argo la deploie, et
#     Prometheus ne l'evalue jamais (PLT-622, PLT-630) ;
#   - une alerte sans runbook ne dit pas quoi faire quand elle sonne ;
#   - une alerte dont la metrique est retiree par un relabeling ne peut jamais
#     sonner : elle ne surveille rien (PLT-459).
#
# Controles (hors ligne : yq, jq, python3 ; aucun reseau, aucune ecriture dans
# le depot, aucun port fixe) :
#   1. tout PrometheusRule de k8s/ porte le label `release: kube-prometheus-stack` ;
#   2. chaque alerte d'un PrometheusRule de k8s/ porte un `runbook_url` ;
#   3. chaque `runbook_url` vers docs/operations/alert-runbooks.md vise une ancre
#      qui existe dans ce document ;
#   4. chaque metrique lue par les regles concernees survit aux relabelings qui
#      les suppriment (PodMonitor cnpg-instances, kube-state-metrics).
#
# Exemptions : k8s/infrastructure/auth/ et k8s/infrastructure/security/ sont des
# chemins reserves (scripts/optio/pr-scope-check.sh). Leurs regles ne sont pas
# dans le perimetre de PLT-630 : le test les ignore.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/prometheus-rule-contract.XXXXXX")"
trap 'rm -rf "$work"' EXIT

for tool in yq jq python3; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "PROMETHEUS_RULE_CONTRACT=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

# Chemins reserves : hors perimetre (scripts/optio/pr-scope-check.sh).
readonly RESERVED_ROOTS=(
  "k8s/infrastructure/auth"
  "k8s/infrastructure/security"
)

# Regles dont l'activation est verifiee metrique par metrique : les trois
# PrometheusRule qui n'etaient pas charges (PLT-630) et les regles Optio.
readonly CHECKED_METRIC_RULES=(
  "k8s/infrastructure/database/cloudnative-pg/rules.yaml"
  "k8s/infrastructure/database/pg-shared-homelab/dump-alerts.yaml"
  "k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml"
  "k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml"
)

# check_root <racine> : controle les regles d'une racine (racine du depot ou
# bac a sable de fixture). Les sources de relabeling sont lues sous cette racine.
check_root() {
  local root="$1"
  local rel file skip reserved
  local docs="$work/docs.jsonl"
  : >"$docs"

  while IFS= read -r file; do
    rel="${file#"$root"/}"
    skip=no
    for reserved in "${RESERVED_ROOTS[@]}"; do
      case "$rel" in
        "$reserved" | "$reserved"/*) skip=yes ;;
      esac
    done
    [ "$skip" = no ] || continue
    if ! yq -o=json -I=0 '[.]' "$file" 2>"$work/err" | jq -c . >>"$docs"; then
      echo "yq n'a pas pu lire $rel : $(tr '\n' ' ' <"$work/err")" >&2
      return 1
    fi
  done < <(grep -rl --include='*.yaml' --include='*.yml' 'kind: PrometheusRule' "$root/k8s" | sort)

  grep -rhoE 'runbook_url:[[:space:]]*[^[:space:]]+' "$root/k8s" 2>/dev/null |
    sed -e 's/^runbook_url:[[:space:]]*//' | sort -u >"$work/runbook-urls.txt"

  yq -o=json -I=0 '[.]' "$root/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml" |
    jq -c . >"$work/cnpg-podmonitor.json"
  yq -o=json -I=0 '[.]' "$root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml" |
    jq -c . >"$work/prometheus-values.json"

  : >"$work/checked-metric-rules.txt"
  for rel in "${CHECKED_METRIC_RULES[@]}"; do
    [ -f "$root/$rel" ] && printf '%s\n' "$rel" >>"$work/checked-metric-rules.txt"
  done

  python3 -I - \
    "$docs" "$work/runbook-urls.txt" "$root/docs/operations/alert-runbooks.md" \
    "$work/cnpg-podmonitor.json" "$work/prometheus-values.json" \
    "$work/checked-metric-rules.txt" <<'PY'
import json
import re
import sys

docs_path, urls_path, runbook_path, podmonitor_path, values_path, checked_path = sys.argv[1:7]
problems = []


def read_json(path):
    with open(path, encoding="utf-8") as handle:
        text = handle.read().strip()
    return json.loads(text) if text else []


# --- 1 et 2 : label de selection et runbook par alerte ---------------------------
rules = []
with open(docs_path, encoding="utf-8") as handle:
    for line in handle:
        line = line.strip()
        if not line:
            continue
        for doc in json.loads(line):
            if not isinstance(doc, dict) or doc.get("kind") != "PrometheusRule":
                continue
            meta = doc.get("metadata") or {}
            name = meta.get("name", "<sans nom>")
            if (meta.get("labels") or {}).get("release") != "kube-prometheus-stack":
                problems.append(
                    "PrometheusRule %s : label release=kube-prometheus-stack absent, "
                    "Prometheus ne chargerait pas la regle" % name
                )
            for group in ((doc.get("spec") or {}).get("groups") or []):
                for rule in (group.get("rules") or []):
                    alert = rule.get("alert")
                    if not alert:
                        continue
                    if not (rule.get("annotations") or {}).get("runbook_url"):
                        problems.append("alerte %s : aucun runbook_url" % alert)
            rules.append(doc)

# --- 3 : les ancres des runbook_url existent ------------------------------------
anchors = set()
with open(runbook_path, encoding="utf-8") as handle:
    for line in handle:
        match = re.match(r"^#{1,6}\s+(.*?)\s*$", line)
        if not match:
            continue
        # Ancres GitHub : minuscules, ponctuation retiree, espaces en tirets.
        slug = re.sub(r"[^\w\- ]", "", match.group(1).lower()).replace(" ", "-")
        anchors.add(slug)

with open(urls_path, encoding="utf-8") as handle:
    for raw in handle:
        url = raw.strip()
        if not url or "docs/operations/alert-runbooks.md" not in url:
            continue
        if "#" not in url:
            problems.append("runbook_url sans ancre vers alert-runbooks.md : %s" % url)
            continue
        anchor = url.split("#", 1)[1]
        if anchor not in anchors:
            problems.append("ancre #%s absente de docs/operations/alert-runbooks.md" % anchor)

# --- 4 : les metriques lues survivent aux relabelings ---------------------------
keep = []
for doc in read_json(podmonitor_path):
    for endpoint in ((doc.get("spec") or {}).get("podMetricsEndpoints") or []):
        for relabeling in endpoint.get("metricRelabelings") or []:
            if relabeling.get("action") == "keep" and relabeling.get("regex"):
                keep.append(relabeling["regex"])

denylist = []
monitor_relabelings = []
for doc in read_json(values_path):
    if not isinstance(doc, dict):
        continue
    ksm = doc.get("kube-state-metrics") or {}
    denylist.extend(ksm.get("metricDenylist") or [])
    monitor = ((ksm.get("prometheus") or {}).get("monitor") or {})
    monitor_relabelings.extend(monitor.get("metricRelabelings") or [])


def kube_state_metrics_keeps(metric, namespaces):
    """Ressemble a la denylist de kube-state-metrics (recherche non ancree, cf.
    le commentaire de values.yaml) et aux metricRelabelings du chart (ancrees,
    semantique Prometheus)."""
    for pattern in denylist:
        if re.search(pattern, metric):
            return False, "kube-state-metrics metricDenylist (%s)" % pattern
    for relabeling in monitor_relabelings:
        if relabeling.get("action") != "drop":
            continue
        labels = relabeling.get("sourceLabels") or []
        regex = relabeling.get("regex")
        if not regex or not labels:
            continue
        separator = relabeling.get("separator") or ";"
        for namespace in namespaces:
            values = [metric if label == "__name__" else namespace for label in labels]
            if re.fullmatch(regex, separator.join(values)):
                return False, "kube-state-metrics metricRelabelings (%s)" % regex
    return True, ""


def metric_survives(metric, namespaces):
    if metric.startswith("cnpg_") or metric.startswith("barman_cloud_"):
        # Seules les familles listees par le PodMonitor cnpg-instances sont
        # scrapees : une famille absente ne peut jamais produire de serie.
        if keep and not any(re.fullmatch(pattern, metric) for pattern in keep):
            return False, "PodMonitor cnpg-instances (keep %s)" % ", ".join(keep)
        return True, ""
    if metric.startswith("kube_"):
        return kube_state_metrics_keeps(metric, namespaces)
    # Autres sources (Velero, Alloys, node_exporter) : hors perimetre de ce test.
    return True, ""


def metrics_of(expr):
    """Noms de metriques lus par une expression PromQL."""
    cleaned = re.sub(r"\{[^{}]*\}", " ", expr)
    cleaned = re.sub(r"\b[a-zA-Z_][a-zA-Z0-9_]*\s*\(", " ", cleaned)
    cleaned = re.sub(
        r"\b(?:by|on|without|ignoring|group_left|group_right)\s*\([^()]*\)", " ", cleaned
    )
    names = set(re.findall(r"\b[a-zA-Z_][a-zA-Z0-9_]*\b", cleaned))
    return sorted(
        name for name in names if name.startswith(("cnpg_", "barman_cloud_", "kube_"))
    )


def namespaces_of(rule, expr):
    namespaces = set()
    if rule.get("metadata", {}).get("namespace"):
        namespaces.add(rule["metadata"]["namespace"])
    for found in re.findall(r'namespace\s*(?:=~|!=|=)\s*"([^"]*)"', expr):
        namespaces.add(found)
    return sorted(namespaces)


with open(checked_path, encoding="utf-8") as handle:
    checked = [line.strip() for line in handle if line.strip()]

with open(docs_path, encoding="utf-8") as handle:
    documents = []
    for line in handle:
        line = line.strip()
        if line:
            documents.extend(json.loads(line))

for doc in documents:
    if not isinstance(doc, dict) or doc.get("kind") != "PrometheusRule":
        continue
    for group in ((doc.get("spec") or {}).get("groups") or []):
        for rule in (group.get("rules") or []):
            expr = rule.get("expr")
            if not expr:
                continue
            namespaces = namespaces_of(doc, expr)
            for metric in metrics_of(expr):
                alive, reason = metric_survives(metric, namespaces)
                if not alive:
                    problems.append(
                        "alerte %s : la metrique %s n'est jamais scrapee (%s)"
                        % (rule.get("alert", "?"), metric, reason)
                    )

for problem in problems:
    print(problem, file=sys.stderr)
sys.exit(1 if problems else 0)
PY
}

# --- le depot reel ---------------------------------------------------------------
if ! check_root "$repo_root"; then
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: une regle n'est pas chargee, n'a pas de runbook, ou lit une metrique retiree" >&2
  exit 1
fi

# --- fixtures negatives ----------------------------------------------------------
# Le bac a sable reproduit le defaut : une regle sans label, une ancre absente.
fixture="$work/fixture"
mkdir -p "$fixture/k8s/infrastructure/database/cloudnative-pg" \
  "$fixture/k8s/infrastructure/auth" \
  "$fixture/k8s/infrastructure/monitoring/scrape-targets" \
  "$fixture/k8s/infrastructure/monitoring/prometheus-stack" \
  "$fixture/docs/operations"

cat >"$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml" <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: cnpg-default-alerts
  namespace: cnpg-system
  labels:
    release: kube-prometheus-stack
spec:
  groups:
    - name: cnp-default.rules
      rules:
        - alert: CNPGPluginBackupStale
          annotations:
            runbook_url: https://github.com/SmadjaPaul/kube-ops/blob/main/docs/operations/alert-runbooks.md#cnpgpluginbackupstale
          expr: |-
            (time() - max by (namespace, cluster) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp > 0)) > 8 * 86400
YAML

# Une regle d'un chemin reserve : hors perimetre, le test doit l'ignorer.
cat >"$fixture/k8s/infrastructure/auth/reserved.yaml" <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: reserved-auth-rule
  namespace: auth
spec:
  groups:
    - name: reserved.rules
      rules:
        - alert: ReservedAuthAlert
          annotations:
            summary: Regle d'un chemin reserve : hors perimetre du test.
          expr: |-
            kube_job_status_failed{namespace="auth"} > 0
YAML

cp "$repo_root/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml" \
  "$fixture/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml"
cp "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml" \
  "$fixture/k8s/infrastructure/monitoring/prometheus-stack/values.yaml"

cat >"$fixture/docs/operations/alert-runbooks.md" <<'YAML'
# Runbooks des alertes locales (Prometheus)

### CNPGPluginBackupStale
- **Signal** : fixture.
YAML

if ! check_root "$fixture"; then
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: la fixture valide a ete refusee" >&2
  exit 1
fi

# Un label retire doit etre detecte.
cp "$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml" "$work/fixture-rules.yaml"
sed -i '/release: kube-prometheus-stack/d' "$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml"
if out="$(check_root "$fixture" 2>&1)"; then
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: un label release retire n'a pas ete detecte" >&2
  exit 1
fi
grep -q 'label release=kube-prometheus-stack absent' <<<"$out" ||
  { echo "PROMETHEUS_RULE_CONTRACT=FAIL: raison du label absente : $out" >&2; exit 1; }

# Une ancre absente doit etre detectee.
cp "$work/fixture-rules.yaml" "$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml"
sed -i 's|#cnpgpluginbackupstale|#cnpgpluginbackupstale-inexistant|' \
  "$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml"
if out="$(check_root "$fixture" 2>&1)"; then
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: une ancre absente n'a pas ete detectee" >&2
  exit 1
fi
grep -q 'ancre #cnpgpluginbackupstale-inexistant absente' <<<"$out" ||
  { echo "PROMETHEUS_RULE_CONTRACT=FAIL: raison de l'ancre absente : $out" >&2; exit 1; }

rules="$(grep -rl --include='*.yaml' --include='*.yml' 'kind: PrometheusRule' "$repo_root/k8s" | wc -l | tr -d ' ')"
echo "PROMETHEUS_RULE_CONTRACT=PASS files=$rules"
