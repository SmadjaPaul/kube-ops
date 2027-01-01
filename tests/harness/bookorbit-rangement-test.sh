#!/usr/bin/env bash
# PRD-124 : règles de rangement des nouveaux livres BookOrbit (k8s/applications/media/bookorbit/shelf/rangement.py).
# Hors cluster : règles seules, et contrôle que la simulation est l'option par défaut (aucune écriture).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
script=k8s/applications/media/bookorbit/shelf/rangement.py
fail() { echo "BOOKORBIT_RANGEMENT=FAIL $*" >&2; exit 1; }

grep -q 'DRY_RUN", "true"' "$script" || fail "simulation non par défaut"
grep -q 'value: "true"' k8s/applications/media/bookorbit/shelf-cronjob.yaml || fail "CronJob non en simulation"

python3 -I - "$script" <<'PY' || fail "règles de rayon"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("r", sys.argv[1])
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
cases = [
    ("Akira, tome 1", ["Manga"], "rayon-mangas"),
    ("The Rising of the Shield Hero Volume 05", ["Light Novel", "Manga", "Fantasy"], "rayon-sf-fantasy"),
    ("Fondation et Empire", ["Science Fiction"], "rayon-sf-fantasy"),
    ("Robust Python", [], "rayon-informatique"),
    ("The 4-Hour Chef", ["Cooking", "Cookbooks"], "rayon-cuisine"),
    ("Rich Dad, Poor Dad", ["Business", "Economics"], "rayon-economie"),
    ("The Subtle Art", ["Self Help"], "rayon-dev-perso"),
    ("Permanent Record", ["Biographies & Memoirs", "Politics"], "rayon-essais"),
    ("Beloved", ["Classics", "Fiction"], "rayon-romans"),
    ("Culture Générale POUR LES NULS", ["Reference"], "rayon-education"),
    ("Livre sans genre", [], None),
    ("Soft", ["Softball"], None),
    ("Pièce", ["SF"], "rayon-sf-fantasy"),
]
bad = [(t, g, e, r.choose_shelf(t, g)) for t, g, e in cases if r.choose_shelf(t, g) != e]
if bad:
    print("ECARTS", bad, file=sys.stderr)
    sys.exit(1)
PY
echo "BOOKORBIT_RANGEMENT=PASS (regles hors cluster ; simulation par defaut)"
