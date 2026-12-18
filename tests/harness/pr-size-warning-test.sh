#!/usr/bin/env bash
# Contrat de scripts/pr-size-warning.sh : avertit au-dessus des seuils, sort toujours 0.
# Hors ligne : dépôt git jetable. Usage : bash tests/harness/pr-size-warning-test.sh
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$ROOT/scripts/pr-size-warning.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/pr-size-warning.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }

cd "$tmp"
git init -q . && git config user.email t@example.com && git config user.name t
echo base >base.txt && git add . && git commit -q -m base
base=$(git rev-parse HEAD)

seq 1 10 >small.txt && git add .
out=$(bash "$SCRIPT" "$base" 2>&1) && rc=0 || rc=$?
[ "$rc" = 0 ] && ok "petite PR : code 0" || ko "petite PR : code $rc"
case $out in WARN*) ko "petite PR : avertissement inattendu" ;; *) ok "petite PR : pas d'avertissement" ;; esac

seq 1 500 >big.txt && git add .
out=$(bash "$SCRIPT" "$base" 2>&1) && rc=0 || rc=$?
[ "$rc" = 0 ] && ok "PR de 500 lignes : code 0 (non bloquant)" || ko "PR de 500 lignes : code $rc"
case $out in *"WARN taille de PR"*"merge automatique"*) ok "PR de 500 lignes : avertissement" ;; *) ko "PR de 500 lignes : pas d'avertissement" ;; esac

out=$(PR_SIZE_HARD_LINES=100 bash "$SCRIPT" "$base" 2>&1) && rc=0 || rc=$?
[ "$rc" = 0 ] && ok "plafond dur : code 0" || ko "plafond dur : code $rc"
case $out in *"plafond dur"*) ok "plafond dur : message" ;; *) ko "plafond dur : pas de message" ;; esac

[ "$fails" = 0 ] && echo "PR_SIZE_WARNING_TEST=PASS" || { echo "PR_SIZE_WARNING_TEST=FAIL ($fails)" >&2; exit 1; }
