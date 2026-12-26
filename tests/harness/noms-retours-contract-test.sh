#!/usr/bin/env bash
# Noms par fonction : Authentik accepte le retour de connexion sur le nouveau nom et garde celui de l'ancien.
# Sans meta_launch_url, Authentik ouvre la tuile sur le premier retour : RomM garde donc l'ancien en tete
# tant que sa tuile n'a pas d'adresse explicite.
set -euo pipefail
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)/k8s/infrastructure/auth/authentik/extra/blueprints"

# blueprint|ancien nom|nouveau nom|chemin du retour
while IFS='|' read -r app old new path; do
  for host in "$old" "$new"; do
    grep -Eq "url: \"?https://$host\.smadja\.dev${path//\?/\\?}\"?(, matching_mode: strict\}|\$)" "$dir/apps-$app.yaml" || {
      echo "NOMS_RETOURS=FAIL $app : retour absent pour $host$path" >&2
      exit 1
    }
  done
done <<'LIST'
paperless|paperless|documents|/accounts/oidc/authentik/login/callback/
sure|sure|budget|/auth/openid_connect/callback
karakeep|karakeep|favoris|/api/auth/callback/custom
mealie|mealie|recettes|/login
mealie|mealie|recettes|/login?direct=1
romm|romm|jeux|/api/oauth/openid
pinepods|pinepods|podcasts|/api/auth/callback
immich|immich|photos|/auth/login
immich|immich|photos|/user-settings
bookorbit|book|livres|/oauth2-callback
lasuite-drive|drive|fichiers|/api/v1.0/callback/
LIST
echo "NOMS_RETOURS=PASS"
