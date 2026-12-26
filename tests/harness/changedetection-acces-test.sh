#!/usr/bin/env bash
# PRD-233 : changedetection.io n'a qu'un mot de passe commun. Toute l'adresse passe par l'outpost
# Authentik, sans chemin exempté (MCP compris), pour les seuls administrateurs, sans route Internet.
# Statique : lecture des manifestes, aucun accès cluster.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=k8s/applications/catalog/changedetection
blueprint=k8s/infrastructure/auth/authentik/extra/blueprints/apps-hubble.yaml
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

verifier() { # <service-route> <networkpolicy> <blueprint>
  yq -o=json -I=0 '.' "$1" | jq -se '
    [.[] | select(.kind == "HTTPRoute")] as $r
    | ($r | length) == 1
      and [$r[0].spec.parentRefs[].name] == ["internal"]
      and $r[0].spec.hostnames == ["veille.smadja.dev"]
      and [$r[0].spec.rules[].backendRefs[] | [.namespace, .name]] == [["auth", "authentik-server"]]
  ' >/dev/null || return 1
  yq -o=json -I=0 '.' "$2" | jq -se '
    length == 1 and .[0].spec.endpointSelector == {}
    and [.[0].spec.ingress[] | keys] == [["fromEndpoints", "toPorts"]]
    and .[0].spec.ingress[0].fromEndpoints == [{matchLabels: {
      "k8s:io.kubernetes.pod.namespace": "auth", "app.kubernetes.io/name": "authentik"}}]
  ' >/dev/null || return 1
  # Les étiquettes YAML d'Authentik (!KeyOf, !Find) se lisent comme leur valeur.
  yq -o=json -I=0 '.' "$3" | jq -se '
    .[0].entries as $e
    | ($e[] | select(.id == "changedetection_proxy_provider") | .attrs) as $p
    | $p.mode == "proxy" and $p.external_host == "https://veille.smadja.dev"
      and ($p | has("skip_path_regex") | not)
      and [$e[] | select(.model == "authentik_policies.policybinding"
            and .identifiers.target == "changedetection_application") | .identifiers.group[1][1]] == ["authentik-admins"]
      and ([$e[] | select(.model == "authentik_outposts.outpost")] | length) == 1
      and any($e[]; .model == "authentik_outposts.outpost"
            and (.attrs.providers | index("changedetection_proxy_provider")) != null)
  ' >/dev/null || return 1
}

refuse() { # <cas> <service-route> <networkpolicy> <blueprint>
  if verifier "$2" "$3" "$4"; then
    echo "FAIL: cas négatif accepté : $1" >&2
    exit 1
  fi
}

r="$app/service-route.yaml" n="$app/networkpolicy.yaml"
if verifier "$r" "$n" "$blueprint"; then :; else
  echo "FAIL: accès à changedetection.io modifié" >&2
  exit 1
fi

sed 's/name: authentik-server/name: changedetection/' "$r" >"$tmp/direct.yaml"
sed 's/name: internal/name: external/' "$r" >"$tmp/internet.yaml"
sed 's/k8s:io.kubernetes.pod.namespace: auth/k8s:io.kubernetes.pod.namespace: media/' "$n" >"$tmp/entree.yaml"
sed 's#external_host: https://veille.smadja.dev#&\n      skip_path_regex: ^/mcp#' "$blueprint" >"$tmp/exempte.yaml"
grep -q 'skip_path_regex' "$tmp/exempte.yaml"
sed 's/authentik-admins/family/' "$blueprint" >"$tmp/famille.yaml"
refuse "route directe vers l'application" "$tmp/direct.yaml" "$n" "$blueprint"
refuse "route Internet" "$tmp/internet.yaml" "$n" "$blueprint"
refuse "autre source réseau" "$r" "$tmp/entree.yaml" "$blueprint"
refuse "chemin exempté d'Authentik" "$r" "$n" "$tmp/exempte.yaml"
refuse "autre groupe" "$r" "$n" "$tmp/famille.yaml"
echo "CHANGEDETECTION_ACCES=PASS STATIC negatives=5"
