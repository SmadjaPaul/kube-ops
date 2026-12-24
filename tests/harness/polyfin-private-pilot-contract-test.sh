#!/usr/bin/env bash
# Static gate for the admitted Polyfin family pilot. Perimeter: public on
# tv.smadja.dev through the Cloudflare Tunnel with application auth only
# (owner decision 2026-12-06, perimeter.mode public-tunnel-app-auth).
# PLT-939: media.smadja.dev is retired, tv.smadja.dev is the only name.
# Every other exposure fails closed.
set -euo pipefail
root=k8s/applications/media/polyfin
global=k8s/infrastructure/network/policies/applications/media/media/allow-media-access.yaml
tmpfindings="$(mktemp /tmp/polyfin-contract-findings.XXXXXX)"
trap 'rm -f "$tmpfindings"' EXIT

grep -Eq '^[[:space:]]*-[[:space:]]+polyfin[[:space:]]*$' k8s/applications/media/kustomization.yaml || {
  echo 'POLYFIN_STATIC=FAIL Polyfin is not activated in the reviewed pilot branch' >&2
  exit 1
}

eq() {
  # Read the complete yq stream before selecting its first value. Piping to
  # head under pipefail can terminate yq with SIGPIPE (exit 141) on CI when
  # the expression emits more than one document.
  values="$(yq -r "$1" "$2")"
  got="${values%%$'\n'*}"
  [[ "$got" == "$3" ]] || { echo "POLYFIN_STATIC=FAIL $2 $1 got=$got want=$3" >&2; exit 1; }
}
jq -e '.perimeter.mode == "public-tunnel-app-auth" and .perimeter.hostname == "tv.smadja.dev" and .perimeter.routeStatus == "public-tunnel" and .perimeter.cloudflareAccess == false' \
  .github/polyfin/private-pilot-admission.json >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL admission perimeter is not the declared public-tunnel-app-auth on tv.smadja.dev' >&2; exit 1
}
eq '.spec.template.spec.automountServiceAccountToken' "$root/deployment.yaml" false
# The existing Cilium egress permits only 10.0.20.192:443 for AIOStreams.
# Bind this hostname inside Polyfin alone; do not use public Cloudflare AAAA.
eq '.spec.template.spec.hostAliases | length' "$root/deployment.yaml" 1
eq '.spec.template.spec.hostAliases[0].ip' "$root/deployment.yaml" 10.0.20.192
eq '.spec.template.spec.hostAliases[0].hostnames | length' "$root/deployment.yaml" 1
eq '.spec.template.spec.hostAliases[0].hostnames[0]' "$root/deployment.yaml" aiostreams.smadja.dev
eq '.spec.template.spec.containers[0].readinessProbe.httpGet.path' "$root/deployment.yaml" /readyz
eq '.spec.template.spec.containers[0].livenessProbe.httpGet.path' "$root/deployment.yaml" /healthz
eq '.spec.template.spec.containers[0].resources.requests.memory' "$root/deployment.yaml" 512Mi
eq '.spec.template.spec.containers[0].resources.limits.memory' "$root/deployment.yaml" 2Gi
eq '.spec.endpointSelector.matchLabels."app.kubernetes.io/name"' "$root/networkpolicy.yaml" polyfin
eq '.spec.egress | length' "$root/networkpolicy.yaml" 4
# Presence, not count nor position: another workload may add its own exclusion.
eq '.spec.endpointSelector.matchExpressions | length' "$global" 1
eq '.spec.endpointSelector.matchExpressions[0].key' "$global" app.kubernetes.io/name
eq '.spec.endpointSelector.matchExpressions[0].operator' "$global" NotIn
excluded() { # <policy file> <name>: exact list item
  local values
  values="$(yq -r '.spec.endpointSelector.matchExpressions[0].values[]' "$1")"
  grep -Fxq -- "$2" <<<"$values"
}
for name in polyfin qbittorrent-mam; do
  excluded "$global" "$name" || { echo "POLYFIN_STATIC=FAIL $global does not exclude $name" >&2; exit 1; }
done
# Negative case: the same policy without this exclusion must be refused.
sed '/^[[:space:]]*-[[:space:]]*polyfin[[:space:]]*$/d' "$global" >"$tmpfindings"
if excluded "$tmpfindings" polyfin; then
  echo 'POLYFIN_STATIC=FAIL missing polyfin exclusion is not detected' >&2
  exit 1
fi
eq '.spec.data[0].remoteRef.key' "$root/external-secret.yaml" APP_POLYFIN_SECRET_KEY
eq '.spec.bootstrap.initdb.database' "$root/cluster.yaml" polyfin
eq '.spec.storage.storageClass' "$root/cluster.yaml" longhorn-fast
eq '.spec.plugins | length' "$root/cluster.yaml" 1
eq '.spec.plugins[0].name' "$root/cluster.yaml" barman-cloud.cloudnative-pg.io
eq '.spec.plugins[0].isWALArchiver' "$root/cluster.yaml" true
# PLT-227: WAL archive on Cloudflare R2 (the former Hetzner store is removed).
eq '.spec.plugins[0].parameters.barmanObjectName' "$root/cluster.yaml" polyfin-r2-store
eq '.spec.egress[1].toEndpoints[0].matchLabels."cnpg.io/cluster"' "$root/networkpolicy.yaml" polyfin-db
eq '.spec.egress[2].toCIDRSet[0].cidr' "$root/networkpolicy.yaml" 10.0.20.192/32
eq '.spec.egress[2].toPorts[0].ports[0].port' "$root/networkpolicy.yaml" 443
yq -r '.spec.egress[].toFQDNs[]?.matchName' "$root/networkpolicy.yaml" | grep -Fx raw.githubusercontent.com >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL anime mapping dependency is not explicitly allowlisted' >&2; exit 1
}
yq -r 'select(.metadata.name == "polyfin-db-access") | .spec.endpointSelector.matchLabels."cnpg.io/cluster"' "$root/networkpolicy.yaml" | grep -Fx polyfin-db >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL CNPG ingress policy target mismatch' >&2; exit 1
}
yq -r 'select(.metadata.name == "polyfin-db-access") | .spec.ingress[0].fromEndpoints[0].matchLabels."app.kubernetes.io/name"' "$root/networkpolicy.yaml" | grep -Fx polyfin >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL CNPG ingress source mismatch' >&2; exit 1
}
yq -r 'select(.metadata.name == "polyfin-db-access") | .spec.ingress[0].toPorts[0].ports[0].port' "$root/networkpolicy.yaml" | grep -Fx 5432 >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL CNPG ingress port mismatch' >&2; exit 1
}
yq -r 'select(.metadata.name == "polyfin-db-access") | .spec.ingress[1].fromEndpoints[0].matchLabels."app.kubernetes.io/name"' "$root/networkpolicy.yaml" | grep -Fx cloudnative-pg >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL CNPG operator source mismatch' >&2; exit 1
}
yq -r 'select(.metadata.name == "polyfin-db-access") | .spec.ingress[1].toPorts[0].ports[0].port' "$root/networkpolicy.yaml" | grep -Fx 8000 >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL CNPG status port mismatch' >&2; exit 1
}
eq '.spec.template.spec.containers[0].image' "$root/deployment.yaml" 'ghcr.io/moodiness/polyfin:0.117.2@sha256:7747f5f7695b83162bc1396128f5735d861615f2ddb9fc8aa8beb605efde236b'
[[ "$(jq -r '.image.repository + ":" + .image.tag + "@" + .image.digest' .github/polyfin/private-pilot-admission.json)" == "ghcr.io/moodiness/polyfin:0.117.2@sha256:7747f5f7695b83162bc1396128f5735d861615f2ddb9fc8aa8beb605efde236b" ]] || {
  echo 'POLYFIN_STATIC=FAIL admission digest mismatch' >&2; exit 1
}
# No expiry since the owner decision of 2026-12-14 (D-2026-12-14-03). The scan
# and its refusals stay; a date coming back must change this test too.
jq -e '.approval.expiresAt == null and .admission.expiresAt == null
  and .perimeter.publicDecision.expiry == "none"
  and .perimeter.publicDecision.decidedBy == "owner"
  and .perimeter.publicDecision.decidedAt == "2026-12-14"' .github/polyfin/private-pilot-admission.json >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL public exception is not the undated owner decision of 2026-12-14' >&2; exit 1
}
[[ "$(jq '[.acceptedFindings[]] | length' .github/polyfin/private-pilot-admission.json)" == '20' ]] || {
  echo 'POLYFIN_STATIC=FAIL expected 20 tracked official-image findings' >&2; exit 1
}
[[ "$(jq '[.acceptedFindings[] | select(.id == "CVE-2026-6653")] | length' .github/polyfin/private-pilot-admission.json)" == '1' ]] || {
  echo 'POLYFIN_STATIC=FAIL CRITICAL CVE-2026-6653 must remain separate' >&2; exit 1
}
rendered_manifest="${POLYFIN_RENDERED_MANIFEST:-}"
if [[ -z "$rendered_manifest" ]]; then
  rendered_manifest="$(mktemp /tmp/polyfin-rendered.XXXXXX)"
  trap 'rm -f "$tmpfindings" "$rendered_manifest"' EXIT
  kustomize build "$root" > "$rendered_manifest"
fi
# Exact allowlist of rendered HTTPRoutes
# (name|hosts|namespace/parent[#sectionName]|[namespace/]backend:port),
# pinned here AND in the admission JSON; both must agree with the render.
want_routes=$'aiostreams-family|tv.smadja.dev|gateway/external,gateway/internal|polyfin:80'
policy_routes="$(jq -r '.perimeter.allowedRoutes[]' .github/polyfin/private-pilot-admission.json | LC_ALL=C sort)"
[[ "$policy_routes" == "$want_routes" ]] || {
  echo "POLYFIN_STATIC=FAIL admission allowedRoutes drifted: ${policy_routes//$'\n'/;}" >&2; exit 1
}
# Capture yq first so a parse error fails the gate instead of reading as "none".
routes_raw="$(yq -r 'select(.kind == "HTTPRoute") | .metadata.name + "|" + ((.spec.hostnames // []) | join(",")) + "|" + ([(.spec.parentRefs // [])[] | (.namespace // "") + "/" + .name + (if .sectionName then "#" + .sectionName else "" end)] | sort | join(",")) + "|" + ([(.spec.rules // [])[].backendRefs[]? | (if .namespace then .namespace + "/" else "" end) + .name + ":" + (.port | tostring)] | sort | unique | join(","))' "$rendered_manifest")"
routes="$(grep -v '^---$' <<< "$routes_raw" | LC_ALL=C sort || true)"
if [[ "$routes" != "$want_routes" ]]; then
  echo "POLYFIN_STATIC=FAIL unexpected rendered HTTPRoutes (name|hosts|parents|backends): ${routes//$'\n'/;}" >&2
  exit 1
fi
# PLT-939: the retired media.smadja.dev name must not come back, neither in a
# rendered route nor in the admission policy that pins them.
if grep -Fq 'media.smadja.dev' "$rendered_manifest"; then
  echo 'POLYFIN_STATIC=FAIL retired media.smadja.dev is back in the rendered manifest' >&2; exit 1
fi
if grep -Fq 'media.smadja.dev' .github/polyfin/private-pilot-admission.json; then
  echo 'POLYFIN_STATIC=FAIL retired media.smadja.dev is back in the admission policy' >&2; exit 1
fi
mirror_raw="$(yq -r 'select(.kind == "HTTPRoute") | select(([(.spec.rules // [])[] | (.filters // [])[]] + [(.spec.rules // [])[] | (.backendRefs // [])[] | (.filters // [])[]]) | map(select(.type == "RequestMirror")) | length > 0) | .metadata.name' "$rendered_manifest")"
mirrors="$(grep -v -e '^---$' -e '^$' <<< "$mirror_raw" || true)"
if [[ -n "$mirrors" ]]; then
  echo "POLYFIN_STATIC=FAIL RequestMirror filter on rendered HTTPRoute: ${mirrors//$'\n'/,}" >&2
  exit 1
fi
other_raw="$(yq -r 'select(.kind == "GRPCRoute" or .kind == "TCPRoute" or .kind == "TLSRoute" or .kind == "UDPRoute" or .kind == "Ingress" or .kind == "Gateway" or (.kind == "Service" and ((.spec.type // "ClusterIP") != "ClusterIP" or .spec.externalIPs != null))) | .kind + "/" + .metadata.name' "$rendered_manifest")"
other_exposure="$(grep -v -e '^---$' -e '^$' <<< "$other_raw" || true)"
if [[ -n "$other_exposure" ]]; then
  echo "POLYFIN_STATIC=FAIL forbidden exposure rendered: ${other_exposure//$'\n'/,}" >&2
  exit 1
fi
if grep -Eq '^[[:space:]]*toEntities:|^[[:space:]]*matchPattern:|^[[:space:]]*toCIDR:|0\.0\.0\.0/0|^[[:space:]]*-[[:space:]]+world' "$root/networkpolicy.yaml"; then
  echo 'POLYFIN_STATIC=FAIL Polyfin network policy must not carry world/CIDR/entity egress' >&2
  exit 1
fi
jq -r '.acceptedFindings[] | "target\t" + .id + "\tpkg\t1\t" + (if .disposition == "fixed-required" then "1.0" else "UNFIXED" end) + "\tHIGH\t" + (if .disposition == "fixed-required" then "fixed" else "affected" end)' .github/polyfin/private-pilot-admission.json > "$tmpfindings"
bash scripts/polyfin-admission-check.sh \
  --image 'ghcr.io/moodiness/polyfin:0.117.2@sha256:7747f5f7695b83162bc1396128f5735d861615f2ddb9fc8aa8beb605efde236b' \
  --findings "$tmpfindings" \
  --policy .github/polyfin/private-pilot-admission.json >/dev/null
bash scripts/polyfin-admission-check.sh --self-test >/dev/null || {
  echo 'POLYFIN_STATIC=FAIL admission self-test (refusal cases)' >&2; exit 1
}
echo 'POLYFIN_STATIC=PASS; PUBLIC_TUNNEL_PILOT=ADMITTED_NO_EXPIRY_OWNER_2026-12-14; SCAN=ON_CHANGE_ONLY; RUNTIME=PENDING'
