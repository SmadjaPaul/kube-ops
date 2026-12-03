#!/usr/bin/env bash
# PRD-158 : diagnostic de disponibilite Polyfin/Jellyfin de Music Assistant
# (scripts/ma-polyfin-availability.py). Hors ligne : fixtures synthetiques et faux serveur
# MA local, aucun cluster, aucun jeton reel. Le contrat statique verifie que le runbook
# Music Assistant ne cite plus le compteur global de pistes comme preuve.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
runbook="$repo_root/docs/runbooks/music-assistant-polyfin.md"
fail() { echo "MA_POLYFIN_AVAILABILITY_TEST=FAIL $*" >&2; exit 1; }

python3 -I "$repo_root/tests/harness/ma-polyfin-availability-test.py" || fail "tests du diagnostic"

grep -q 'music/item_by_uri' "$runbook" || fail "le runbook ne cite pas music/item_by_uri"
grep -q 'provider_mappings' "$runbook" || fail "le runbook ne cite pas provider_mappings"
grep -q 'scripts/ma-polyfin-availability.py' "$runbook" || fail "le runbook ne cite pas le script"
# Le compteur global de pistes n'est pas une preuve de disponibilite (PRD-97).
if grep -q 'music/tracks/count' "$runbook"; then fail "le runbook cite encore le compteur global de pistes"; fi

echo "MA_POLYFIN_AVAILABILITY_TEST=PASS fixtures=11 commandes live=2 lecture audio=0"
