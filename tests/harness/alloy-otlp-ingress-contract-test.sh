#!/usr/bin/env bash
# PLT-665 contract : l'OTLP de l'API Optio vers Alloy (TCP 4318).
#
# Constat (Hubble, 30/11) : les traces de optio/optio-api vers monitoring/alloy:4318
# sont refusees en continu. L'entree d'Alloy est en refus par defaut : les politiques
# Cilium qui selectionnent les pods Alloy n'admettent que leurs sources declarees, et
# le namespace optio n'y figurait pas.
#
# Contrat verifie sur le rendu Kustomize de k8s/infrastructure/monitoring/tempo :
#   - une regle d'entree admet l'API Optio sur TCP 4318, et elle seule :
#     source {k8s:io.kubernetes.pod.namespace: optio, app: optio-api} ;
#   - les pods d'agent (label managed-by=optio) ne sont pas admis : la source ne porte
#     pas le seul namespace optio ;
#   - rien de neuf n'est ouvert sur 4318 : les sources admises vers Alloy restent
#     l'agentgateway et l'API Optio (une source monde, une entite ou une source vide
#     sont refusees).
#
# Statique : rendu Kustomize local (scripts/lib/render-cache.sh), aucun acces cluster.
# Les cas negatifs (copies cassees) doivent etre refuses.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tempo_root="k8s/infrastructure/monitoring/tempo"

command -v yq >/dev/null 2>&1 || { echo 'ALLOY_OTLP_INGRESS=BLOCKED missing_tool=yq' >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo 'ALLOY_OTLP_INGRESS=BLOCKED missing_tool=jq' >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/alloy-otlp-ingress-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if ! rendered="$(cd "$repo_root" && bash scripts/lib/render-cache.sh render "$tempo_root" 2>"$work/render.err")"; then
  echo "ALLOY_OTLP_INGRESS=BLOCKED render_failed root=$tempo_root" >&2
  sed -n '1,20p' "$work/render.err" >&2
  exit 2
fi

# JSON (tableau de documents) : les assertions sont en jq, sans la surprise de
# l'operateur `and` de yq.
json_of() { # <fichier yaml> -> tableau JSON sur stdout
  yq -o=json -I=0 '.' "$1" | jq -s '.'
}

# Regles d'entree d'Alloy sur le port OTLP 4318, avec le namespace et le nom de la
# politique qui les porte (les politiques Cilium sont additives).
read -r -d '' JQ_PRELUDE <<'JQ' || true
def alloy_otlp_rules:
  [ .[]
    | select(.kind == "CiliumNetworkPolicy")
    | select(.spec.endpointSelector.matchLabels["app.kubernetes.io/name"] == "alloy")
    | . as $p
    | .spec.ingress[]?
    | select(any(.toPorts[]?; any(.ports[]; .port == "4318")))
    | {ns: $p.metadata.namespace, policy: $p.metadata.name, rule: .} ];
JQ

check_optio_otlp_source() { # <json> : une seule regle admet optio-api sur 4318/TCP
  jq -e "$JQ_PRELUDE"'
    [ alloy_otlp_rules[]
      | select(.ns == "monitoring")
      | select((.rule.fromEndpoints | type) == "array")
      | select((.rule.fromEndpoints | length) == 1)
      | select(.rule.fromEndpoints[0].matchLabels
               == {"k8s:io.kubernetes.pod.namespace": "optio", "app": "optio-api"})
      | select((.rule.toPorts | length) == 1)
      | select((.rule.toPorts[0].ports | length) == 1)
      | select(.rule.toPorts[0].ports[0].port == "4318")
      | select(.rule.toPorts[0].ports[0].protocol == "TCP")
    ] | length == 1
  ' "$1" >/dev/null 2>&1
}

check_no_new_otlp_source() { # <json> : aucune source nouvelle sur 4318 vers Alloy
  jq -e "$JQ_PRELUDE"'
    def rule_sources:
      if (.fromEndpoints | type) == "array" then
        (if (.fromEndpoints | length) == 0 then ["no-source"]
         else [.fromEndpoints[]
               | ((.matchLabels // {})
                  | to_entries | map("\(.key)=\(.value)") | sort | join(","))] end)
      elif (.fromEntities | type) == "array" then
        (if (.fromEntities | length) == 0 then ["no-source"]
         else [.fromEntities[] | "entity:\(.)"] end)
      else ["no-source"] end;
    [ alloy_otlp_rules[] | .rule | rule_sources[] ]
    | map(select(. != "k8s:io.kubernetes.pod.namespace=agentgateway"
                  and . != "app=optio-api,k8s:io.kubernetes.pod.namespace=optio"))
    | length == 0
  ' "$1" >/dev/null 2>&1
}

contract_ok() { # <json> : 0 quand les deux contrats sont respectes
  check_optio_otlp_source "$1" && check_no_new_otlp_source "$1"
}

# --- le rendu reel doit passer les deux assertions -------------------------------------

json_of "$rendered" >"$work/render.json"

check_optio_otlp_source "$work/render.json" ||
  { echo 'ALLOY_OTLP_INGRESS=FAIL aucune regle n admet {namespace optio, app optio-api} sur Alloy 4318/TCP' >&2; exit 1; }
check_no_new_otlp_source "$work/render.json" ||
  { echo 'ALLOY_OTLP_INGRESS=FAIL une source non declaree est admise sur Alloy 4318' >&2; exit 1; }

# --- cas negatifs : chaque variante cassee doit etre refusee ---------------------------

cat >"$work/bad-namespace-only.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: alloy
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: optio
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
EOF

cat >"$work/bad-agent-pods.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: alloy
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: optio
            app: optio-agent
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
EOF

cat >"$work/bad-port.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: alloy
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: optio
            app: optio-api
      toPorts:
        - ports:
            - port: "4317"
              protocol: TCP
EOF

cat >"$work/bad-world.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: alloy
  ingress:
    - fromEntities: [world]
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
EOF

cat >"$work/bad-other-workload.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: tempo
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: optio
            app: optio-api
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
EOF

# La bonne regle OTLP de l'API, plus une source nouvelle : la seconde doit etre refusee.
cat >"$work/bad-extra-source.yaml" <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: optio-alloy-otlp-ingress
  namespace: monitoring
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/name: alloy
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: optio
            app: optio-api
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: factory
      toPorts:
        - ports:
            - port: "4318"
              protocol: TCP
EOF

for fixture in bad-namespace-only bad-agent-pods bad-port bad-world bad-other-workload bad-extra-source; do
  json_of "$work/$fixture.yaml" >"$work/$fixture.json"
  if contract_ok "$work/$fixture.json"; then
    echo "ALLOY_OTLP_INGRESS=FAIL self-test: la variante cassee $fixture a ete acceptee" >&2
    exit 1
  fi
done

echo 'ALLOY_OTLP_INGRESS=PASS'
