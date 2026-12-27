#!/usr/bin/env bash
# PRD-233 : TREK ne sort que vers le DNS, Authentik et Immich (services externes coupés), Immich n'admet
# de TREK que ses pods sur 2283, et seuls les groupes prévus ouvrent la tuile « Voyages ». Statique : lecture des manifestes, aucun accès cluster.
set -euo pipefail
cd "$(dirname "$0")/../.."
immich=k8s/infrastructure/network/policies/applications/media/immich/allow-immich-access.yaml
politique=k8s/applications/catalog/trek/networkpolicy.yaml
blueprint=k8s/infrastructure/auth/authentik/extra/blueprints/apps-trek.yaml
groupes='["authentik-admins","family"]'
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

verifier() { # <networkpolicy> <blueprint> <politique immich>
  yq -o=json -I=0 '.' "$1" | jq -se '
    length == 1 and .[0].spec.endpointSelector == {} and (.[0] | has("specs") | not)
    and .[0].spec.egress == [
      {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
       toPorts: [{ports: [{protocol: "UDP", port: "53"}, {protocol: "TCP", port: "53"}],
                  rules: {dns: [{matchPattern: "*"}]}}]},
      {toCIDRSet: [{cidr: "10.0.20.192/32"}], toPorts: [{ports: [{protocol: "TCP", port: "443"}]}]},
      {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "auth", "app.kubernetes.io/name": "authentik"}}],
       toPorts: [{ports: [{protocol: "TCP", port: "9000"}]}]},
      {toEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "immich", "app.kubernetes.io/name": "server", "app.kubernetes.io/instance": "immich"}}],
       toPorts: [{ports: [{protocol: "TCP", port: "2283"}]}]}]
  ' >/dev/null || return 1
  # Côté Immich : une seule règle nomme le namespace trek, et elle est exacte.
  yq -o=json -I=0 '.' "$3" | jq -se '
    [.[] | select(.metadata.name == "immich-access") | .spec.ingress[]
     | select(any(.fromEndpoints[]?.matchLabels; ."k8s:io.kubernetes.pod.namespace" == "trek"))]
    == [{fromEndpoints: [{matchLabels: {"k8s:io.kubernetes.pod.namespace": "trek", "app.kubernetes.io/name": "trek"}}],
         toPorts: [{ports: [{port: "2283", protocol: "TCP"}]}]}]
  ' >/dev/null || return 1
  # Les étiquettes YAML d'Authentik (!KeyOf, !Find) se lisent comme leur valeur.
  yq -o=json -I=0 '.' "$2" | jq -se --argjson groupes "$groupes" '
    [.[0].entries[] | select(.model == "authentik_policies.policybinding")] as $b
    | all($b[]; .identifiers.target == "trek_application" and (keys - ["model", "identifiers", "attrs"]) == []
                and (.identifiers | keys) == ["group", "target"] and (.attrs | keys) == ["order"])
      and ([$b[].identifiers.group[1][1]] | sort) == ($groupes | sort)
  ' >/dev/null || return 1
}

refuse() { # <cas> <networkpolicy> <blueprint> [politique immich]
  if verifier "$2" "$3" "${4:-$immich}"; then
    echo "FAIL: cas négatif accepté : $1" >&2
    exit 1
  fi
}

if verifier "$politique" "$blueprint" "$immich"; then :; else
  echo "FAIL: sortie réseau ou groupes de TREK modifiés" >&2
  exit 1
fi

yq '.spec.egress += [{"toEntities": ["world"]}]' "$politique" >"$tmp/world.yaml"
yq '.spec.egress[1].toEntities = ["world"]' "$politique" >"$tmp/world-dans-une-regle.yaml"
yq '.spec.egress += [{"toFQDNs": [{"matchName": "example.org"}]}]' "$politique" >"$tmp/fqdn.yaml"
yq '.spec.egress[1].toCIDRSet[0].cidr = "0.0.0.0/0"' "$politique" >"$tmp/cidr.yaml"
yq 'del(.spec.egress)' "$politique" >"$tmp/sans-sortie-declaree.yaml"
sed 's/"family"/"professional"/' "$blueprint" >"$tmp/groupe.yaml"
yq '.entries += [{"model": "authentik_policies.policybinding", "identifiers": {"target": "trek_application", "group": ["g", ["name", "professional"]]}, "attrs": {"order": 120}}]' \
  "$blueprint" >"$tmp/groupe-ajoute.yaml"
yq '(.entries[] | select(.identifiers.group[1][1] == "family") | .attrs.negate) = true' "$blueprint" >"$tmp/inverse.yaml"
yq '(.entries[] | select(.model == "authentik_policies.policybinding") | .state) = "absent"' "$blueprint" >"$tmp/retiree.yaml"
yq '.spec.egress[3].toPorts[0].ports += [{"protocol": "TCP", "port": "5432"}]' "$politique" >"$tmp/port-immich.yaml"
yq 'del(.spec.egress[3].toEndpoints[0].matchLabels."app.kubernetes.io/name")' "$politique" >"$tmp/pods-immich.yaml"
yq '(select(.metadata.name == "immich-access") | .spec.ingress[] | select(.fromEndpoints[0].matchLabels."k8s:io.kubernetes.pod.namespace" == "trek")
  | .fromEndpoints[0].matchLabels) |= del(."app.kubernetes.io/name")' "$immich" >"$tmp/entree-namespace.yaml"
yq '(select(.metadata.name == "immich-access") | .spec.ingress[] | select(.fromEndpoints[0].matchLabels."k8s:io.kubernetes.pod.namespace" == "trek")
  | .toPorts[0].ports) += [{"port": "8081", "protocol": "TCP"}]' "$immich" >"$tmp/entree-port.yaml"
refuse "autre port Immich en sortie" "$tmp/port-immich.yaml" "$blueprint"
refuse "autres pods Immich en sortie" "$tmp/pods-immich.yaml" "$blueprint"
refuse "tout le namespace trek admis par Immich" "$politique" "$blueprint" "$tmp/entree-namespace.yaml"
refuse "autre port Immich en entrée" "$politique" "$blueprint" "$tmp/entree-port.yaml"
refuse "sortie Internet ajoutée" "$tmp/world.yaml" "$blueprint"
refuse "sortie Internet dans une règle admise" "$tmp/world-dans-une-regle.yaml" "$blueprint"
refuse "nom externe ajouté" "$tmp/fqdn.yaml" "$blueprint"
refuse "toute adresse" "$tmp/cidr.yaml" "$blueprint"
refuse "sortie non bornée" "$tmp/sans-sortie-declaree.yaml" "$blueprint"
refuse "autre groupe" "$politique" "$tmp/groupe.yaml"
refuse "groupe en plus" "$politique" "$tmp/groupe-ajoute.yaml"
refuse "liaison inversée" "$politique" "$tmp/inverse.yaml"
refuse "liaisons retirées" "$politique" "$tmp/retiree.yaml"
echo "TREK_ACCES=PASS STATIC negatives=13"
