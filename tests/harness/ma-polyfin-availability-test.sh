#!/usr/bin/env bash
# PRD-158 : diagnostic de disponibilite Polyfin/Jellyfin de Music Assistant
# (scripts/ma-polyfin-availability.py). Hors ligne : fixtures synthetiques et faux serveur MA
# local, aucun cluster, aucun jeton reel ; le runbook ne cite plus le compteur global.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
runbook="$repo_root/docs/runbooks/music-assistant-polyfin.md"
fail() { echo "MA_POLYFIN_AVAILABILITY_TEST=FAIL $*" >&2; exit 1; }

python3 -I "$repo_root/tests/harness/ma-polyfin-availability-test.py" || fail "tests du diagnostic"
for needle in 'music/item_by_uri' 'provider_mappings' '--instance' 'scripts/ma-polyfin-availability.py'; do
  grep -q -- "$needle" "$runbook" || fail "le runbook ne cite pas $needle"
done
# Le compteur global de pistes n'est pas une preuve de disponibilite (PRD-97).
if grep -q 'music/tracks/count' "$runbook"; then fail "le runbook cite encore le compteur global de pistes"; fi

echo "MA_POLYFIN_AVAILABILITY_TEST=PASS fixtures=13 commandes live=5 lecture audio=0"
