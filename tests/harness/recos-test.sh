#!/usr/bin/env bash
# Recommandations musicales : tests Python (sans réseau) et frontières figées dans Git : sortie du
# namespace, entrée de Polyfin, verrou de démarrage réservé à l'administration.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=k8s/applications/catalog/recos
fail() { echo "RECOS_TEST=FAIL $1"; exit 1; }

PYTHONDONTWRITEBYTECODE=1 python3 -B tests/harness/recos_test.py || fail python

sortie="$(yq -o=json -I=0 '.spec.egress' "$app/networkpolicy.yaml")"
jq -e '
  ([.[].toFQDNs[]?.matchName] == ["api.listenbrainz.org", "labs.api.listenbrainz.org"])
  and ([.[].toCIDRSet[]?.cidr] == ["10.0.20.192/32"])
  and all(.[]; has("toEntities") or has("toCIDR") | not)
' <<<"$sortie" >/dev/null || fail "sortie reseau modifiee"

# Verrou : les groupes admis par l'application sont exactement ceux des liaisons Authentik.
admis="$(yq -r '.spec.template.spec.containers[0].env[] | select(.name == "GROUPES_ADMIS") | .value' "$app/deployment.yaml" | tr ',' '\n' | sort)"
lies="$(yq -o=json '.' k8s/infrastructure/auth/authentik/extra/blueprints/apps-recos.yaml |
  jq -r '.entries[] | select(.model == "authentik_policies.policybinding") | .identifiers.group[1][1]' | sort)"
[[ $admis == "$lies" ]] || fail "groupes de l'application et d'Authentik differents"

yq -o=json -I=0 'select(.metadata.name == "polyfin-pilot")' k8s/applications/media/polyfin/networkpolicy.yaml | jq -e '
  [.spec.ingress[] | select(any(.fromEndpoints[]?.matchLabels; ."k8s:io.kubernetes.pod.namespace" == "recos"))]
  == [{fromEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "recos", "app.kubernetes.io/name": "recos"}}],
       toPorts: [{ports: [{port: "8096", protocol: "TCP"}]}]}]' >/dev/null || fail "entree Polyfin"
echo "RECOS_TEST=PASS STATIC"
