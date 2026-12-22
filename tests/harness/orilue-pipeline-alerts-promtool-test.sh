#!/usr/bin/env bash
# PLT-1013 : les alertes du CronJob orilue-pipeline sont muettes tant qu'il est
# suspendu et tirent sur un succes trop ancien ou un Job en echec. Controle aussi
# que les metriques lues sont collectees par kube-state-metrics.
#
# Outils : yq, python3, promtool (PROMTOOL=<chemin> pour surcharger).
# Sans promtool : BLOCKED (code 2), jamais un succes silencieux.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
for tool in "$promtool" yq python3; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "ORILUE_ALERTS_PROMTOOL=BLOCKED missing_tool=$tool" >&2
    exit 2
  }
done

fail() {
  echo "ORILUE_ALERTS_PROMTOOL=FAIL $*" >&2
  exit 1
}

work="$(mktemp -d "${TMPDIR:-/tmp}/orilue-alerts-promtool.XXXXXX")"
trap 'rm -rf "$work"' EXIT

app="$repo_root/k8s/applications/platform/orilue"
values="$repo_root/k8s/infrastructure/monitoring/prometheus-stack/values.yaml"

grep -qx '  - alerts.yaml' "$app/kustomization.yaml" || fail "alerts.yaml n'est pas une resource du root orilue"

# Annotations retirees : promtool les comparerait aussi.
yq '.spec | del(.groups[].rules[].annotations)' "$app/alerts.yaml" >"$work/orilue.rules.yaml"

# Chaque metrique lue doit passer le metricDenylist (regex non ancree) et les
# `drop` du ServiceMonitor de kube-state-metrics (regex ancree).
yq -o=json '."kube-state-metrics"' "$values" >"$work/ksm.json"
yq -r '.groups[].rules[].expr' "$work/orilue.rules.yaml" |
  grep -oE 'kube_[a-z0-9_]+' | sort -u >"$work/metrics"
[[ -s "$work/metrics" ]] || fail "aucune metrique extraite des regles"

collected() { # <ksm.json> <liste de metriques>
  python3 -I - "$1" "$2" <<'PY'
import json, re, sys
ksm = json.load(open(sys.argv[1]))
names = open(sys.argv[2]).read().split()
bad = []
for key in ("collectors", "metricAllowlist"):
    if ksm.get(key):
        bad.append(f"{key} surcharge : controle a etendre")
monitor = ksm.get("prometheus", {}).get("monitor", {})
rules = monitor.get("http", {}).get("metricRelabelings") or monitor.get("metricRelabelings") or []
def apply_rules(rules, labels):
    labels = dict(labels)
    for rule in rules:
        action = rule.get("action", "replace")
        if action == "labeldrop":
            pattern = rule.get("regex", "(.*)")
            labels = {k: v for k, v in labels.items() if re.fullmatch(pattern, k) is None}
            continue
        sources = rule.get("sourceLabels") or []
        value = rule.get("separator", ";").join(labels.get(l, "") for l in sources)
        matched = re.fullmatch(rule.get("regex", "(.*)"), value) is not None
        if action == "replace":
            target = rule.get("targetLabel")
            if target and matched:
                labels[target] = rule.get("replacement", "$1")
        elif action == "drop":
            if matched:
                return None
        elif action == "keep":
            if not matched:
                return None
        else:
            return "unsupported"
    return labels

for name in names:
    for pattern in ksm.get("metricDenylist") or []:
        if re.search(pattern, name):
            bad.append(f"{name} : ecartee par metricDenylist")
    labels = apply_rules(rules, {"__name__": name, "namespace": "orilue"})
    if labels == "unsupported":
        bad.append(f"{name} : action de relabeling non simulee")
    elif labels is None:
        bad.append(f"{name} : ecartee par metricRelabelings")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
}
collected "$work/ksm.json" "$work/metrics" || fail "metrique non collectee"
# Cas negatif : une metrique du denylist doit etre refusee.
echo kube_job_complete >"$work/denied"
if collected "$work/ksm.json" "$work/denied" >/dev/null; then
  fail "self-test : une metrique ecartee a ete acceptee"
fi

# Temps de promtool : epoch 0, donc 1 h = 3600. `_` = serie absente.
python3 -I - >"$work/orilue.test.yaml" <<'PY'
H = 3600
BASE = 'job="kube-state-metrics", namespace="orilue"'
CRON = BASE + ', cronjob="orilue-pipeline"'
JOB = 'orilue-pipeline-1'

def series(metric, labels, values):
    return f"      - series: '{metric}{{{labels}}}'\n        values: '{values}'\n"

def case(name, at, suspend, success=None, job_start=None, stale=False, failed=False):
    n = at * 60  # pas de 1 min
    out = f"  - name: {name}\n    interval: 1m\n    input_series:\n"
    out += series("kube_cronjob_created", CRON, f"0x{n}")
    out += series("kube_cronjob_spec_suspend", CRON, suspend(n))
    if success is not None:
        out += series("kube_cronjob_status_last_successful_time", CRON, f"{success * H}x{n}")
    if job_start is not None:
        labels = f'{BASE}, job_name="{JOB}"'
        out += series("kube_job_status_start_time", labels, f"{job_start * H}x{n}")
        out += series("kube_job_failed", labels + ', condition="true"', f"1x{n}")
    out += "    alert_rule_test:\n"
    for alert, fires, extra in (
        ("OriluePipelineStale", stale, "cronjob: orilue-pipeline"),
        ("OriluePipelineJobFailed", failed, f"job_name: {JOB}"),
    ):
        out += f"      - eval_time: {at}h\n        alertname: {alert}\n"
        if fires:
            out += ("        exp_alerts:\n          - exp_labels:\n"
                    "              severity: warning\n              automation: investigate\n"
                    f"              namespace: orilue\n              {extra}\n")
        else:
            out += "        exp_alerts: []\n"
    return out

active = lambda n: f"0x{n}"
suspended = lambda n: f"1x{n}"
# Suspendu pendant 40 h puis reactive.
resumed = lambda n: f"1x{40 * 60} 0x{n - 40 * 60}"

print("rule_files:\n  - orilue.rules.yaml\nevaluation_interval: 1m\ntests:")
print(case("suspendu", 48, suspended, success=1, job_start=2), end="")
print(case("suspendu-jamais-de-succes", 48, suspended), end="")
print(case("succes-recent", 48, active, success=47), end="")
print(case("succes-ancien", 48, active, success=20, stale=True), end="")
print(case("jamais-de-succes", 48, active, stale=True), end="")
print(case("echec", 48, active, success=30, job_start=40, failed=True), end="")
print(case("echec-sans-aucun-succes", 12, active, job_start=4, failed=True), end="")
print(case("echec-suivi-d-un-succes", 48, active, success=47, job_start=40), end="")
print(case("reactivation-recente", 50, resumed, success=1), end="")
print(case("reactivation-ancienne", 70, resumed, success=1, stale=True), end="")
PY

(cd "$work" && "$promtool" test rules orilue.test.yaml) || fail "les regles ne tirent pas comme attendu"

# Cas negatif : sans la garde de suspension, les cas suspendus doivent echouer.
sed -i.bak 's/== 0$/>= 0/' "$work/orilue.rules.yaml"
if (cd "$work" && "$promtool" test rules orilue.test.yaml) >"$work/negative.log" 2>&1; then
  fail "self-test : des regles sans garde de suspension ont ete acceptees"
fi

echo "ORILUE_ALERTS_PROMTOOL=PASS"
