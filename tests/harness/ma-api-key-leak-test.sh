#!/usr/bin/env bash
# PRD-98 : garde de la fuite de la cle api_key Polyfin vers les clients de l'API MA.
#
# Avant MA 2.11, le fournisseur Jellyfin construisait l'url de la correspondance de
# piste (`provider_mappings[].url`) avec `client.audio_url(...)`, qui porte le jeton
# d'acces Polyfin dans la chaine de requete (`?api_key=...`). Cette url etait
# renvoyee par `config/providers` a tout client de l'API MA : la cle sortait du
# perimetre du secret (le compte `svc-music-assistant` n'est pas administrateur, et
# l'API MA n'est pas publique).
#
# L'amont a corrige cela (music-assistant/server#7164, livre en 2.11) : l'url de la
# correspondance est un lien de detail sans jeton, et `set_api_key` retire le
# parametre `api_key`/`apiKey` des url de flux.
#
# Ce test est statique : il rebuild le `parsers.py` amont de la version epinglee
# (le patch local inverse), puis verifie que le fichier deploye ne réintroduit pas
# la fuite. Aucune image n'est tiree, aucun acces cluster, aucun secret lu.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="$ROOT/k8s/applications/automation/music-assistant"
DEPLOYMENT="$APP/deployment.yaml"
PATCHED="$APP/patches/jellyfin-parsers.py"
DIFF="$APP/patches/jellyfin-parsers.diff"

fail() { echo "MA_API_KEY_LEAK_TEST=FAIL $*" >&2; exit 1; }

[ -f "$DEPLOYMENT" ] || fail "deploiement absent: k8s/applications/automation/music-assistant/deployment.yaml"
[ -f "$PATCHED" ] || fail "fichier patche absent: k8s/applications/automation/music-assistant/patches/jellyfin-parsers.py"
[ -f "$DIFF" ] || fail "diff absent: k8s/applications/automation/music-assistant/patches/jellyfin-parsers.diff"

# --- 1. L'image MA epinglee est une version 2.11 ou superieure --------------------
# La correction amont (#7164) n'est livree qu'a partir de 2.11 : une image plus
# ancienne laisse fuiter la cle.
version="$(grep -oE 'ghcr\.io/music-assistant/server:[0-9]+\.[0-9]+(\.[0-9]+)?@sha256:[0-9a-f]{64}' "$DEPLOYMENT" | head -1 | sed -E 's|.*server:([^@]+)@sha256:.*|\1|')"
[ -n "$version" ] || fail "image MA non epinglee (tag + digest sha256) dans deployment.yaml"
major="${version%%.*}"
minor="$(cut -d. -f2 <<<"$version")"
if [ "$major" -lt 2 ] || { [ "$major" -eq 2 ] && [ "$minor" -lt 11 ]; }; then
  fail "image MA ${version} : la fuite de api_key (amont #7164) n'est corrigee qu'a partir de 2.11"
fi

# --- 2. Le fichier deploye est bien le parsers.py amont de la version epinglee -----
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp "$PATCHED" "$work/parsers.py"
(cd "$work" && patch -R -s -p1 < "$DIFF") || fail "le diff attendu ne s'inverse pas sur le fichier patche"
upstream="$work/parsers.py"

# --- 3. L'amont de la version epinglee ne construit plus l'url avec le jeton ------
# `client.audio_url(...)` produit une url de flux authentifiee (`?api_key=`).
if grep -q 'url=client\.audio_url(' "$upstream"; then
  fail "l'amont epingle construit encore l'url de correspondance avec client.audio_url() : la cle api_key fuite vers les clients de l'API MA"
fi
# La correspondance de piste doit pointer vers une page de detail sans jeton.
grep -q 'url=f"{client.base_url}/web/#/details?id=' "$upstream" ||
  fail "l'amont epingle ne construit pas l'url de correspondance sans jeton (web/#/details)"
# Le nettoyage des parametres `api_key`/`apiKey` doit etre present.
grep -q 'def set_api_key(' "$upstream" || fail "l'amont epingle ne nettoie plus les parametres api_key/apiKey des url"
grep -q '"api_key"' "$upstream" || fail "l'amont epingle ne neutralise plus le parametre api_key"

# --- 4. Le fichier reellement deploye (patches/jellyfin-parsers.py) ne reintroduit
#        pas la fuite : le patch local ne touche que la disponibilite des pistes.
if grep -q 'url=client\.audio_url(' "$PATCHED"; then
  fail "le parsers.py deploye reintroduit l'url avec le jeton (client.audio_url())"
fi
# Le patch local ne doit rien changer a la construction des url : une seule hunk,
# sur la seule ligne de disponibilite.
changed="$(grep -c '^[-+][^-+]' "$DIFF")"
[ "$changed" -eq 3 ] || fail "le diff doit rester minimal (1 retrait, 2 ajouts) ; $changed lignes changees"
grep -q 'available = True' "$PATCHED" || fail "le contournement Polyfin (available = True) a disparu du fichier deploye"

# --- 5. La correspondance de piste ne doit pas non plus etre reconstruite par le
#        reconciliateur du depot (le plan est journalise).
reconciler="$APP/reconcile/ma_reconcile.py"
if [ -f "$reconciler" ] && grep -q 'audio_url' "$reconciler"; then
  fail "le reconciliateur reconstruit une url de flux authentifiee (audio_url) : la cle peut-etre journalisee"
fi

echo "MA_API_KEY_LEAK_TEST=PASS image=${version} url de correspondance sans jeton ; api_key/apiKey nettoyes des url de flux"
