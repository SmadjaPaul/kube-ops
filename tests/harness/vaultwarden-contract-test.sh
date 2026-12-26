#!/usr/bin/env bash
# PRD-231 : ce que le coffre ne doit jamais perdre par une simple edition. Chaque mutation doit etre refusee.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

kustomize build "$root/k8s/applications/tools/vaultwarden" | yq eval-all -o=json '[.]' >"$tmp/good.json"
cat >"$tmp/rules.jq" <<'JQ'
[.[] | select(.kind == "Deployment")] as $d | [$d[].spec.template.spec.containers[]] as $k
# `env` prime sur `envFrom` : meme ordre ici.
| ([.[] | select(.kind == "ConfigMap") | .data] + [$k[].env[]? | {(.name): (.value // "secret")}] | add) as $c | ($c | keys) as $names
| [ (if $c.SIGNUPS_ALLOWED == "false" and $c.INVITATIONS_ALLOWED == "false" and (($c.SIGNUPS_DOMAINS_WHITELIST // "") == "") then empty else "signup" end),
    (if $c.SSO_SIGNUPS_MATCH_EMAIL == "false" and $c.SSO_ALLOW_UNKNOWN_EMAIL_VERIFICATION == "false" then empty else "email-match" end),
    (if $c.SSO_ENABLED == "true" and all($c["SSO_ONLY", "SSO_TRUSTED_DEVICE_ENCRYPTION"]; IN(null, "false")) then empty else "master-password" end),
    (if any($names[]; test("^(DISABLE_)?ADMIN_")) then "admin" else empty end),
    (if ($c.SENDS_ALLOWED == "false" and $c.USER_ATTACHMENT_LIMIT == "0" and $c.ORG_ATTACHMENT_LIMIT == "0") then empty else "files" end),
    # En-tete de Cloudflare, cru depuis le seul sous-reseau des pods d'OKE (`pod_subnet_cidr`, homelab-infra).
    (if $c.IP_HEADER == "CF-Connecting-IP" and $c.IP_HEADER_TRUSTED_PROXIES == "10.0.3.0/24" then empty else "proxy" end),
    (if ($d | length) == 1 and ($d[0].spec.replicas | IN(0, 1)) and $d[0].spec.strategy.type == "Recreate" then empty else "single" end),
    (if all($k[]; (.image | test("@sha256:[0-9a-f]{64}$")) and .readinessProbe.httpGet.path == "/alive") then empty else "image-or-health" end),
    (if any(.[]; .kind == "Certificate" and .spec.privateKey.rotationPolicy == "Never") then empty else "signing-key" end),
    (if any(.[]; .kind | IN("HTTPRoute", "Ingress", "Gateway")) then "route" else empty end),
    # Entree du coffre : cloudflared seul, port 8080. Toute politique qui ne vise pas la base seule compte.
    ([.[] | select(.kind | test("NetworkPolicy$")) | (.spec, .specs[]?) | values
      | select((.endpointSelector.matchLabels["cnpg.io/cluster"] // "") != "vaultwarden-db") | .ingress[]? | select(. != {})] as $in
     | if $in == [{fromEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "cloudflared", "app.kubernetes.io/name": "cloudflared"}}],
                   toPorts: [{ports: [{port: "8080", protocol: "TCP"}]}]}] then empty else "entry" end) ] | join(" ")
JQ
got="$(jq -r -f "$tmp/rules.jq" "$tmp/good.json")"
[[ -z $got ]] || fail "contract broken: $got"
conf='(.[] | select(.kind == "ConfigMap") | .data)' pod='(.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0])'
tunnel='(.[] | select(.metadata.name == "vaultwarden-tunnel") | .spec.ingress[0])'
while IFS='~' read -r want mutation; do
  got="$(jq "$mutation" "$tmp/good.json" | jq -r -f "$tmp/rules.jq")"
  [[ $got == "$want" ]] || fail "mutation '$mutation': expected '$want', got '$got'"
done <<EOT
signup~$conf.SIGNUPS_ALLOWED = "true"
signup~$conf.SIGNUPS_DOMAINS_WHITELIST = "example.org"
email-match~del($conf.SSO_SIGNUPS_MATCH_EMAIL)
master-password~$conf.SSO_TRUSTED_DEVICE_ENCRYPTION = "true"
master-password~$pod.env += [{"name": "SSO_TRUSTED_DEVICE_ENCRYPTION", "value": "true"}]
master-password~$conf.SSO_ONLY = "true"
master-password~$conf.SSO_ENABLED = "false"
admin~$pod.env += [{"name": "ADMIN_TOKEN", "value": "x"}]
admin~$conf.DISABLE_ADMIN_TOKEN = "true"
files~del($conf.USER_ATTACHMENT_LIMIT)
proxy~$conf.IP_HEADER_TRUSTED_PROXIES = "all"
proxy~$conf.IP_HEADER_TRUSTED_PROXIES = "10.248.0.0/16"
proxy~del($conf.IP_HEADER_TRUSTED_PROXIES)
proxy~$conf.IP_HEADER = "X-Forwarded-For"
proxy~$pod.env += [{"name": "IP_HEADER", "value": "X-Real-IP"}]
single~(.[] | select(.kind == "Deployment")).spec.replicas = 2
image-or-health~$pod.image = "ghcr.io/dani-garcia/vaultwarden:latest"
image-or-health~$pod.readinessProbe.httpGet.path = "/"
signing-key~del(.[] | select(.kind == "Certificate"))
route~. += [{"kind": "HTTPRoute"}]
entry~del(.[] | select(.metadata.name == "vaultwarden-tunnel"))
entry~del($tunnel.fromEndpoints[0].matchLabels["app.kubernetes.io/name"])
entry~del($tunnel.toPorts)
entry~$tunnel.fromEndpoints += [{}]
entry~(.[] | select(.metadata.name == "default-deny") | .spec.ingress) = [{"fromEntities": ["world"]}]
entry~. += [{"kind": "NetworkPolicy", "spec": {"podSelector": {}, "ingress": [{"from": []}]}}]
EOT
echo "VAULTWARDEN_CONTRACT=PASS"
