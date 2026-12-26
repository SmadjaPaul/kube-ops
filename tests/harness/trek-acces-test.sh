#!/usr/bin/env bash
# PRD-233 : TREK ne sort que vers le DNS et Authentik (services externes coupés), et seuls les groupes
# prévus ouvrent la tuile « Voyages ». Statique : lecture des manifestes, aucun accès cluster.
set -euo pipefail
cd "$(dirname "$0")/../.."
politique=k8s/applications/catalog/trek/networkpolicy.yaml
blueprint=k8s/infrastructure/auth/authentik/extra/blueprints/apps-trek.yaml
groupes='["family", "friends", "authentik-admins"]'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

verifier() { # <networkpolicy> <blueprint>
  yq -o=json -I=0 '.' "$1" | jq -se '
    length == 1 and .[0].spec.endpointSelector == {} and (.[0] | has("specs") | not)
    and .[0].spec.egress == [
      {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
       toPorts: [{ports: [{protocol: "UDP", port: "53"}, {protocol: "TCP", port: "53"}],
                  rules: {dns: [{matchPattern: "*"}]}}]},
      {toCIDRSet: [{cidr: "10.0.20.192/32"}], toPorts: [{ports: [{protocol: "TCP", port: "443"}]}]},
      {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "auth", "app.kubernetes.io/name": "authentik"}}],
       toPorts: [{ports: [{protocol: "TCP", port: "9000"}]}]}]
  ' >/dev/null || return 1
  # Les étiquettes YAML d'Authentik (!KeyOf, !Find) se lisent comme leur valeur.
  yq -o=json -I=0 '.' "$2" | jq -se --argjson groupes "$groupes" '
    [.[0].entries[] | select(.model == "authentik_policies.policybinding")] as $b
    | all($b[]; .identifiers.target == "trek_application")
      and ([$b[].identifiers.group[1][1]] | sort) == ($groupes | sort)
  ' >/dev/null || return 1
}

refuse() { # <cas> <networkpolicy> <blueprint>
  if verifier "$2" "$3"; then
    echo "FAIL: cas négatif accepté : $1" >&2
    exit 1
  fi
}

if verifier "$politique" "$blueprint"; then :; else
  echo "FAIL: sortie réseau ou groupes de TREK modifiés" >&2
  exit 1
fi

yq '.spec.egress += [{"toEntities": ["world"]}]' "$politique" >"$tmp/world.yaml"
yq '.spec.egress[1].toEntities = ["world"]' "$politique" >"$tmp/world-dans-une-regle.yaml"
yq '.spec.egress += [{"toFQDNs": [{"matchName": "example.org"}]}]' "$politique" >"$tmp/fqdn.yaml"
yq '.spec.egress[1].toCIDRSet[0].cidr = "0.0.0.0/0"' "$politique" >"$tmp/cidr.yaml"
yq 'del(.spec.egress)' "$politique" >"$tmp/sans-sortie-declaree.yaml"
sed 's/"authentik-admins"/"professional"/' "$blueprint" >"$tmp/groupe.yaml"
yq '.entries += [{"model": "authentik_policies.policybinding", "identifiers": {"target": "trek_application", "group": ["g", ["name", "professional"]]}}]' \
  "$blueprint" >"$tmp/groupe-ajoute.yaml"
refuse "sortie Internet ajoutée" "$tmp/world.yaml" "$blueprint"
refuse "sortie Internet dans une règle admise" "$tmp/world-dans-une-regle.yaml" "$blueprint"
refuse "nom externe ajouté" "$tmp/fqdn.yaml" "$blueprint"
refuse "toute adresse" "$tmp/cidr.yaml" "$blueprint"
refuse "sortie non bornée" "$tmp/sans-sortie-declaree.yaml" "$blueprint"
refuse "autre groupe" "$politique" "$tmp/groupe.yaml"
refuse "groupe en plus" "$politique" "$tmp/groupe-ajoute.yaml"
echo "TREK_ACCES=PASS STATIC negatives=7"
