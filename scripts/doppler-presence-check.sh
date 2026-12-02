#!/usr/bin/env bash
# PRD-146 : controle de presence des cles Doppler d'une cartographie (La Suite).
# Ne lit jamais une valeur : le controle passe par `scripts/doppler-safe.sh names`, qui ne
# demande a Doppler que la liste des noms (`doppler secrets --only-names --json`).
# Usage : bash scripts/doppler-presence-check.sh [--map FICHIER] [--project P] [--config C]
#   --map      cartographie Markdown (tableau `| CLE | ... |`) ; defaut
#              docs/operations/lasuite-secrets.md
#   --project  projet Doppler (defaut infrastructure), --config configuration (defaut prd)
# Sortie : PRESENT <CLE> ou ABSENT <CLE> par cle, puis PRESENCE=PASS|FAIL avec
# present=, absent= et total=. Codes : 0 toutes presentes, 1 au moins une absente,
# 2 cartographie illisible ou Doppler injoignable.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MAP="$HERE/../docs/operations/lasuite-secrets.md"
PROJECT=infrastructure
CONFIG=prd

die() { echo "doppler-presence-check: $*" >&2; exit 2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --map)     [ "$#" -ge 2 ] || die "--map sans valeur"; MAP=$2; shift 2 ;;
    --project) [ "$#" -ge 2 ] || die "--project sans valeur"; PROJECT=$2; shift 2 ;;
    --config)  [ "$#" -ge 2 ] || die "--config sans valeur"; CONFIG=$2; shift 2 ;;
    *) die "option inconnue : $1" ;;
  esac
done

[ -f "$MAP" ] || die "cartographie introuvable : $MAP"
# shellcheck disable=SC2016 # le motif contient des backticks literaux
keys=$(grep -oE '^\| `[A-Z0-9_]+`' "$MAP" | sed 's/^| `//; s/`$//' | LC_ALL=C sort -u)
[ -n "$keys" ] || die "cartographie sans cle : $MAP"

names=$(bash "$HERE/doppler-safe.sh" names -p "$PROJECT" -c "$CONFIG") ||
  die "lecture des noms Doppler impossible (auth Doppler ?)"
[ -n "$names" ] || die "liste de noms Doppler vide"

present=0
absent=0
while read -r key; do
  [ -n "$key" ] || continue
  if grep -qxF "$key" <<<"$names"; then
    echo "PRESENT $key"
    present=$((present + 1))
  else
    echo "ABSENT $key"
    absent=$((absent + 1))
  fi
done <<<"$keys"

total=$((present + absent))
if [ "$absent" -eq 0 ]; then
  echo "PRESENCE=PASS present=$present absent=0 total=$total"
  exit 0
fi
echo "PRESENCE=FAIL present=$present absent=$absent total=$total"
exit 1
