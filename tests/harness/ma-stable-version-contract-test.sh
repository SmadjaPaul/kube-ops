#!/usr/bin/env bash
# PRD-98 : Music Assistant reste sur une version stable (jamais une pre-version)
# et jamais en dessous de la version qui ferme la fuite de la cle Polyfin
# (l'API MA rendait le `api_key` du compte `svc-music-assistant` dans
# provider_mappings[].url ; MA 2.11 remplace l'URL de piste par l'URL de
# fiche et centralise le jeton dans set_api_key()).
#
# Ce controle couvre le contrat que la garde du patch local
# (tests/harness/ma-jellyfin-patch-test.sh) ne couvre pas : la garde echoue si
# l'image change sans que le patch soit regenere, mais elle accepte un retour
# a une version fuitee des que le patch a ete regenere dessus. Ici, la version
# deployee ne peut pas redescendre sous le plancher et la documentation de
# l'application ne peut pas citer une autre version que celle deployee.
#
# Statique : aucune image, aucun cluster, aucun jeton, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$repo_root/k8s/applications/automation/music-assistant"
patch_guard="$repo_root/tests/harness/ma-jellyfin-patch-test.sh"
docs=(
  "$app/README.md"
  "$repo_root/docs/runbooks/music-assistant-polyfin.md"
  "$repo_root/docs/runbooks/music-assistant-reconcile.md"
)

# Plancher de version : 2.11.1, premiere version stable ou l'API MA ne renvoie
# plus la cle d'acces Polyfin dans provider_mappings[].url.
MIN_VERSION="2.11.1"

fail() { echo "MA_STABLE_VERSION_TEST=FAIL $*" >&2; exit 1; }

version_at_least() { # <version> <plancher> : vrai si version >= plancher
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

# 1. L'image MA est epinglee par digest sur une version stable (pas de -alpha/-beta/-rc).
pinned="$(grep -oE 'ghcr\.io/music-assistant/server:[^@[:space:]]+@sha256:[0-9a-f]{64}' "$app/deployment.yaml" | head -n1 || true)"
[ -n "$pinned" ] || fail "image MA introuvable ou non epinglee par digest dans $app/deployment.yaml"
version="$(sed -E 's#^.*/server:([^@]+)@sha256:[0-9a-f]{64}$#\1#' <<<"$pinned")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version MA '$version' : seule une version stable est admise (pas de pre-version)"
version_at_least "$version" "$MIN_VERSION" ||
  fail "version MA $version sous le plancher $MIN_VERSION : la fuite de l'api_key Polyfin reviendrait"

# 2. La garde du patch local est calee sur la version deployee (patch regenere, meme version).
patched_for="$(grep -oE '^PATCHED_FOR="[^"]+"' "$patch_guard" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)"
[ "$patched_for" = "$version" ] ||
  fail "la garde du patch local est sur '${patched_for:-inconnue}' alors que l'image est en $version"

# 3. La documentation de l'application cite la version deployee, pas une autre.
for doc in "${docs[@]}"; do
  while read -r cited; do
    [ -n "$cited" ] || continue
    # une adresse IPv4 citee pres de "MA" n'est pas une version
    [[ "$cited" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && continue
    [ "$cited" = "$version" ] || fail "$(basename "$doc") cite MA $cited alors que l'image est en $version"
  done < <(grep -oE 'MA[^0-9]{0,20}[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' "$doc" |
    grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' || true)
done

echo "MA_STABLE_VERSION_TEST=PASS version=$version plancher=$MIN_VERSION docs=${#docs[@]}"
