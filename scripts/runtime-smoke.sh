#!/usr/bin/env bash
set -euo pipefail

for cmd in jq curl dig python3; do command -v "$cmd" >/dev/null || { echo "ERROR: $cmd required" >&2; exit 2; }; done
source "$(dirname "$0")/lib/output-mode.sh"
mode="$(resolve_output_mode "${OUTPUT:-}")"
# shellcheck source=lib/kube-read.sh
source "$(dirname "$0")/lib/kube-read.sh"

# openclaw_instances : lu après kro_session_begin (une préflight pour toutes les lectures,
# PLT-693 : kro_each_ns lit un namespace à la fois).
openclaw_instances='{"items":[]}'

# Verify an explicitly annotated StatefulSet is fully reconciled to zero.
# Missing API/RBAC access, stale generations, or active replicas fail closed.
route_disabled_by_zero_scaled_statefulset() {
  local route="$1" ns name statefulset
  ns="$(jq -r '.metadata.namespace' <<<"$route")"
  name="$(jq -r '.metadata.annotations["qa.smadja.dev/disabled-statefulset"] // empty' <<<"$route")"
  [[ -n "$name" && "$name" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || return 1
  statefulset="$(kro get statefulset "$name" -n "$ns" -o json 2>/dev/null)" || return 1
  jq -e '.spec.replicas == 0 and (.status.replicas // 0) == 0 and
    (.status.readyReplicas // 0) == 0 and
    (.status.observedGeneration // 0) >= (.metadata.generation // 1)' <<<"$statefulset" >/dev/null
}

route_disabled_by_design() {
  local route="$1"
  jq -e --argjson instances "$openclaw_instances" '
    any(
      (.metadata.ownerReferences[]?
        | select(.apiVersion == "openclaw.rocks/v1alpha1" and .kind == "OpenClawInstance")
        | .uid);
      . as $owner_uid |
      any($instances.items[]?;
        .metadata.uid == $owner_uid and
        ((.spec.suspended // false) == true or .status.phase == "Suspended")
      )
    )
  ' <<<"$route" >/dev/null
}

DNS_SERVER="${DNS_SERVER:-10.0.20.1}"
INTERNAL_VIP="${INTERNAL_VIP:-10.0.20.192}"
keep_artifacts=no
if [[ -n "${ARTIFACT_DIR:-}" ]]; then
  artifact_dir="$ARTIFACT_DIR"
  keep_artifacts=yes
else
  artifact_dir="$(mktemp -d "${TMPDIR:-/tmp}/kube-ops-runtime-smoke.XXXXXX")"
fi
# Private dir for the read session (never the artifact dir, which may be kept).
session_parent="$(mktemp -d "${TMPDIR:-/tmp}/kube-ops-runtime-smoke-session.XXXXXX")"
if [[ "$keep_artifacts" == no ]]; then
  trap 'rm -rf "$artifact_dir" "$session_parent"' EXIT
else
  trap 'rm -rf "$session_parent"' EXIT
fi
kro_session_begin "$session_parent" # one preflight for all reads
# OpenClaw's controller owns the generated HTTPRoute and publishes the
# disablement state on the owning OpenClawInstance.  Keep this lookup generic:
# a missing CR or missing owner relationship is indeterminate and must not
# suppress a real smoke failure.
if ! openclaw_instances="$(kro_each_ns openclawinstances.openclaw.rocks 2>/dev/null)" ||
  ! jq -e '.items | type == "array"' >/dev/null <<<"$openclaw_instances"; then
  openclaw_instances='{"items":[]}'
fi
mkdir -p "$artifact_dir"
ARTIFACT_DIR="$artifact_dir"
report="$ARTIFACT_DIR/results.jsonl"
: >"$report"
emit_row() {
  if [[ "$mode" == full ]]; then tee -a "$report"; else cat >>"$report"; fi
}

routes="$(kro get httproutes.gateway.networking.k8s.io -A -o json)"
keda_interceptor_routes='{"items":[]}'
if ! keda_interceptor_routes="$(kro_each_ns interceptorroutes 2>/dev/null)" ||
  ! jq -e '.items | type == "array"' >/dev/null <<<"$keda_interceptor_routes"; then
  keda_interceptor_routes='{"items":[]}'
fi
failures=0
tested=0
skipped_disabled_by_design=0
keda_wake_retries="${KEDA_WAKE_RETRIES:-2}"
keda_wake_retry_delay_seconds="${KEDA_WAKE_RETRY_DELAY_SECONDS:-2}"

keda_managed_host() {
  local host="$1"
  jq -e --arg host "$host" '
    any(.items[]?; any(.spec.rules[]?.hosts[]?; . == $host))
  ' <<<"$keda_interceptor_routes" >/dev/null
}

probe_http() {
  local host="$1" path="$2" dns_source="${3:-gateway}" attempts=0 max_attempts=1 code
  if keda_managed_host "$host"; then
    max_attempts=$((keda_wake_retries + 1))
  fi

  while (( attempts < max_attempts )); do
    attempts=$((attempts + 1))
    code=''
    if [[ "$dns_source" == annotation-only ]]; then
      if ! code="$(curl --silent --show-error --output /dev/null --max-time 15 \
        --write-out '%{http_code}' "https://${host}${path}" 2>/dev/null)"; then
        code=000
      fi
    elif ! code="$(curl --silent --show-error --output /dev/null --max-time 15 \
      --resolve "${host}:443:${INTERNAL_VIP}" \
      --write-out '%{http_code}' "https://${host}${path}" 2>/dev/null)"; then
      code=000
    fi
    [[ "$code" =~ ^0+$ ]] && code=000
    if [[ "$code" != 000 || "$attempts" -ge "$max_attempts" ]]; then
      printf '%s\t%s\n' "$code" "$attempts"
      return 0
    fi
    sleep "$keda_wake_retry_delay_seconds"
  done
}

while IFS= read -r route; do
  ns="$(jq -r '.metadata.namespace' <<<"$route")"
  name="$(jq -r '.metadata.name' <<<"$route")"
  probe="$(jq -r '.metadata.annotations["qa.smadja.dev/probe"] // "true"' <<<"$route")"
  [[ "$probe" == "false" ]] && continue

  internal="$(jq -r 'any(.spec.parentRefs[]?; .name=="internal")' <<<"$route")"
  [[ "$internal" == "true" ]] || continue

  accepted="$(jq -r 'any(.status.parents[]?; .parentRef.name=="internal" and any(.conditions[]?; .type=="Accepted" and .status=="True"))' <<<"$route")"
  refs="$(jq -r 'all(.status.parents[]? | select(.parentRef.name=="internal"); any(.conditions[]?; .type=="ResolvedRefs" and .status=="True"))' <<<"$route")"
  path="$(jq -r '.metadata.annotations["qa.smadja.dev/path"] // "/"' <<<"$route")"
  expected="$(jq -r '.metadata.annotations["qa.smadja.dev/expected-status"] // "200,204,301,302,303,307,308,401,403"' <<<"$route")"
  dns_source="$(jq -r '.metadata.annotations["external-dns.kubernetes.io/gateway-hostname-source"] // "gateway"' <<<"$route")"

  endpoint_count=0
  route_is_disabled_by_design=false
  disabled_reason=""
  if route_disabled_by_design "$route"; then
    route_is_disabled_by_design=true
    disabled_reason="openclaw-suspended"
    skipped_disabled_by_design=$((skipped_disabled_by_design + 1))
  elif route_disabled_by_zero_scaled_statefulset "$route"; then
    route_is_disabled_by_design=true
    disabled_reason="statefulset-zero-replicas"
    skipped_disabled_by_design=$((skipped_disabled_by_design + 1))
  else
    backend_refs="$(jq '[.spec.rules[]?.backendRefs[]? | select((.kind // "Service")=="Service")] | length' <<<"$route")"
    while IFS= read -r backend; do
      [[ -z "$backend" ]] && continue
      svc="$(jq -r '.name' <<<"$backend")"
      bns="$(jq -r --arg ns "$ns" '.namespace // $ns' <<<"$backend")"
      count="$(kro get endpointslices.discovery.k8s.io -n "$bns" -l "kubernetes.io/service-name=$svc" -o json 2>/dev/null | jq '[.items[].endpoints[]? | select(.conditions.ready != false)] | length' || echo 0)"
      endpoint_count=$((endpoint_count + count))
    done < <(jq -c '.spec.rules[]?.backendRefs[]? | select((.kind // "Service")=="Service")' <<<"$route")
  fi

  while IFS= read -r host; do
    [[ -z "$host" ]] && continue
    if [[ "$route_is_disabled_by_design" == true ]]; then
      jq -nc \
        --arg namespace "$ns" --arg route "$name" --arg host "$host" \
        --arg accepted "$accepted" --arg resolvedRefs "$refs" \
        --arg result SKIPPED_DISABLED_BY_DESIGN --arg reason "$disabled_reason" \
        --argjson readyEndpoints "$endpoint_count" \
        '{namespace:$namespace,route:$route,host:$host,accepted:($accepted=="true"),resolvedRefs:($resolvedRefs=="true"),readyEndpoints:$readyEndpoints,result:$result,routePass:"NOT_EXECUTED",workloadPass:"NOT_MEASURED",functionalPass:"NOT_EXECUTED",reasons:$reason,disabledByDesign:true}' \
        | emit_row
      continue
    fi
    tested=$((tested + 1))
    dns_answers="$(dig @"$DNS_SERVER" +short A "$host" | paste -sd, -)"
    dns_ok=false
    probe_dns_source="gateway"
    if [[ "$dns_source" == annotation-only ]]; then
      if [[ "$dns_answers" == "$INTERNAL_VIP" ]]; then
        dns_ok=true
      elif [[ -n "$dns_answers" ]] && python3 -c '
import ipaddress
import sys

try:
    addresses = [ipaddress.ip_address(value) for value in sys.argv[1].split(",")]
except ValueError:
    raise SystemExit(1)
raise SystemExit(0 if addresses and all(address.is_global for address in addresses) else 1)
' "$dns_answers"; then
        dns_ok=true
        probe_dns_source=annotation-only
      fi
    elif tr ',' '\n' <<<"$dns_answers" | grep -qx "$INTERNAL_VIP"; then
      dns_ok=true
    fi

    probe_result="$(probe_http "$host" "$path" "$probe_dns_source")"
    code="${probe_result%%$'\t'*}"
    http_attempts="${probe_result#*$'\t'}"
    keda_managed=false
    if keda_managed_host "$host"; then keda_managed=true; fi
    http_ok=false
    if tr ',' '\n' <<<"$expected" | grep -qx "$code"; then http_ok=true; fi

    backend_ok=true
    if (( backend_refs > 0 && endpoint_count == 0 )); then backend_ok=false; fi

    result=PASS
    reasons=()
    [[ "$accepted" == "true" ]] || { result=FAIL; reasons+=("route-not-accepted"); }
    [[ "$refs" == "true" ]] || { result=FAIL; reasons+=("unresolved-backend-ref"); }
    [[ "$dns_ok" == "true" ]] || { result=FAIL; reasons+=("private-dns"); }
    [[ "$backend_ok" == "true" ]] || { result=FAIL; reasons+=("no-ready-endpoint"); }
    [[ "$http_ok" == "true" ]] || { result=FAIL; reasons+=("http-$code"); }

    [[ "$result" == PASS ]] || failures=$((failures + 1))
    reason_csv="$(IFS=,; echo "${reasons[*]:-}")"
    route_pass=false
    [[ "$result" == PASS ]] && route_pass=true
    jq -nc       --arg namespace "$ns" --arg route "$name" --arg host "$host" --arg dnsSource "$dns_source"       --arg accepted "$accepted" --arg resolvedRefs "$refs"       --arg dns "$dns_answers" --arg code "$code" --arg result "$result"       --arg reasons "$reason_csv" --argjson routePass "$route_pass" --argjson readyEndpoints "$endpoint_count"       --argjson httpAttempts "$http_attempts" --argjson kedaManaged "$keda_managed"       '{namespace:$namespace,route:$route,host:$host,dnsSource:$dnsSource,accepted:($accepted=="true"),resolvedRefs:($resolvedRefs=="true"),dns:$dns,httpStatus:$code,httpAttempts:$httpAttempts,kedaManaged:$kedaManaged,readyEndpoints:$readyEndpoints,result:$result,routePass:$routePass,workloadPass:"NOT_MEASURED",functionalPass:"NOT_EXECUTED",reasons:($reasons|if length > 0 then . else null end),disabledByDesign:false}'       | emit_row
  done < <(jq -r '.spec.hostnames[]?' <<<"$route")
done < <(jq -c '.items[]' <<<"$routes")

if [[ "$mode" != full ]]; then
  evidence="$(evidence_file smoke)"
  cp "$report" "$evidence"
  if [[ "$mode" == errors ]]; then
    jq -r 'select(.result == "FAIL") | "FAIL \(.namespace)/\(.route) \(.host) \(.reasons)"' "$report"
  fi
  last_error="$(jq -r 'select(.result == "FAIL") | "\(.host) \(.reasons)"' "$report" | tail -1)"
  echo "TESTED=$tested"
  echo "FAILURES=$failures"
  echo "SKIPPED=$skipped_disabled_by_design"
  echo "LAST_ERROR=${last_error:-none}"
  if (( failures == 0 )); then echo "VERIFY=PASS"; else echo "VERIFY=FAIL"; fi
  echo "EVIDENCE=$evidence"
  (( failures == 0 ))
  exit $?
fi
echo "RUNTIME_SMOKE_TESTED=$tested"
echo "RUNTIME_SMOKE_FAILURES=$failures"
echo "RUNTIME_SMOKE_SKIPPED_DISABLED_BY_DESIGN=$skipped_disabled_by_design"
echo "RUNTIME_SMOKE_ARTIFACT=$report"
echo "RUNTIME_SMOKE_ARTIFACT_PERSISTED=$keep_artifacts"
(( failures == 0 ))
