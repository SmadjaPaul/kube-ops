#!/usr/bin/env bash
# PLT-654 : contrat du scale-to-zero KEDA de gpt-researcher et gptr-nextjs (statique, aucun cluster).
#
# research.smadja.dev sert deux Charges : l'API (backend FastAPI `gpt-researcher`, Service
# `gpt-researcher-backend` :8000) et son frontal Caddy (`ws-rewriter` :8000) qui reecrit /api/ws
# et /api/outputs ; le frontend Next.js (`gptr-nextjs` :3000). Les deux workloads dorment a
# zero et se reveillent sur la premiere requete : le trafic passe par le proxy KEDA (namespace
# keda), qui route selon le chemin et previent le scaler.
#
# Le contrat verifie : deux InterceptorRoute (`gpt-researcher` pour les chemins de l'API, cible
# ws-rewriter ; `gptr-nextjs` pour le frontend) et la route websocket /ws via celui de l'API ;
# deux ScaledObject `external-push` (min 0, max 1, cooldown 300 s, cible = le Deployment) dont
# le backend, qui monte des PVC, porte en plus le declencheur `cron` de la fenetre de sauvegarde
# (Velero 02:00, Longhorn 03:17) ; la HTTPRoute vers le proxy KEDA sur toutes ses regles ; les
# Deployments sans `replicas` fige (KEDA reste le proprietaire) ; le ReferenceGrant dans le
# namespace keda ; les CiliumNetworkPolicy admettant le proxy keda sur 8000 et 3000 ; le relais
# Caddy qui attend le reveil du backend (qui dort lui aussi).
#
# Lecture seule : aucun appel reseau, aucun acces cluster, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

app=k8s/applications/ai/gpt-researcher
keda=k8s/infrastructure/controllers/keda
bash_list=scripts/check-bash-tests.list
proxy=keda-add-ons-http-interceptor-proxy
scaler=keda-add-ons-http-external-scaler.keda:9090
host=research.smadja.dev

fail() {
  echo "GPT_RESEARCHER_KEDA_SCALE_TO_ZERO=FAIL $*" >&2
  exit 1
}

command -v yq >/dev/null || fail "reason=yq_required"
command -v jq >/dev/null || fail "reason=jq_required"
command -v kustomize >/dev/null || fail "reason=kustomize_required"

# Le test doit tourner dans la porte locale canonique et dans la CI de la PR.
grep -qx 'tests/harness/gpt-researcher-keda-scale-to-zero-contract-test.sh' "$bash_list" ||
  fail "reason=not_listed file=$bash_list"
grep -qx 'tests/harness/gpt-researcher-keda-scale-to-zero-contract-test.sh' \
  scripts/check-bash-tests-ci.list ||
  fail "reason=not_in_ci_list file=scripts/check-bash-tests-ci.list"

# sel <kind> <nom> <expression> <fichier> : la valeur d'un objet nomme.
sel() {
  yq eval-all --no-doc "select(.kind == \"$1\" and .metadata.name == \"$2\") | $3" "$4"
}

expect() { # <raison> <valeur> <attendu>
  [[ "$2" == "$3" ]] || fail "reason=$1 value=$2 expected=$3"
}

# ------------------------------------------------------------------ 1. InterceptorRoute + ScaledObject
[[ -f $app/interceptorroute.yaml ]] || fail "reason=missing_interceptorroute path=$app/interceptorroute.yaml"
grep -Eq '^[[:space:]]*-[[:space:]]*interceptorroute\.yaml[[:space:]]*$' "$app/kustomization.yaml" ||
  fail "reason=interceptorroute_not_rendered file=$app/kustomization.yaml"

ir=$app/interceptorroute.yaml

expect ir_api_service "$(sel InterceptorRoute gpt-researcher '.spec.target.service' $ir)" "ws-rewriter"
expect ir_api_port "$(sel InterceptorRoute gpt-researcher '.spec.target.port' $ir)" "8000"
expect ir_api_host "$(sel InterceptorRoute gpt-researcher '.spec.rules[0].hosts[0]' $ir)" "$host"
expect ir_api_readiness "$(sel InterceptorRoute gpt-researcher '.spec.timeouts.readiness' $ir)" "120s"
expect ir_api_pending "$(sel InterceptorRoute gpt-researcher '.spec.coldStart.maxPendingRequests' $ir)" "100"
# Les chemins de l'API : le websocket /ws passe par l'intercepteur de l'API, pas par celui
# du frontend.
expect ir_api_paths \
  "$(sel InterceptorRoute gpt-researcher '.spec.rules[0].paths | map(.value) | join(",")' $ir)" \
  "/api,/ws,/docs,/openapi.json,/report,/upload,/files"

expect ir_ui_service "$(sel InterceptorRoute gptr-nextjs '.spec.target.service' $ir)" "gptr-nextjs"
expect ir_ui_port "$(sel InterceptorRoute gptr-nextjs '.spec.target.port' $ir)" "3000"
expect ir_ui_host "$(sel InterceptorRoute gptr-nextjs '.spec.rules[0].hosts[0]' $ir)" "$host"
expect ir_ui_path "$(sel InterceptorRoute gptr-nextjs '.spec.rules[0].paths[0].value' $ir)" "/"

expect so_api_target "$(sel ScaledObject gpt-researcher '.spec.scaleTargetRef.kind + "/" + .spec.scaleTargetRef.name' $ir)" \
  "Deployment/gpt-researcher"
expect so_api_min "$(sel ScaledObject gpt-researcher '.spec.minReplicaCount' $ir)" "0"
expect so_api_max "$(sel ScaledObject gpt-researcher '.spec.maxReplicaCount' $ir)" "1"
expect so_api_cooldown "$(sel ScaledObject gpt-researcher '.spec.cooldownPeriod' $ir)" "300"
expect so_api_trigger "$(sel ScaledObject gpt-researcher '.spec.triggers[0].type' $ir)" "external-push"
expect so_api_scaler "$(sel ScaledObject gpt-researcher '.spec.triggers[0].metadata.scalerAddress' $ir)" "$scaler"
expect so_api_route "$(sel ScaledObject gpt-researcher '.spec.triggers[0].metadata.interceptorRoute' $ir)" "gpt-researcher"

# Le backend monte des PVC : reveil pendant la fenetre de sauvegarde (PLT-601).
expect so_api_cron_type "$(sel ScaledObject gpt-researcher '.spec.triggers[1].type' $ir)" "cron"
expect so_api_cron_tz "$(sel ScaledObject gpt-researcher '.spec.triggers[1].metadata.timezone' $ir)" "Etc/UTC"
expect so_api_cron_start "$(sel ScaledObject gpt-researcher '.spec.triggers[1].metadata.start' $ir)" "50 1 * * *"
expect so_api_cron_end "$(sel ScaledObject gpt-researcher '.spec.triggers[1].metadata.end' $ir)" "45 5 * * *"
expect so_api_cron_replicas "$(sel ScaledObject gpt-researcher '.spec.triggers[1].metadata.desiredReplicas' $ir)" "1"

expect so_ui_target "$(sel ScaledObject gptr-nextjs '.spec.scaleTargetRef.kind + "/" + .spec.scaleTargetRef.name' $ir)" \
  "Deployment/gptr-nextjs"
expect so_ui_min "$(sel ScaledObject gptr-nextjs '.spec.minReplicaCount' $ir)" "0"
expect so_ui_max "$(sel ScaledObject gptr-nextjs '.spec.maxReplicaCount' $ir)" "1"
expect so_ui_cooldown "$(sel ScaledObject gptr-nextjs '.spec.cooldownPeriod' $ir)" "300"
expect so_ui_trigger "$(sel ScaledObject gptr-nextjs '.spec.triggers[0].type' $ir)" "external-push"
expect so_ui_scaler "$(sel ScaledObject gptr-nextjs '.spec.triggers[0].metadata.scalerAddress' $ir)" "$scaler"
expect so_ui_route "$(sel ScaledObject gptr-nextjs '.spec.triggers[0].metadata.interceptorRoute' $ir)" "gptr-nextjs"
# Le frontend ne monte aucun volume : pas de reveil de sauvegarde.
expect so_ui_triggers "$(sel ScaledObject gptr-nextjs '.spec.triggers | length' $ir)" "1"

# ------------------------------------------------------------------ 2. les Deployments ne figent plus les replicas
for dep in gpt-researcher gptr-nextjs; do
  replicas="$(yq '.spec.replicas' "$app/$dep-deployment.yaml")"
  [[ "$replicas" == "null" || -z "$replicas" ]] || fail "reason=deployment_pins_replicas deployment=$dep value=$replicas"
done

# ------------------------------------------------------------------ 3. la HTTPRoute pointe le proxy KEDA (toutes les regles)
backends="$(yq eval-all --no-doc 'select(.kind == "HTTPRoute") | .spec.rules[].backendRefs[] | .name + "/" + (.namespace // "") + ":" + (.port | tostring)' "$app/http-route.yaml" | sort -u)"
[[ "$backends" == "$proxy/keda:8080" ]] || fail "reason=httproute_backend value=$backends"
route_host="$(yq eval-all --no-doc 'select(.kind == "HTTPRoute") | .spec.hostnames[0]' "$app/http-route.yaml")"
[[ "$route_host" == "$host" ]] || fail "reason=httproute_host value=$route_host"
# La route websocket passe par l'intercepteur.
ws_backend="$(yq -o=json '.' "$app/http-route.yaml" |
  jq -r '[.spec.rules[] | select(any(.matches[]?; .path.value == "/ws")) | .backendRefs[0].name] | unique | join(",")')"
[[ "$ws_backend" == "$proxy" ]] || fail "reason=websocket_route_not_through_interceptor value=$ws_backend"

# ------------------------------------------------------------------ 4. le ReferenceGrant vit dans le namespace keda
rg="$keda/gpt-researcher-referencegrant.yaml"
[[ -f $rg ]] || fail "reason=missing_referencegrant path=$rg"
grep -Eq '^[[:space:]]*-[[:space:]]*gpt-researcher-referencegrant\.yaml[[:space:]]*$' "$keda/kustomization.yaml" ||
  fail "reason=referencegrant_not_rendered file=$keda/kustomization.yaml"
expect rg_from "$(yq '.spec.from[0].kind + "/" + .spec.from[0].namespace' "$rg")" "HTTPRoute/gpt-researcher"
expect rg_to "$(yq '.spec.to[0].kind + "/" + .spec.to[0].name' "$rg")" "Service/$proxy"
# Le projet Argo `apps` interdit ReferenceGrant : l'application ne doit pas en porter un.
if grep -l '^kind: ReferenceGrant$' "$app"/*.yaml >/dev/null 2>&1; then
  fail "reason=referencegrant_in_app"
fi

# ------------------------------------------------------------------ 5. le proxy keda doit joindre les deux charges
cnp_allows() { # <nom du CiliumNetworkPolicy> <port>
  yq -o=json -I=0 '.' "$app/networkpolicy.yaml" | jq -s -e --arg name "$1" --arg port "$2" '
    [.[] | select(.kind == "CiliumNetworkPolicy" and .metadata.name == $name)
      | .spec.ingress[]?
      | select(any(.fromEndpoints[]?;
          .matchLabels["k8s:io.kubernetes.pod.namespace"] == "keda"
          and .matchLabels["app.kubernetes.io/name"] == "http-add-on"
          and .matchLabels["app.kubernetes.io/component"] == "interceptor"))
      | .toPorts[]?.ports[]? | select((.port | tostring) == $port)] | length > 0' >/dev/null
}
cnp_allows ws-rewriter-network-policy 8000 || fail "reason=proxy_not_allowed_on_8000 file=$app/networkpolicy.yaml"
cnp_allows gptr-nextjs-network-policy 3000 || fail "reason=proxy_not_allowed_on_3000 file=$app/networkpolicy.yaml"

# ------------------------------------------------------------------ 6. le relais Caddy attend le reveil du backend
caddy="$(yq '.data.Caddyfile' "$app/ws-rewriter-configmap.yaml")"
relays="$(grep -c 'reverse_proxy gpt-researcher-backend:8000' <<<"$caddy")"
tries="$(grep -c 'lb_try_duration' <<<"$caddy" || true)"
intervals="$(grep -c 'lb_try_interval' <<<"$caddy" || true)"
[[ "$tries" == "$relays" && "$intervals" == "$relays" ]] ||
  fail "reason=relay_does_not_wait_for_backend relays=$relays try=$tries interval=$intervals file=$app/ws-rewriter-configmap.yaml"

# ------------------------------------------------------------------ 7. le rendu de l'application (preuve, sans helm)
tmp="$(mktemp -d "${TMPDIR:-/tmp}/gptr-keda.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
kustomize build --enable-helm "$app" >"$tmp/render.yaml" 2>"$tmp/render.err" ||
  { cat "$tmp/render.err" >&2; fail "reason=render_failed root=$app"; }

rendered_min="$(yq eval-all --no-doc 'select(.kind == "ScaledObject") | .spec.minReplicaCount' "$tmp/render.yaml" | sort -u | tr '\n' ' ')"
[[ "$rendered_min" == "0 " ]] || fail "reason=rendered_min_replicas value=$rendered_min"
rendered_cooldown="$(yq eval-all --no-doc 'select(.kind == "ScaledObject") | .spec.cooldownPeriod' "$tmp/render.yaml" | sort -u | tr '\n' ' ')"
[[ "$rendered_cooldown" == "300 " ]] || fail "reason=rendered_cooldown value=$rendered_cooldown"
rendered_cron="$(yq eval-all --no-doc 'select(.kind == "ScaledObject" and .metadata.name == "gpt-researcher") | .spec.triggers[1].metadata.start' "$tmp/render.yaml")"
[[ "$rendered_cron" == "50 1 * * *" ]] || fail "reason=rendered_cron_start value=$rendered_cron"
pinned="$(yq eval-all --no-doc 'select(.kind == "Deployment" and (.metadata.name == "gpt-researcher" or .metadata.name == "gptr-nextjs")) | .spec.replicas' "$tmp/render.yaml" | grep -v -e '^null$' -e '^$' | wc -l || true)"
[[ "$pinned" == "0" ]] || fail "reason=rendered_pins_replicas count=$pinned"

echo "GPT_RESEARCHER_KEDA_SCALE_TO_ZERO=PASS"
