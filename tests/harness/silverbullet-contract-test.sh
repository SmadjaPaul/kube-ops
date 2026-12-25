#!/usr/bin/env bash
# PLT-805 : protections de SilverBullet côté serveur et sortie réseau.
# Lecture seule : aucun accès cluster, aucun appel réseau, aucune écriture dans le dépôt.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$repo/k8s/applications/catalog/silverbullet"
fail() { echo "FAIL: $*" >&2; exit 1; }
for tool in yq jq; do command -v "$tool" >/dev/null || fail "$tool requis"; done

dep="$(yq -o=json '.spec.template.spec' "$app/deployment.yaml")"

# Le code des notes s'exécute chez le lecteur ; le serveur n'exécute rien et ne relaie rien.
conf="$(sed 's/^[[:space:]]*//' "$app/default.conf")"
# Liste exacte et ordonnée : une location ou un en-tête ajouté, retiré ou déplacé échoue.
[ "$(grep -E '^(location|add_header) ' <<<"$conf")" = "$(cat <<'CONF'
location ~* ^/(.*/)?\.(shell|proxy|runtime)(/|$) { return 403; }
location ~ ^/\.fs/Library/.*\.plug\.js$ { proxy_pass http://127.0.0.1:3000; }
location ~* ^/\.(fs|revisions)/.*\.(html?|shtml|xhtml|xht|js|mjs)$ { return 403; }
location /.fs {
add_header Content-Security-Policy "sandbox" always;
add_header X-Content-Type-Options "nosniff" always;
location /.revisions {
add_header Content-Security-Policy "sandbox" always;
add_header X-Content-Type-Options "nosniff" always;
location / { proxy_pass http://127.0.0.1:3000; }
CONF
)" ] || fail "default.conf : refus, exception plug ou sandbox modifiés"
jq -e '.containers[] | select(.name == "silverbullet") | .env
  | any(.name == "SB_SHELL_BACKEND" and .value == "off")' <<<"$dep" >/dev/null || fail "shell serveur non coupé"

# Un nom d'hôte par espace : nginx ne filtre aucun nom, les mêmes refus valent donc pour chacun.
[ "$(grep -cE '^server[[:space:]]*\{' <<<"$conf")" = 1 ] || fail "default.conf : un seul bloc server attendu"
if grep -qE '^server_name[[:space:]]|\$(host|http_host)[[:space:]]*(=|!=|~)' <<<"$conf"; then
  fail "default.conf : règle propre à un nom d'hôte"
fi
[ "$(yq -o=json 'select(.kind == "HTTPRoute")' "$app/service-route.yaml" | jq -c '[.spec.hostnames, [.spec.parentRefs[].name]]')" = \
  '[["notes.smadja.dev","notes-perso.smadja.dev"],["internal"]]' ] || fail "route : deux noms d'hôte, Gateway interne seule"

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
[ "$(cat "$app"/*.yaml | grep -c '^kind: .*NetworkPolicy')" = 1 ] || fail "une seule politique réseau attendue"
# Liste exacte : toute règle de sortie ajoutée, retirée ou élargie échoue.
egress_ok() { # <spec JSON>
  [ "$(jq -cS '.egress' <<<"$1")" = "$(jq -cS . <<'JSON'
[
  {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "kube-system", "k8s:k8s-app": "kube-dns"}}],
   "toPorts": [{"ports": [{"protocol": "UDP", "port": "53"}, {"protocol": "TCP", "port": "53"}],
                "rules": {"dns": [{"matchPattern": "*"}]}}]},
  {"toCIDRSet": [{"cidr": "10.0.20.192/32"}], "toPorts": [{"ports": [{"protocol": "TCP", "port": "443"}]}]},
  {"toEndpoints": [{"matchLabels": {"k8s:io.kubernetes.pod.namespace": "auth", "app.kubernetes.io/name": "authentik"}}],
   "toPorts": [{"ports": [{"protocol": "TCP", "port": "9000"}]}]},
  {"toFQDNs": [{"matchName": "auth.smadja.dev"}], "toPorts": [{"ports": [{"protocol": "TCP", "port": "443"}]}]}
]
JSON
)" ] && [ "$(jq -cS '.egressDeny' <<<"$1")" = \
    '[{"toEntities":["kube-apiserver"]},{"toCIDRSet":[{"cidr":"10.0.0.0/8","except":["10.0.20.192/32"]}]}]' ]
}
egress_ok "$spec" || fail "sortie réseau inattendue : $(jq -cS '{egress, egressDeny}' <<<"$spec")"
for mutation in '.egress += [{"toCIDR": ["0.0.0.0/0"]}]' '.egress[1].toCIDRSet += [{"cidr": "0.0.0.0/0"}]' \
  '.egress += [{"toEntities": ["world"]}]' 'del(.egressDeny)'; do
  if egress_ok "$(jq -c "$mutation" <<<"$spec")"; then fail "élargissement non détecté : $mutation"; fi
done

echo "SILVERBULLET_CONTRACT=PASS"
