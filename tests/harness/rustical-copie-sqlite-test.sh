#!/usr/bin/env bash
# PRD-232 : le hook de sauvegarde de l'agenda ne laisse aucun fichier partiel et garde la
# dernière bonne copie en cas d'échec ; la restauration la remet en place sans rien supprimer.
set -euo pipefail
cd "$(dirname "$0")/../.."
pilote=k8s/applications/platform/rustical-pilot
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/sql.py" <<'PY'
import sqlite3
import sys

connexion = sqlite3.connect(sys.argv[1])
connexion.executescript(sys.argv[2])
connexion.commit()
PY
sql() { python3 "$tmp/sql.py" "$tmp/db.sqlite3" "$1"; }
hook() { RUSTICAL_DONNEES="$tmp" python3 "$pilote/copie-sqlite.py" >/dev/null 2>&1; }
restaurer() { RUSTICAL_DONNEES="$tmp" python3 "$pilote/restaurer-sqlite.py" >/dev/null 2>&1; }
fail() { echo "RUSTICAL_COPIE_SQLITE_TEST=FAIL $1"; exit 1; }
sans_partiel() { [[ -z "$(find "$tmp" -name '*.partiel*')" ]] || fail "partiel laissé après $1"; }

if hook; then fail "base absente acceptée"; fi
[[ ! -e "$tmp/db.sqlite3" ]] || fail "base vide créée"
sans_partiel "base absente"

sql "pragma journal_mode=wal; create table t (n integer check (n > 0)); insert into t values (1);"
hook || fail "copie refusée"
sans_partiel "succès"
cp "$tmp/sauvegarde/db.sqlite3" "$tmp/bonne"

sql "pragma ignore_check_constraints=on; insert into t values (-1);"
: >"$tmp/sauvegarde/db.sqlite3.partiel-journal" # reste d'un essai interrompu
if hook; then fail "base en échec d'intégrité acceptée"; fi
sans_partiel "échec d'intégrité"
cmp -s "$tmp/bonne" "$tmp/sauvegarde/db.sqlite3" || fail "bonne copie écrasée"

# Refus : la base en place reste intacte, sans reste ni dossier de mise de côté.
cp "$tmp/db.sqlite3" "$tmp/en-place"
intacte() {
  cmp -s "$tmp/en-place" "$tmp/db.sqlite3" || fail "base modifiée après $1"
  [[ -z "$(find "$tmp" -name '*.restauration' -o -name 'avant-restauration-*')" ]] || fail "reste après $1"
}
: >"$tmp/sauvegarde/db.sqlite3"
if restaurer; then fail "copie vide acceptée"; fi
intacte "copie vide"
printf 'pas une base sqlite, mais assez long pour etre lu comme une page abimee\n' >"$tmp/sauvegarde/db.sqlite3"
if restaurer; then fail "copie corrompue acceptée"; fi
intacte "copie corrompue"
cp "$tmp/bonne" "$tmp/sauvegarde/db.sqlite3"
cat >"$tmp/disque-plein.py" <<'PY'
import errno
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("restaurer", sys.argv[1])
restaurer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(restaurer)


def plein(source, cible):
    cible.write(source.read(100))
    raise OSError(errno.ENOSPC, "disque plein simule")


restaurer.shutil.copyfileobj = plein
restaurer.main()
PY
if RUSTICAL_DONNEES="$tmp" python3 "$tmp/disque-plein.py" "$pilote/restaurer-sqlite.py" >/dev/null 2>&1; then fail "disque plein ignoré"; fi
intacte "disque plein"

restaurer || fail "restauration"
cmp -s "$tmp/bonne" "$tmp/db.sqlite3" || fail "base non remplacée"
[[ -n "$(find "$tmp" -path '*avant-restauration-*/db.sqlite3')" ]] || fail "anciens fichiers perdus"

echo "RUSTICAL_COPIE_SQLITE_TEST=PASS"
