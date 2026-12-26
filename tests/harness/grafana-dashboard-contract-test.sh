#!/usr/bin/env bash

set -euo pipefail

# grep : 0 = trouvé, 1 = rien, 2 et plus = erreur, qui fait échouer le contrôle.
found() {
  local rc=0
  grep "$@" >/dev/null || rc=$?
  [[ $rc -le 1 ]] || { echo "found: grep en erreur (code $rc)" >&2; exit "$rc"; }
  return "$rc"
}
catalog="k8s/infrastructure/monitoring/prometheus-stack/grafana-catalog.yaml"
factory_optio="k8s/infrastructure/monitoring/prometheus-stack/grafana-factory-optio.yaml"
agentgateway="k8s/infrastructure/monitoring/prometheus-stack/grafana-agentgateway.yaml"
ci_writes="k8s/infrastructure/monitoring/prometheus-stack/grafana-ci-writes.yaml"
conso="k8s/infrastructure/monitoring/prometheus-stack/grafana-conso-par-personne.yaml"
agentgateway_app="k8s/applications/platform/agentgateway/resources.yaml"
agentgateway_scrape="k8s/infrastructure/monitoring/scrape-targets/agentgateway-podmonitor.yaml"
values="k8s/infrastructure/monitoring/prometheus-stack/values.yaml"
folders=(
  '00 — Overview'
  '10 — Infrastructure'
  '20 — Kubernetes'
  '30 — Observability'
  '40 — Software Factory'
  '90 — Advanced Diagnostics'
)
expected_titles=(
  'Platform Overview'
  'Host & Hardware'
  'Storage & Backups'
  'Cluster & Workloads'
  'Networking'
  'Telemetry Pipeline'
  'Factory Optio'
  'Agentgateway'
  'CI Writes & Stability'
  'Consommation par personne'
)

[[ -f "$catalog" ]] || { echo "missing $catalog" >&2; exit 1; }
[[ -f "$factory_optio" ]] || { echo "missing $factory_optio" >&2; exit 1; }
[[ -f "$agentgateway" ]] || { echo "missing $agentgateway" >&2; exit 1; }
[[ -f "$ci_writes" ]] || { echo "missing $ci_writes" >&2; exit 1; }
[[ -f "$conso" ]] || { echo "missing $conso" >&2; exit 1; }
[[ -f "$agentgateway_app" ]] || { echo "missing $agentgateway_app" >&2; exit 1; }
[[ -f "$agentgateway_scrape" ]] || { echo "missing $agentgateway_scrape" >&2; exit 1; }
[[ -f "$values" ]] || { echo "missing $values" >&2; exit 1; }
command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

[[ "$(yq '.grafana.sidecar.dashboards.searchNamespace' "$values")" == "monitoring" ]] || {
  echo "dashboard sidecar must be scoped to monitoring" >&2
  exit 1
}
[[ "$(yq '.grafana.sidecar.dashboards.watchMethod' "$values")" == "SLEEP" ]] || {
  echo "dashboard sidecar must use SLEEP reconciliation" >&2
  exit 1
}

catalog_json="$(mktemp)"
factory_json="$(mktemp)"
agentgateway_json="$(mktemp)"
ci_writes_json="$(mktemp)"
dashboards_json="$(mktemp)"
factory_dashboard_json="$(mktemp)"
factory_prometheus_json="$(mktemp)"
mutated_json="$(mktemp)"
agentgateway_dashboard_json="$(mktemp)"
agentgateway_app_json="$(mktemp)"
agentgateway_config_yaml="$(mktemp)"
agentgateway_podmonitor_json="$(mktemp)"
trap 'rm -f "$catalog_json" "$factory_json" "$agentgateway_json" "$ci_writes_json" "$dashboards_json" \
  "$factory_dashboard_json" "$factory_prometheus_json" "$mutated_json" "$agentgateway_dashboard_json" "$agentgateway_app_json" \
  "$agentgateway_config_yaml" "$agentgateway_podmonitor_json"' EXIT

yq -o=json eval-all '[select(.kind == "ConfigMap")]' "$catalog" >"$catalog_json"
yq -o=json eval-all '[select(.kind == "ConfigMap")]' "$factory_optio" >"$factory_json"
yq -o=json eval-all '[select(.kind == "ConfigMap")]' "$agentgateway" >"$agentgateway_json"
yq -o=json eval-all '[select(.kind == "ConfigMap")]' "$ci_writes" >"$ci_writes_json"
# The whole catalogue: the curated ConfigMaps plus the Factory Optio, the
# Agentgateway and the CI Writes ones.
jq -s '.[0] + .[1] + .[2] + .[3] + .[4]' "$catalog_json" "$factory_json" "$agentgateway_json" \
  "$ci_writes_json" <(yq -o=json eval-all '[select(.kind == "ConfigMap")]' "$conso") >"$dashboards_json"

count="$(jq 'length' "$catalog_json")"
[[ "$count" -eq 7 ]] || { echo "expected 7 curated dashboards, got $count" >&2; exit 1; }

factory_count="$(jq 'length' "$factory_json")"
[[ "$factory_count" -eq 1 ]] || {
  echo "expected 1 Factory Optio dashboard, got $factory_count" >&2
  exit 1
}

agentgateway_count="$(jq 'length' "$agentgateway_json")"
[[ "$agentgateway_count" -eq 1 ]] || {
  echo "expected 1 Agentgateway dashboard, got $agentgateway_count" >&2
  exit 1
}

ci_writes_count="$(jq 'length' "$ci_writes_json")"
[[ "$ci_writes_count" -eq 1 ]] || {
  echo "expected 1 CI Writes dashboard, got $ci_writes_count" >&2
  exit 1
}

total="$(jq 'length' "$dashboards_json")"
[[ "$total" -eq 11 ]] || { echo "expected 11 dashboards in the catalogue, got $total" >&2; exit 1; }

jq -e '
  (map(.metadata.labels.grafana_dashboard == "1") | all) and
  ((map(.metadata.annotations.grafana_folder) | unique | sort) == ([
    "00 — Overview",
    "10 — Infrastructure",
    "20 — Kubernetes",
    "30 — Observability",
    "40 — Software Factory",
    "90 — Advanced Diagnostics"
  ] | sort)) and
  (map(.data | to_entries | length == 1) | all)
' "$dashboards_json" >/dev/null

jq -e '
  [.[].data[] | fromjson] as $dashboards |
  ($dashboards | map(.uid)) as $uids |
  (($dashboards | map(.uid) | length) == ($dashboards | map(.uid) | unique | length)) and
  ($dashboards | all(
    .uid and .title and .description and
    (.tags | type == "array" and length >= 2 and length <= 4) and
    (.tags | all(. as $tag | ["platform","infrastructure","kubernetes","observability","factory","data-platform","storage","network","security","advanced"] | index($tag) != null)) and
    (.panels | type == "array" and length > 0) and
    (.links | type == "array" and length > 0) and
    ([.links[]?.url | select(startswith("/d/")) | split("/")[2]] as $links |
      ($links | all(.[]; . as $uid | $uids | index($uid) != null))) and
    ([.panels[] | select(.type != "text") | .fieldConfig.defaults.unit] | all(. != null and length > 0)) and
    ([.panels[] | select(.type == "timeseries") | .targets[]] | all(has("legendFormat"))) and
    ([.panels[] | select(.type == "timeseries") | .options.legend] | all(. != null))
  ))
' "$dashboards_json" >/dev/null

for title in "${expected_titles[@]}"; do
  jq -e --arg title "$title" '[.[].data[] | fromjson | select(.title == $title)] | length == 1' "$dashboards_json" >/dev/null || {
    echo "missing expected dashboard: $title" >&2
    exit 1
  }
done

# --- Factory Optio (PLT-528) -------------------------------------------------
# The dashboard reads the Optio API metrics (0.26.4), scraped from the namespace
# `optio`. It must stay a read-only view of series that upstream really emits:
# the metric names and the labels below come from the upstream source
# (apps/api/src/telemetry/attributes.ts and apps/api/src/telemetry/metrics.ts of
# Optio 0.26.4), never from a guess.

jq -e '
  .[0].kind == "ConfigMap" and
  .[0].apiVersion == "v1" and
  .[0].metadata.name == "grafana-factory-optio-dashboard" and
  .[0].metadata.namespace == "monitoring" and
  .[0].metadata.labels.grafana_dashboard == "1" and
  .[0].metadata.annotations.grafana_folder == "40 — Software Factory" and
  (.[0].data | to_entries | length == 1) and
  (.[0].data | keys[0] | endswith(".json"))
' "$factory_json" >/dev/null || {
  echo "the Factory Optio dashboard must be one grafana_dashboard ConfigMap of the 40 — Software Factory folder" >&2
  exit 1
}

jq -r '.[0].data[]' "$factory_json" >"$factory_dashboard_json"

jq -e '
  .uid == "factory-optio" and
  .title == "Factory Optio" and
  (.description | type == "string" and length > 0) and
  .editable == false and
  (.panels | type == "array" and length > 0) and
  (([.panels[].id] | length) == ([.panels[].id] | unique | length)) and
  ([.panels[] | select(.type == "text")] | length == 1) and
  ([.panels[] | select(.type == "text") | .options.mode] | all(. == "markdown")) and
  ([.panels[] | select(.title == "Estimated cost by model (Optio estimate, not an invoice)")] | length == 1) and
  ([.panels[] | select(.type == "text") | .options.content] | join(" ") |
    test("MiniMax") and test("Agentgateway") and test("Linear"))
' "$factory_dashboard_json" >/dev/null || {
  echo "the Factory Optio dashboard must carry its uid, its title, a text panel with the limits and the cost panel" >&2
  exit 1
}

# Every metric family the ticket asks for must be queried.
for metric in optio_queue_depth optio_active_tasks optio_pod_count optio_tasks_total \
  optio_task_duration_seconds optio_task_tokens optio_task_cost_usd; do
  jq -e --arg metric "$metric" \
    '[.panels[].targets[]?.expr | select(test($metric))] | length > 0' \
    "$factory_dashboard_json" >/dev/null || {
    echo "the Factory Optio dashboard does not query $metric" >&2
    exit 1
  }
done

# No invented metric, no invented label: the names and the labels below are the
# ones the deployed upstream really emits. Prometheus adds the scrape labels,
# `le` comes from the histogram exposition.
#
# Optio 0.26.4 (apps/api/src/telemetry/attributes.ts and
# apps/api/src/telemetry/metrics.ts).
#
# Agentgateway v1.6.0 (crates/agentgateway/src/telemetry/metrics.rs of the
# deployed sources): GenAILabelsTokenUsage (gen_ai_token_type) flattened with
# GenAILabels (gen_ai_operation_name, gen_ai_system, gen_ai_request_model,
# gen_ai_response_model), RouteIdentifier (bind, gateway, listener, route,
# route_rule) and the custom metric fields of the gateway configuration.
# `api_key` is one of those custom fields: it is not native to the gateway,
# the repository declares it (config.metrics.fields.add).
upstream_labels() { # <metric> -> the labels it carries
  case "$1" in
    optio_tasks_total) echo "state agent_type model repo_url" ;;
    optio_task_duration_seconds) echo "terminal_state agent_type" ;;
    optio_task_cost_usd) echo "agent_type model repo_url" ;;
    optio_task_tokens) echo "agent_type model repo_url direction" ;;
    optio_queue_depth) echo "state" ;;
    optio_active_tasks) echo "" ;;
    optio_pod_count) echo "state" ;;
    optio_pr_watch_cycle_duration_seconds) echo "" ;;
    optio_state_transitions_total) echo "from to trigger" ;;
    optio_worker_job_duration_seconds) echo "worker success" ;;
    optio_pod_health_events_total) echo "event_type repo" ;;
    optio_webhook_deliveries_total) echo "event success" ;;
    agentgateway_gen_ai_client_token_usage)
      echo "gen_ai_token_type gen_ai_operation_name gen_ai_system gen_ai_request_model gen_ai_response_model bind gateway listener route route_rule api_key" ;;
    agentgateway_requests_total)
      echo "backend protocol method status reason bind gateway listener route route_rule api_key" ;;
    *) return 1 ;;
  esac
}

upstream_metric() { # <series> -> the metric a Prometheus series belongs to
  local series="$1" candidate
  if upstream_labels "$series" >/dev/null 2>&1; then
    echo "$series"
    return 0
  fi
  # A histogram exposes <name>_bucket, <name>_sum and <name>_count.
  for suffix in _bucket _sum _count; do
    candidate="${series%"$suffix"}"
    if [[ "$candidate" != "$series" ]] && upstream_labels "$candidate" >/dev/null 2>&1; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

scrape_labels="namespace job instance pod service endpoint le"

check_no_invented_label() { # <dashboard json> <metric prefix> <dashboard name> <upstream>
  local dashboard="$1" prefix="$2" who="$3" upstream="$4"
  local expr series_list metric used_labels allowed label
  local -a series_array
  while IFS= read -r expr; do
    [[ -n "$expr" ]] || continue
    series_list="$(printf '%s\n' "$expr" | grep -oE "${prefix}[a-z0-9_]+" | sort -u || true)"
    [[ -n "$series_list" ]] || {
      echo "the $who dashboard has an expression without a metric: $expr" >&2
      exit 1
    }
    mapfile -t series_array <<<"$series_list"
    [[ "${#series_array[@]}" -eq 1 ]] || {
      echo "an expression of the $who dashboard must query one metric family: $expr" >&2
      exit 1
    }
    metric="$(upstream_metric "${series_array[0]}")" || {
      echo "$upstream does not emit the metric ${series_array[0]} (expression: $expr)" >&2
      exit 1
    }
    # The labels of the selectors (label="value") and of the groupings (by (label)).
    used_labels="$(printf '%s\n' "$expr" |
      grep -oE '[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*(=~|!~|!=|=)[[:space:]]*"' |
      sed -E 's/[[:space:]]*(=~|!~|!=|=).*$//' | sort -u || true)"
    used_labels="$used_labels $(printf '%s\n' "$expr" |
      grep -oE 'by[[:space:]]*\([^)]*\)' |
      sed -E 's/^by[[:space:]]*\(//; s/\)$//' | tr ',' '\n' | tr -d ' \t' | sort -u || true)"
    allowed=" $(upstream_labels "$metric") $scrape_labels "
    for label in $used_labels; do
      [[ -n "$label" ]] || continue
      [[ "$allowed" == *" $label "* ]] || {
        echo "the label $label is not emitted by $metric (expression: $expr)" >&2
        exit 1
      }
    done
  done <<<"$(jq -r '[.panels[].targets[]?.expr | select(test("^minimax_quota_") | not)] | .[]' "$dashboard")"
}

# --- Factory Optio, delivery indicators (PLT-578) ----------------------------
# The only Loki queries this dashboard may hold: the `factory_dora_*` lines that
# the factory-dora CronJob prints in its own log, read through ${DS_LOKI}, in one
# fixed query shape. The metrics and the labels below are the ones emitted by
# scripts/factory_dora.py of agent-harness at the commit pinned by the CronJob.
# The stored lines end with a newline (Alloy loki.source.kubernetes keeps it): the
# value anchor must be `\s*$`, a bare `$` matches nothing and empties the panel.
# Every other target must name the Prometheus source, and keeps the check above.
split_delivery_targets() { # <dashboard json> -> the dashboard without its admitted Loki targets
  jq -e '
    {
      window_end_timestamp_seconds: [], deployments_per_day: [], lead_time_median_seconds: [],
      change_failure_ratio: [], recovery_time_median_seconds: [], rework_ratio: [], ci_first_pass_ratio: [],
      cost_per_delivered_ticket_usd: ["basis", "label", "estimate"],
      tokens_per_factory_ticket: [],
      estimated_cost_per_factory_ticket_usd: [], recovered_outages: [], open_outages: [],
      status: ["indicator", "status"],
      case: ["indicator", "repo", "pr", "result"]
    } as $emitted |
    {type: "loki", uid: "${DS_LOKI}"} as $source |
    ("^last_over_time\\(\\{namespace=\"monitoring\", container=\"factory-dora\"\\} " +
      "\\|~ \"\\^factory_dora_(?<metric>[a-z_]+)\\[\\{ \\]\"" +
      "(?<stages>( \\| regexp `(?<l>[a-z]+)=\"\\(\\?P<\\k<l>>\\[\\^\"\\]\\*\\)\"`| \\| indicator=`[a-z_]+`)*)" +
      " \\| regexp ` \\(\\?P<value>\\[0-9\\.e\\+-\\]\\+\\)\\\\s\\*\\$` \\| unwrap value \\[26h\\]\\)" +
      " by \\((?<by>[a-z,]+)\\)( \\* 1000)?$") as $shape |
    def delivery:
      (.expr // "") as $expr |
      if has("datasource") or ($expr | test($shape) | not) then false else
        ($expr | capture($shape)) as $q |
        [$q.stages | scan("\\?P<([a-z]+)>") | .[0]] as $read |
        (($emitted | has($q.metric)) and
          (($read - $emitted[$q.metric]) == []) and
          (($q.stages | test("indicator=`") | not) or ($read | index("indicator") != null)) and
          (($expr | endswith(" * 1000") | not) or $q.metric == "window_end_timestamp_seconds") and
          ((($q.by | split(",")) - $read - ["container"]) == []))
      end;
    ([.templating.list[] | select(.name == "DS_LOKI")] | length == 1 and all(.type == "datasource" and .query == "loki")) as $named |
    .panels |= map(.datasource as $panel | if has("targets") then
      .targets |= map(select(($named and $panel == $source and delivery) | not))
    else . end) |
    {type: "prometheus", uid: "prometheus"} as $prometheus |
    [.panels[] | .datasource as $panel | .targets[]? | select((.datasource // $panel) != $prometheus) | .expr] as $refused |
    if any(.panels[]; has("panels")) then
      error("the Factory Optio dashboard nests panels in a collapsed row, which this contract does not read")
    elif $refused != [] then
      error("the Factory Optio dashboard has a query outside Prometheus and the delivery indicators: " + ($refused | tostring))
    else . end
  ' "$1"
}

split_delivery_targets "$factory_dashboard_json" >"$factory_prometheus_json" || exit 1
check_no_invented_label "$factory_prometheus_json" 'optio_' 'Factory Optio' 'Optio 0.26.4'

# The tariff that prices the Factory tokens in factory-dora is the versioned catalogue, every model and alias.
diff <(yq -o=json k8s/applications/platform/agentgateway/cost-catalog.yaml | jq -S '[.catalog[]
    | ([.usd_per_million_tokens | .input, .output, .cache_read | tonumber + 0]) as $price
    | (.model, (.aliases // [])[]) | {key: ., value: $price}] | from_entries') \
  <(yq -r '.spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == "FACTORY_TARIFF") | .value' \
    k8s/infrastructure/monitoring/factory-dora/cronjob.yaml | jq -S 'map_values(map(. + 0))') >&2 || {
  echo "factory-dora FACTORY_TARIFF differs from agentgateway/cost-catalog.yaml" >&2
  exit 1
}

# PLT-1117: Loki keeps the delivery readings 90 days. A renamed container would silently fall back to 168h.
dora_stream="$(yq -r '.spec.jobTemplate.spec.template.spec.containers[0].name as $c
  | "{namespace=\"" + .metadata.namespace + "\", container=\"" + $c + "\"}"' k8s/infrastructure/monitoring/factory-dora/cronjob.yaml)"
[[ "$(dora_stream="$dora_stream" yq -r '.loki.limits_config.retention_stream[] | select(.selector == strenv(dora_stream)) | .period' \
  k8s/infrastructure/monitoring/loki/values.yaml)" == "2160h" ]] || {
  echo "Loki does not keep the factory-dora stream for 2160h" >&2
  exit 1
}
# The data contract (agent-harness docs/data-contracts/cout-delai-ticket.odcs.yaml) promises this schedule and this retention.
[[ "$(yq -r '.spec.schedule + " " + .spec.timeZone' k8s/infrastructure/monitoring/factory-dora/cronjob.yaml)" == "40 4 * * * Europe/Paris" ]] || {
  echo "factory-dora schedule differs from the data contract: change both" >&2
  exit 1
}

# Negative cases: each change must be refused, or the exception above is too wide.
refuse_delivery() { # <case> <jq change of the Factory Optio dashboard>
  jq "(.panels[] | select(.title == \"CI green on first pass\")) |= ($2)" "$factory_dashboard_json" >"$mutated_json"
  if cmp -s <(jq -S . "$factory_dashboard_json") <(jq -S . "$mutated_json"); then
    echo "the negative case changes nothing: $1" >&2
    exit 1
  fi
  if (split_delivery_targets "$mutated_json" >"$factory_prometheus_json" &&
    check_no_invented_label "$factory_prometheus_json" 'optio_' 'Factory Optio' 'Optio 0.26.4') 2>/dev/null; then
    echo "the Factory Optio dashboard contract accepts: $1" >&2
    exit 1
  fi
}
refuse_delivery 'another Loki source' '.datasource.uid = "other-loki"'
refuse_delivery 'a source set on the target' '.targets[0].datasource = {type: "loki", uid: "other-loki"}'
refuse_delivery 'the delivery query on Prometheus' '.datasource = {type: "prometheus", uid: "prometheus"}'
refuse_delivery 'the logs of another container' '.targets[0].expr |= sub("factory-dora"; "optio-api")'
refuse_delivery 'the logs of another namespace' '.targets[0].expr |= sub("monitoring"; "optio")'
refuse_delivery 'a metric the job does not emit' '.targets[0].expr |= sub("ci_first_pass_ratio"; "invented_ratio")'
refuse_delivery 'a label the metric does not carry' '.targets[0].expr |= sub("by \\(container\\)"; "by (repo)")'
refuse_delivery 'an end anchor that refuses the trailing newline' '.targets[0].expr |= sub("\\\\s\\*"; "")'
refuse_delivery 'a raw log query' '.targets[0].expr = "{namespace=\"monitoring\", container=\"factory-dora\"}"'
refuse_delivery 'a Loki query that names an Optio metric' '.targets[0].expr = "{namespace=\"optio\"} |= \"optio_tasks_total\""'
refuse_delivery 'an Optio metric on a source without a type' \
  '.datasource = {uid: "P8E80F9AEF21F6940"} | .targets[0].expr = "{namespace=\"optio\"} |= \"optio_tasks_total\""'
refuse_delivery 'an Optio metric on a source given by its name' \
  '.datasource = "Loki" | .targets[0].expr = "{namespace=\"optio\"} |= \"optio_tasks_total\""'
refuse_delivery 'a query hidden in a collapsed row' '{id, title, type: "row", collapsed: true, panels: [.]}'
refuse_delivery 'a second query added to an admitted one' '.targets[0].expr += " or vector(0)"'

# PLT-949: the MiniMax quota panels read json_exporter series. Each one must exist in the exporter
# configuration (metric name, or metric name followed by the key of its `values`).
minimax_exporter="k8s/applications/platform/agentgateway/minimax-quota-exporter.yaml"
minimax_config="$(yq -r 'select(.kind == "ConfigMap") | .data."config.yml"' "$minimax_exporter")"
minimax_series="$(printf '%s\n' "$minimax_config" | yq -r '.modules.minimax.metrics[] | .name as $n | ((.values // {}) | keys | .[] | $n + "_" + .), $n')"
while IFS= read -r series; do
  [[ -n "$series" ]] || continue
  grep -qxF "$series" <<<"$minimax_series" || {
    echo "the Factory Optio dashboard queries $series, which the MiniMax exporter configuration does not emit" >&2
    exit 1
  }
done < <(jq -r '[.panels[].targets[]?.expr | select(test("^minimax_quota_")) | capture("^(?<m>minimax_quota_[a-z_0-9]+)").m] | unique | .[]' "$factory_dashboard_json")

# --- Agentgateway (PLT-536) --------------------------------------------------
# The dashboard reads the Prometheus metrics of the gateway itself
# (agentgateway_*), served by the deployed Agentgateway v1.6.0 on /metrics
# (STATS_ADDR, default 0.0.0.0:15020) and scraped from the namespace
# `agentgateway`. The metric names and the labels are the ones the deployed
# version really emits (crates/agentgateway/src/telemetry/metrics.rs of the
# v1.6.0 sources): the token family `agentgateway_gen_ai_client_token_usage`
# and the request counter `agentgateway_requests_total`.
#
# The gateway emits no per-key label of its own: `api_key` is a custom metric
# field that this repository declares in the gateway configuration
# (config.metrics.fields.add -> apiKey.name). The contract below refuses a
# dashboard that uses that label without the declaration, a scrape target that
# does not exist, or a port that the network policy does not open.

jq -e '
  .[0].kind == "ConfigMap" and
  .[0].apiVersion == "v1" and
  .[0].metadata.name == "grafana-agentgateway-dashboard" and
  .[0].metadata.namespace == "monitoring" and
  .[0].metadata.labels.grafana_dashboard == "1" and
  .[0].metadata.annotations.grafana_folder == "40 — Software Factory" and
  (.[0].data | to_entries | length == 1) and
  (.[0].data | keys[0] | endswith(".json"))
' "$agentgateway_json" >/dev/null || {
  echo "the Agentgateway dashboard must be one grafana_dashboard ConfigMap of the 40 — Software Factory folder" >&2
  exit 1
}

jq -r '.[0].data[]' "$agentgateway_json" >"$agentgateway_dashboard_json"

jq -e '
  .uid == "agentgateway" and
  .title == "Agentgateway" and
  (.description | type == "string" and length > 0) and
  .editable == false and
  (.panels | type == "array" and length > 0) and
  (([.panels[].id] | length) == ([.panels[].id] | unique | length)) and
  ([.panels[] | select(.type == "text")] | length == 1) and
  ([.panels[] | select(.type == "text") | .options.mode] | all(. == "markdown")) and
  ([.panels[] | select(.title == "Tokens per API key per day (input / output)")] | length == 1) and
  ([.panels[] | select(.title == "Tokens per model (input / output)")] | length == 1) and
  ([.panels[] | select(.title == "Estimated cost per model (estimation, not an invoice)")] | length == 1) and
  ([.panels[] | select(.title == "Rate of 429 responses")] | length == 1) and
  ([.panels[] | select(.type == "text") | .options.content] | join(" ") |
    test("Agentgateway") and
    test("apiKey.name") and
    test("agentgateway_gen_ai_client_token_usage") and
    test("estimation") and
    test("MiniMax") and
    test("4 USD/M \\| 20 USD/M \\| 0.20 USD/M") and
    test("2 USD/M \\| 10 USD/M \\| 0.10 USD/M") and
    test("0.30 USD/M \\| 1.20 USD/M \\| 0.06 USD/M") and
    test("0.15 USD/M \\| 0.60 USD/M \\| 0.015 USD/M") and
    test("0.80 USD/M \\| 3.10 USD/M \\| 0.05 USD/M") and
    test("platform.minimax.io/docs/pricing/overview") and
    test("platform.claude.com/docs/en/about-claude/pricing") and
    test("2026-11-27") and
    test("2026-12-05"))
' "$agentgateway_dashboard_json" >/dev/null || {
  echo "the Agentgateway dashboard must carry its uid, its title, its panels, the limits and the tariff of the estimate" >&2
  exit 1
}

# Every metric family the ticket asks for must be queried.
for metric in agentgateway_gen_ai_client_token_usage agentgateway_requests_total; do
  jq -e --arg metric "$metric" \
    '[.panels[].targets[]?.expr | select(test($metric))] | length > 0' \
    "$agentgateway_dashboard_json" >/dev/null || {
    echo "the Agentgateway dashboard does not query $metric" >&2
    exit 1
  }
done

# The estimate applies the tariff written in the dashboard: the rates of the
# queries and the rates of the text panel must be the same ones. PLT-568: the
# MiniMax models are priced too (the panel used to cover code/frontier only).
# The catalogue of the repository (k8s/applications/platform/agentgateway/cost-catalog.yaml)
# and its contract test carry the detail.
jq -e '
  [.panels[] | select(.title == "Estimated cost per model (estimation, not an invoice)") | .targets[].expr] as $exprs |
  ($exprs | length == 21) and
  ($exprs | any(test("\\* 4 / 1000000"))) and
  ($exprs | any(test("\\* 20 / 1000000"))) and
  ($exprs | any(test("\\* 0.20 / 1000000"))) and
  ($exprs | any(test("personal/rakazo-claude\\|claude-sonnet-5-6"))) and
  ($exprs | any(test("\\* 2 / 1000000"))) and
  ($exprs | any(test("\\* 10 / 1000000"))) and
  ($exprs | any(test("\\* 0.10 / 1000000"))) and
  ($exprs | any(test("\\* 0.30 / 1000000"))) and
  ($exprs | any(test("\\* 1.20 / 1000000"))) and
  ($exprs | any(test("\\* 0.06 / 1000000"))) and
  ($exprs | any(test("\\* 0.15 / 1000000"))) and
  ($exprs | any(test("\\* 0.60 / 1000000"))) and
  ($exprs | any(test("\\* 0.015 / 1000000"))) and
  ($exprs | any(test("personal/famille\\|text/research\\|text/strongest\\|MiniMax-M4"))) and
  ($exprs | any(test("\\* 0.80 / 1000000"))) and
  ($exprs | any(test("\\* 3.10 / 1000000"))) and
  ($exprs | any(test("\\* 0.05 / 1000000"))) and
  ($exprs | any(test("code/standard\\|DeepSeek-Flash"))) and
  ($exprs | any(test("\\* 0.006 / 1000000"))) and
  ($exprs | any(test("chatgpt-image-latest\\|MiniMax-H3-Image"))) and
  ($exprs | any(test("\\* 2.30 / 1000000"))) and
  ($exprs | any(test("\\* 3.80 / 1000000")))
' "$agentgateway_dashboard_json" >/dev/null || {
  echo "the estimated cost of the Agentgateway dashboard must apply the tariff written in the dashboard" >&2
  exit 1
}

# The total cost panel sums the same tariffs, model by model.
jq -e '
  [.panels[] | select(.title == "Estimated cost over the selected period (estimation)") | .targets[].expr] as $exprs |
  ($exprs | length == 1) and
  ($exprs | all(test("text/strong\\|MiniMax-M3"))) and
  ($exprs | all(test("text/fast\\|MiniMax-M3.1-Flash"))) and
  ($exprs | all(test("\\* 0.30 / 1000000"))) and
  ($exprs | all(test("\\* 1.20 / 1000000"))) and
  ($exprs | all(test("\\* 0.06 / 1000000"))) and
  ($exprs | all(test("\\* 0.15 / 1000000"))) and
  ($exprs | all(test("\\* 0.60 / 1000000"))) and
  ($exprs | all(test("\\* 0.015 / 1000000"))) and
  ($exprs | all(test("personal/famille\\|text/research\\|text/strongest\\|MiniMax-M4"))) and
  ($exprs | all(test("\\* 0.80 / 1000000"))) and
  ($exprs | all(test("\\* 3.10 / 1000000"))) and
  ($exprs | all(test("\\* 0.05 / 1000000")))
' "$agentgateway_dashboard_json" >/dev/null || {
  echo "the total estimated cost of the Agentgateway dashboard must apply the tariff of every priced model" >&2
  exit 1
}

check_no_invented_label "$agentgateway_dashboard_json" 'agentgateway_' 'Agentgateway' 'Agentgateway v1.6.0'

# The Loki exception stops at Factory Optio (PLT-578): this dashboard refuses the same panel.
jq --slurpfile factory "$factory_dashboard_json" \
  '.panels += [$factory[0].panels[] | select(.title == "CI green on first pass")]' \
  "$agentgateway_dashboard_json" >"$mutated_json"
if (check_no_invented_label "$mutated_json" 'agentgateway_' 'Agentgateway' 'Agentgateway v1.6.0') 2>/dev/null; then
  echo "the Agentgateway dashboard contract accepts a delivery indicator query" >&2
  exit 1
fi

# The source of the metrics must exist in the repository, otherwise the panels
# stay empty: the custom field `api_key`, the scraped port and its network
# policy.
yq -o=json eval-all '[.]' "$agentgateway_app" >"$agentgateway_app_json"

jq -r '.[] | select(.kind == "ConfigMap" and .metadata.name == "agentgateway-config")
  | .data["config.yaml"]' "$agentgateway_app_json" >"$agentgateway_config_yaml"

yq -e '.config.metrics.fields.add.api_key == "apiKey.name"' "$agentgateway_config_yaml" >/dev/null || {
  echo "the gateway configuration must declare the custom metric field api_key (apiKey.name): the dashboard labels are not invented" >&2
  exit 1
}

jq -e '[.[] | select(.kind == "Deployment" and .metadata.name == "agentgateway")
  | .spec.template.spec.containers[] | select(.name == "agentgateway")
  | .ports[] | select(.name == "stats") | .containerPort] == [15020]' "$agentgateway_app_json" >/dev/null || {
  echo "the agentgateway container must expose the named port stats on 15020 (STATS_ADDR default)" >&2
  exit 1
}

jq -e '[.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == "agentgateway-private")
  | .spec.ingress[] | select(any(.toPorts[]?; any(.ports[]; .port == "15020")))
  | select(any(.fromEndpoints[]?; .matchLabels["k8s:io.kubernetes.pod.namespace"] == "monitoring"))] | length == 1' \
  "$agentgateway_app_json" >/dev/null || {
  echo "the CiliumNetworkPolicy of the gateway must admit the namespace monitoring on 15020/TCP" >&2
  exit 1
}

yq -o=json eval-all '[select(.kind == "PodMonitor")]' "$agentgateway_scrape" >"$agentgateway_podmonitor_json"

jq -e '
  (length == 1) and
  (.[0].metadata.namespace == "monitoring") and
  (.[0].metadata.labels.release == "kube-prometheus-stack") and
  (.[0].spec.namespaceSelector.matchNames == ["agentgateway"]) and
  (.[0].spec.selector.matchLabels.app == "agentgateway") and
  ((.[0].spec.podMetricsEndpoints | length) == 1) and
  (.[0].spec.podMetricsEndpoints[0].port == "stats") and
  (.[0].spec.podMetricsEndpoints[0].scheme == "http") and
  (.[0].spec.podMetricsEndpoints[0].interval == "60s")
' "$agentgateway_podmonitor_json" >/dev/null || {
  echo "the PodMonitor of the gateway must scrape the port stats of the namespace agentgateway every 60 s" >&2
  exit 1
}

if found -i -E 'nodes-aix|nodes-darwin|loki-dashboards|bloom-build|bloom-gateway|defaultDashboardsEnabled: true' \
  k8s/infrastructure/monitoring/prometheus-stack/grafana-catalog.yaml; then
  echo "disabled upstream catalogue leaked into curated catalogue" >&2
  exit 1
fi

# The catalogue page counts the dashboards in words: keep it in step with the
# total (ten: nine operational, the tenth the advanced diagnostic view).
catalog_doc="docs/operations/grafana-catalog.md"
for phrase in 'catalogue now holds eleven:' \
  'The first ten are the operational target. The eleventh is intentionally an'; do
  if grep -qF "$phrase" "$catalog_doc"; then
    continue
  fi
  echo "$catalog_doc must count eleven dashboards (ten operational, the eleventh advanced): missing '$phrase'" >&2
  exit 1
done

echo "grafana dashboard contract: PASS ($total dashboards, stable UIDs, required folders and metadata)"
