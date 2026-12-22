#!/usr/bin/env bash
# PLT-630 : tout PrometheusRule ecrit dans k8s/ est charge par Prometheus et
# chaque alerte porte un runbook.
#
# Pourquoi : le chart kube-prometheus-stack ne selectionne que les
# PrometheusRule portant le label `release: kube-prometheus-stack`
# (ruleSelector du Prometheus) : sans ce label, la regle est dans Git, Argo la
# deploie, et Prometheus ne l'evalue jamais (PLT-622, PLT-630). Une alerte sans
# runbook ne dit pas quoi faire quand elle sonne. Une alerte dont la metrique
# est retiree par un relabeling ne peut jamais sonner (PLT-459).
#
# Controles (hors ligne : yq, jq, python3 ; aucun reseau, aucune ecriture dans
# le depot, aucun port fixe) :
#   1. tout PrometheusRule de k8s/ porte le label `release: kube-prometheus-stack` ;
#   2. chaque alerte d'un PrometheusRule de k8s/ porte un `runbook_url` ;
#   3. chaque `runbook_url` vers docs/operations/alert-runbooks.md vise une ancre
#      qui existe dans ce document ;
#   4. chaque metrique lue par les regles concernees survit aux relabelings qui
#      les suppriment (PodMonitor cnpg-instances, kube-state-metrics) ;
#   5. chaque alerte de k8s/, chemins reserves et values Helm compris, porte un label
#      `automation` valide (PLT-992, D-2026-12-21-02) ; les regles du chart sont controlees
#      au rendu par alertmanager-watchdog-promtool-test.sh ;
#      une alerte de sauvegarde reste `human`.
#
# Exemptions : k8s/infrastructure/auth/ et k8s/infrastructure/security/ sont des
# chemins reserves (scripts/optio/pr-scope-check.sh), hors perimetre PLT-630 (controles 1 a 4).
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
readonly RESERVED_ROOTS=("k8s/infrastructure/auth" "k8s/infrastructure/security")

# Regles dont l'activation est verifiee metrique par metrique : les trois
# PrometheusRule qui n'etaient pas charges (PLT-630) et les regles Optio.
readonly CHECKED_METRIC_RULES=(
  "k8s/infrastructure/database/cloudnative-pg/rules.yaml"
  "k8s/infrastructure/database/pg-shared-homelab/dump-alerts.yaml"
  "k8s/applications/automation/hassio/ha-mcp-token-rotate.yaml"
  "k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml"
)

# check_automation <racine> : controle 5, sur tout fichier YAML qui declare une alerte.
check_automation() {
  local root="$1" file bad failed=0
  while IFS= read -r file; do
    if git -C "$root" check-ignore -q "$file" 2>/dev/null; then continue; fi
    bad="$(yq -o=json -I=0 '.' "$file" | jq -r '
      .. | objects | select(has("alert") and has("expr"))
      | (.labels.automation // "absent") as $level
      | if ($level | test("^(reflex|investigate|human|runbook:[a-z0-9-]+)$") | not)
        then "alerte \(.alert) : label automation invalide (\($level))"
        elif (.alert | test("velero|backup|dump|archivetime"; "i")) and $level != "human"
        then "alerte \(.alert) : une sauvegarde reste human"
        else empty end')" || { echo "yq n'a pas pu lire ${file#"$root"/}" >&2; return 1; }
    [ -z "$bad" ] || { printf '%s\n' "$bad" >&2; failed=1; }
  done < <(grep -rlE --include='*.yaml' --include='*.yml' '(^|[[:space:]{,])(alert:[[:space:]]|"alert"[[:space:]]*:)' "$root/k8s" | sort)
  # Regles du chart : le rendu est controle par alertmanager-watchdog-promtool-test.sh. Ici, seul
  # le piege connu : additionalRuleLabels etiquette aussi les recording rules et vide des series.
  if yq -e '.defaultRules | has("additionalRuleLabels")' \
    "$root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml" >/dev/null 2>&1; then
    echo "regles du chart : additionalRuleLabels interdit, utiliser additionalRuleGroupLabels" >&2
    failed=1
  fi
  return "$failed"
}

# check_root <racine> : controle les regles d'une racine (depot ou fixture).
check_root() {
  local root="$1" rel file skip reserved
  check_automation "$root" || return 1
  local docs="$work/docs.jsonl"
  : >"$docs"
  while IFS= read -r file; do
    rel="${file#"$root"/}"
    skip=no
    for reserved in "${RESERVED_ROOTS[@]}"; do
      case "$rel" in "$reserved" | "$reserved"/*) skip=yes ;; esac
    done
    [ "$skip" = no ] || continue
    # Cache de rendu ignore par git (charts/) : hors depot. Hors depot git (fixture), tout est lu.
    if git -C "$root" check-ignore -q "$file" 2>/dev/null; then continue; fi
    yq -o=json -I=0 '[.]' "$file" 2>"$work/err" |
      jq -c --arg path "$rel" '[.[] | {path: $path, doc: .}]' >>"$docs" ||
      { echo "yq n'a pas pu lire $rel : $(tr '\n' ' ' <"$work/err")" >&2; return 1; }
  done < <(grep -rl --include='*.yaml' --include='*.yml' 'kind: PrometheusRule' "$root/k8s" | sort)

  # Les guillemets et accolades autour de la valeur sont retires : une URL
  # quotee ou collee a une accolade reste une URL.
  grep -rhoE 'runbook_url:[[:space:]]*[^[:space:]]+' "$root/k8s" 2>/dev/null |
    sed -e 's/^runbook_url:[[:space:]]*//' -e 's/^["'"'"']//' -e 's/["'"'"'}]//g' |
    sort -u >"$work/runbook-urls.txt"
  yq -o=json -I=0 '[.]' "$root/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml" |
    jq -c . >"$work/cnpg-podmonitor.json"
  yq -o=json -I=0 '[.]' "$root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml" |
    jq -c . >"$work/prometheus-values.json"
  : >"$work/checked-metric-rules.txt"
  for rel in "${CHECKED_METRIC_RULES[@]}"; do
    [ -f "$root/$rel" ] && printf '%s\n' "$rel" >>"$work/checked-metric-rules.txt"
  done

  python3 -I - "$docs" "$work/runbook-urls.txt" "$root/docs/operations/alert-runbooks.md" \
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


# 1. label de selection, 2. runbook par alerte.
rules = []
with open(docs_path, encoding="utf-8") as handle:
    for line in handle:
        if not line.strip():
            continue
        for entry in json.loads(line):
            doc = entry["doc"]
            if not isinstance(doc, dict) or doc.get("kind") != "PrometheusRule":
                continue
            meta = doc.get("metadata") or {}
            if (meta.get("labels") or {}).get("release") != "kube-prometheus-stack":
                problems.append("PrometheusRule %s : label release=kube-prometheus-stack "
                                "absent, Prometheus ne chargerait pas la regle" % meta.get("name", "?"))
            for group in ((doc.get("spec") or {}).get("groups") or []):
                for rule in (group.get("rules") or []):
                    if rule.get("alert") and not (rule.get("annotations") or {}).get("runbook_url"):
                        problems.append("alerte %s : aucun runbook_url" % rule["alert"])
            rules.append((entry["path"], doc))

# 3. les ancres des runbook_url existent. Ancres GitHub : minuscules, ponctuation
# retiree, espaces en tirets.
anchors = set()
with open(runbook_path, encoding="utf-8") as handle:
    for line in handle:
        match = re.match(r"^#{1,6}\s+(.*?)\s*$", line)
        if match:
            anchors.add(re.sub(r"[^\w\- ]", "", match.group(1).lower()).replace(" ", "-"))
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

# 4. les metriques lues survivent aux relabelings.
keep = []
for doc in read_json(podmonitor_path):
    for endpoint in ((doc.get("spec") or {}).get("podMetricsEndpoints") or []):
        for relabeling in endpoint.get("metricRelabelings") or []:
            if relabeling.get("action") == "keep" and relabeling.get("regex"):
                keep.append(relabeling["regex"])
denylist, monitor_relabelings = [], []
for doc in read_json(values_path):
    if not isinstance(doc, dict):
        continue
    ksm = doc.get("kube-state-metrics") or {}
    denylist.extend(ksm.get("metricDenylist") or [])
    monitor = ((ksm.get("prometheus") or {}).get("monitor") or {})
    monitor_relabelings.extend(monitor.get("metricRelabelings") or [])


def metric_survives(metric, namespaces):
    """Une metrique retiree par un relabeling ne produit aucune serie : la regle
    qui la lit ne peut jamais sonner."""
    if metric.startswith(("cnpg_", "barman_cloud_")):
        # Seules les familles listees par le PodMonitor cnpg-instances sont scrapees.
        if keep and not any(re.fullmatch(pattern, metric) for pattern in keep):
            return False, "PodMonitor cnpg-instances (keep %s)" % ", ".join(keep)
        return True, ""
    if metric.startswith("kube_"):
        # metricDenylist de kube-state-metrics : recherche non ancree (cf. le
        # commentaire de values.yaml). metricRelabelings du chart : ancres.
        for pattern in denylist:
            if re.search(pattern, metric):
                return False, "kube-state-metrics metricDenylist (%s)" % pattern
        for relabeling in monitor_relabelings:
            labels, regex = relabeling.get("sourceLabels") or [], relabeling.get("regex")
            if relabeling.get("action") != "drop" or not regex or not labels:
                continue
            separator = relabeling.get("separator") or ";"
            for namespace in namespaces:
                joined = separator.join(metric if l == "__name__" else namespace for l in labels)
                if re.fullmatch(regex, joined):
                    return False, "kube-state-metrics metricRelabelings (%s)" % regex
        return True, ""
    # Autres sources (Velero, Alloys, node_exporter) : hors perimetre de ce test.
    return True, ""


def metrics_of(expr):
    """Noms de metriques lus par une expression PromQL."""
    cleaned = re.sub(r"\{[^{}]*\}", " ", expr)
    cleaned = re.sub(r"\b[a-zA-Z_][a-zA-Z0-9_]*\s*\(", " ", cleaned)
    cleaned = re.sub(r"\b(?:by|on|without|ignoring|group_left|group_right)\s*\([^()]*\)", " ", cleaned)
    names = set(re.findall(r"\b[a-zA-Z_][a-zA-Z0-9_]*\b", cleaned))
    return sorted(n for n in names if n.startswith(("cnpg_", "barman_cloud_", "kube_")))


with open(checked_path, encoding="utf-8") as handle:
    checked = {line.strip() for line in handle if line.strip()}
for path, doc in rules:
    if path not in checked:
        continue
    for group in ((doc.get("spec") or {}).get("groups") or []):
        for rule in (group.get("rules") or []):
            expr = rule.get("expr")
            if not expr:
                continue
            namespaces = {doc.get("metadata", {}).get("namespace")}
            namespaces |= set(re.findall(r'namespace\s*(?:=~|!=|=)\s*"([^"]*)"', expr))
            namespaces = sorted(n for n in namespaces if n)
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
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: une regle n'est pas chargee, n'a pas de runbook ou de label automation, ou lit une metrique retiree" >&2
  exit 1
fi

# --- fixtures negatives ----------------------------------------------------------
# Le bac a sable reproduit le defaut : une regle sans label, une ancre absente.
fixture="$work/fixture"
mkdir -p "$fixture/k8s/infrastructure/database/cloudnative-pg" "$fixture/k8s/infrastructure/auth" \
  "$fixture/k8s/infrastructure/monitoring/scrape-targets" \
  "$fixture/k8s/infrastructure/monitoring/prometheus-stack" "$fixture/docs/operations"

cat >"$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml" <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: cnpg-default-alerts, namespace: cnpg-system, labels: {release: kube-prometheus-stack}}
spec:
  groups:
    - name: cnp-default.rules
      rules:
        - alert: CNPGPluginBackupStale
          labels: {automation: human}
          annotations: {runbook_url: "https://github.com/SmadjaPaul/kube-ops/blob/main/docs/operations/alert-runbooks.md#cnpgpluginbackupstale"}
          expr: "(time() - max by (namespace, cluster) (barman_cloud_cloudnative_pg_io_last_available_backup_timestamp > 0)) > 8 * 86400"
YAML

# Une regle d'un chemin reserve : hors perimetre, le test doit l'ignorer.
cat >"$fixture/k8s/infrastructure/auth/reserved.yaml" <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: reserved-auth-rule, namespace: auth}
spec:
  groups:
    - name: reserved.rules
      rules:
        - alert: ReservedAuthAlert
          labels: {automation: investigate}
          annotations: {summary: Regle d'un chemin reserve, hors perimetre du test.}
          expr: "kube_job_status_failed{namespace=\"auth\"} > 0"
YAML


cp "$repo_root/k8s/infrastructure/monitoring/scrape-targets/cnpg-podmonitor.yaml" \
  "$fixture/k8s/infrastructure/monitoring/scrape-targets/"
cp "$repo_root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml" \
  "$fixture/k8s/infrastructure/monitoring/prometheus-stack/"
printf '# Runbooks des alertes locales (Prometheus)\n\n### CNPGPluginBackupStale\n- **Signal** : fixture.\n' \
  >"$fixture/docs/operations/alert-runbooks.md"

if ! check_root "$fixture"; then
  echo "PROMETHEUS_RULE_CONTRACT=FAIL: la fixture valide a ete refusee" >&2
  exit 1
fi

# Un label retire, puis une ancre absente : les deux doivent etre detectes.
expect_failure() {
  local attendu="$1" out
  if out="$(check_root "$fixture" 2>&1)"; then
    echo "PROMETHEUS_RULE_CONTRACT=FAIL: $2 n'a pas ete detecte" >&2
    exit 1
  fi
  grep -q "$attendu" <<<"$out" ||
    { echo "PROMETHEUS_RULE_CONTRACT=FAIL: raison absente : $out" >&2; exit 1; }
}
rules="$fixture/k8s/infrastructure/database/cloudnative-pg/rules.yaml"
cp "$rules" "$work/fixture-rules.yaml"
sed -i.bak '/release: kube-prometheus-stack/d' "$rules"
expect_failure 'label release=kube-prometheus-stack absent' "un label release retire"
cp "$work/fixture-rules.yaml" "$rules"
sed -i.bak 's|#cnpgpluginbackupstale|#cnpgpluginbackupstale-inexistant|' "$rules"
expect_failure 'ancre #cnpgpluginbackupstale-inexistant absente' "une ancre absente"
cp "$work/fixture-rules.yaml" "$rules"
sed -i.bak '/labels: {automation: human}/d' "$rules"
expect_failure 'CNPGPluginBackupStale : label automation invalide (absent)' "un label automation absent"
cp "$work/fixture-rules.yaml" "$rules"
sed -i.bak 's/automation: human/automation: reflex/' "$rules"
expect_failure 'CNPGPluginBackupStale : une sauvegarde reste human' "une sauvegarde automatisee"
cp "$work/fixture-rules.yaml" "$rules"
sed -i.bak 's/automation: investigate/automation: auto/' "$fixture/k8s/infrastructure/auth/reserved.yaml"
expect_failure 'ReservedAuthAlert : label automation invalide (auto)' "un niveau inconnu"
sed -i.bak 's/automation: auto/automation: investigate/' "$fixture/k8s/infrastructure/auth/reserved.yaml"
printf 'groups: [{name: g, rules: [{expr: up == 0, alert: CompactAlert}]}]\n' >"$fixture/k8s/compact.yaml"
expect_failure 'CompactAlert : label automation invalide (absent)' "une alerte en forme compacte"
printf '{"groups":[{"name":"g","rules":[{"alert":"JsonAlert","expr":"up == 0"}]}]}\n' >"$fixture/k8s/compact.yaml"
expect_failure 'JsonAlert : label automation invalide (absent)' "une alerte en JSON compact"
rm "$fixture/k8s/compact.yaml"
values="$fixture/k8s/infrastructure/monitoring/prometheus-stack/values.yaml"
yq -i '.defaultRules.additionalRuleLabels.automation = "investigate"' "$values"
expect_failure 'additionalRuleLabels interdit' "un label pose sur les recording rules"

files="$(grep -rl --include='*.yaml' --include='*.yml' 'kind: PrometheusRule' "$repo_root/k8s" | wc -l | tr -d ' ')"
echo "PROMETHEUS_RULE_CONTRACT=PASS files=$files"
