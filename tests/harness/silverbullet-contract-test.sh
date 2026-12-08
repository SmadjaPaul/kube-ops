#!/usr/bin/env bash
# PLT-805 : protections de SilverBullet contre le code dans les notes et la sortie réseau.
# Lecture seule : aucun accès cluster, aucun appel réseau, aucune écriture dans le dépôt.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$repo/k8s/applications/catalog/silverbullet"
fail() { echo "FAIL: $*" >&2; exit 1; }
for tool in yq jq; do command -v "$tool" >/dev/null || fail "$tool requis"; done

# Les réglages disableSpaceLua, disablePlugs, disableSpaceStyle et le format de server.json
# n'ont été qualifiés que sur cette version. Une montée de version (Renovate compris) échoue
# ici : requalifier (website/docs/applications/silverbullet.md, "Upgrade"), puis changer la ligne.
qualified=3.0.1
dep="$(yq -o=json '.spec.template.spec' "$app/deployment.yaml")"
images="$(jq -r '[(.initContainers + .containers)[].image | select(test("silverbulletmd/silverbullet"))
  | split("@")[0] | split(":")[1]] | unique | join(",")' <<<"$dep")"
[ "$images" = "$qualified-slim" ] || fail "version SilverBullet non qualifiée : $images (qualifiée : $qualified-slim)"

grep -Fq "sub_filter '{' '{\"disableSpaceLua\":true,\"disablePlugs\":true,\"disableSpaceStyle\":true,';" \
  "$app/default.conf" || fail "default.conf : Space Lua, plugs ou styles non coupés"
jq -e '.containers[] | select(.name == "silverbullet") | .volumeMounts
  | any(.mountPath == "/data/spaces/knowledge/Library" and .readOnly == true)' <<<"$dep" >/dev/null ||
  fail "Library/ doit rester en lecture seule"

# Script de provisionnement réel, exécuté sur des server.json fictifs : échec fermé.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
jq -r '.initContainers[] | select(.name == "provision") | .command[2]' <<<"$dep" |
  sed "s#/data#$work#g" >"$work/provision.sh"
provision() { # <contenu de server.json>
  : >"$work/users.json"
  printf '{"folder": "spaces/knowledge"}\n' >"$work/spaces.json"
  printf '%s\n' "$1" >"$work/server.json"
  # sed -i sans suffixe : syntaxe du conteneur, rejouée aussi avec le sed de macOS.
  bash -c 'sed() { command sed "$2" "$3" >"$3.new" && mv "$3.new" "$3"; }; set -e; . "$1"' _ "$work/provision.sh"
}
provision '{"runtimeApi": true, "mcp": false}' || fail "provisionnement normal refusé"
[ "$(jq -c . "$work/server.json")" = '{"runtimeApi":false,"mcp":true}' ] || fail "server.json non réglé"
for drift in '{"mcp": false}' '{"runtimeApi": "on", "mcp": false}' '{"runtimeApi": true}'; do
  if provision "$drift"; then fail "dérive de server.json acceptée : $drift"; fi
done

# Sortie réseau : la politique cluster-wide ajoute l'API Kubernetes et 10.0.0.0/8, refusées ici,
# sauf la Gateway interne que l'OIDC doit joindre (et le pod Authentik qu'elle sert).
spec="$(yq -o=json '.spec' "$app/networkpolicy.yaml")"
[ "$(jq -cS '.egressDeny' <<<"$spec")" = \
  '[{"toEntities":["kube-apiserver"]},{"toCIDRSet":[{"cidr":"10.0.0.0/8","except":["10.0.20.192/32"]}]}]' ] ||
  fail "egressDeny inattendu : $(jq -cS '.egressDeny' <<<"$spec")"
jq -e '.egress
  | any(.toCIDRSet == [{"cidr":"10.0.20.192/32"}] and .toPorts[0].ports[0].port == "443")
  and any(.toEndpoints[0].matchLabels["app.kubernetes.io/name"] == "authentik" and .toPorts[0].ports[0].port == "9000")' \
  <<<"$spec" >/dev/null || fail "chemin OIDC absent (Gateway interne 443 et pod Authentik 9000)"
jq -e '[.egress[] | keys[]] | index("toEntities") == null' <<<"$spec" >/dev/null || fail "sortie par entité interdite"

echo "SILVERBULLET_CONTRACT=PASS"
