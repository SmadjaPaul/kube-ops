#!/usr/bin/env bash
# PLT-605 : contrat du diagnostic en lecture seule du .frm MySQL 8.4 de Fleet.
#
# Le test construit une instance 8.4 représentative (client mysql simule qui repond
# comme un serveur 8.4.13 + datadir 8.4 avec le .frm herite de 5.7) et verifie que
# le diagnostic :
# - indique que la table existe dans le dictionnaire 8.4 ;
# - indique que le fichier .frm est orphelin ;
# - n execute aucune commande de mutation (SELECT seulement, datadir intact) ;
# - n affiche jamais le mot de passe ;
# - refuse (FAIL/BLOCKED) quand les faits ne sont pas ceux attendus.
#
# Aucune ecriture dans le depot, aucun port fixe, mktemp uniquement.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/fleet-mysql-frm-orphan-check.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-frm-orphan-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "ERROR: $*" >&2; exit 1; }

[[ -f "$script" ]] || fail "diagnostic absent : $script"
bash -n "$script" || fail "syntaxe invalide : $script"
[[ -x "$script" ]] || fail "diagnostic non executable : $script"

# --- instance 8.4 representative ---------------------------------------------
# Client mysql simule : repond comme un serveur 8.4.13 et journalise chaque
# requete recue (le test verifie ensuite que ce sont toutes des SELECT).
mkdir -p "$tmp/bin"
cat >"$tmp/bin/mysql" <<'SH'
#!/usr/bin/env bash
# Faux client mysql : repond comme un serveur MySQL 8.4.13 et journalise le SQL.
sql=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -e) sql=${2-}; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "$sql" >>"${FLEET_FAKE_MYSQL_LOG:-/dev/null}"
[ "${FLEET_FAKE_MYSQL_FAIL:-0}" = 1 ] && {
  echo "ERROR 1045 (28000): access denied" >&2
  exit 1
}
case "$sql" in
  *VERSION\(\)*) echo "${FLEET_FAKE_MYSQL_VERSION:-8.4.13}" ;;
  *information_schema.tables*)
    [ "${FLEET_FAKE_MYSQL_NO_TABLE:-0}" = 1 ] ||
      printf 'BASE TABLE\tInnoDB\t2026-02-11 09:12:44\n' ;;
  *) echo "unexpected sql: $sql" >&2; exit 1 ;;
esac
SH
chmod +x "$tmp/bin/mysql"

# Datadir 8.4 representatif : la table vit dans son .ibd ; le .frm est l heritage
# 5.7 qui bloque la conversion vers 9.7.4.
make_datadir() { # make_datadir DIR [avec_frm]
  local dir=$1
  mkdir -p "$dir/fleet" "$dir/performance_schema" "$dir/sys"
  : >"$dir/ibdata1"
  : >"$dir/mysql.ibd"
  : >"$dir/undo_001"
  : >"$dir/fleet/users.ibd"
  : >"$dir/fleet/mdm_android_configuration_profiles.ibd"
  if [ "${2-}" = avec_frm ]; then
    : >"$dir/fleet/mdm_android_configuration_profiles.frm"
  fi
}

secret='valeur-de-test-4f2b-non-secrete'
out=""
rc=0
run_check() { # run_check [args...] : remplit $out et $rc
  set +e
  out="$(FLEET_FAKE_MYSQL_LOG="$tmp/sql.log" MYSQL_PWD="$secret" \
    bash "$script" --mysql-bin "$tmp/bin/mysql" --password-env MYSQL_PWD "$@" 2>&1)"
  rc=$?
  set -e
}

assert_line() { # assert_line <ligne attendue>
  grep -qxF -- "$1" <<<"$out" || fail "ligne absente : $1 (sortie : $(tr '\n' '|' <<<"$out"))"
}

# --- 1. instance 8.4 representative : table presente, .frm orphelin ------------
make_datadir "$tmp/datadir" avec_frm
before_frm="$(cd "$tmp/datadir" && find . -type f -name '*.frm' | LC_ALL=C sort)"
run_check --datadir "$tmp/datadir"
[[ "$rc" == 0 ]] || fail "code de retour $rc (attendu 0) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=PASS"
assert_line "server_version=8.4.13"
assert_line "dictionary_table=fleet.mdm_android_configuration_profiles"
assert_line "dictionary_table_present=yes"
assert_line "dictionary_table_engine=InnoDB"
assert_line "frm_file_present=yes"
assert_line "frm_orphan=yes"
assert_line "frm_orphan_reason=mysql_8_4_does_not_read_frm_files"
assert_line "ibd_file_present=yes"
assert_line "mutations=0"
assert_line "CHECK fleet_mysql_dictionary_table PASS"
assert_line "CHECK fleet_mysql_frm_orphan PASS"
assert_line "CHECK fleet_mysql_read_only PASS"
grep -q 'mdm_android_configuration_profiles.frm' <<<"$out" || fail "chemin du .frm absent de la sortie"

# Le mot de passe ne doit jamais etre affiche.
if grep -qF -- "$secret" <<<"$out"; then
  fail "le mot de passe apparait dans la sortie"
fi

# Toutes les requetes envoyees au serveur sont des SELECT : aucune mutation.
[[ -s "$tmp/sql.log" ]] || fail "aucune requete journalisee"
while IFS= read -r stmt; do
  [[ "$stmt" == SELECT\ * ]] || fail "requete non SELECT : $stmt"
done <"$tmp/sql.log"

# Le datadir n'a pas bouge : le .frm est toujours la, rien n'a ete ajoute.
after_frm="$(cd "$tmp/datadir" && find . -type f -name '*.frm' | LC_ALL=C sort)"
[[ "$before_frm" == "$after_frm" ]] || fail "la liste des .frm a change ($before_frm -> $after_frm)"
[[ -f "$tmp/datadir/fleet/mdm_android_configuration_profiles.frm" ]] || fail "le .frm a ete supprime"

# --- 2. table absente du dictionnaire 8.4 ------------------------------------
rm -f "$tmp/sql.log"
export FLEET_FAKE_MYSQL_NO_TABLE=1
run_check --datadir "$tmp/datadir"
unset FLEET_FAKE_MYSQL_NO_TABLE
[[ "$rc" == 1 ]] || fail "code de retour $rc (attendu 1) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=FAIL"
assert_line "dictionary_table_present=no"
assert_line "CHECK fleet_mysql_dictionary_table FAIL"

# --- 3. aucun .frm dans le datadir -------------------------------------------
make_datadir "$tmp/datadir-sans-frm"
rm -f "$tmp/sql.log"
run_check --datadir "$tmp/datadir-sans-frm"
[[ "$rc" == 1 ]] || fail "code de retour $rc (attendu 1) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=FAIL"
assert_line "frm_file_present=no"
assert_line "frm_orphan=no"
assert_line "CHECK fleet_mysql_frm_file_present FAIL"

# --- 4. serveur injoignable : BLOCKED, pas FAIL -------------------------------
rm -f "$tmp/sql.log"
export FLEET_FAKE_MYSQL_FAIL=1
run_check --datadir "$tmp/datadir"
unset FLEET_FAKE_MYSQL_FAIL
[[ "$rc" == 2 ]] || fail "code de retour $rc (attendu 2) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=BLOCKED"

# --- 5. version differente de 8.4 : le regle du diagnostic ne s'applique pas ---
rm -f "$tmp/sql.log"
export FLEET_FAKE_MYSQL_VERSION=9.7.4
run_check --datadir "$tmp/datadir"
unset FLEET_FAKE_MYSQL_VERSION
[[ "$rc" == 2 ]] || fail "code de retour $rc (attendu 2) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=BLOCKED"
assert_line "server_version=9.7.4"

# --- 6. datadir absent : BLOCKED ---------------------------------------------
rm -f "$tmp/sql.log"
run_check --datadir "$tmp/inexistant"
[[ "$rc" == 2 ]] || fail "code de retour $rc (attendu 2) : $(tr '\n' '|' <<<"$out")"
assert_line "FLEET_MYSQL_FRM_ORPHAN_CHECK=BLOCKED"

# --- 7. contrat statique : aucune commande de mutation dans le script ---------
# Seul le nettoyage du repertoire temporaire du diagnostic est admis.
code="$(sed 's/#.*$//' "$script" | grep -vE "trap 'rm -rf \"\\\$tmp\"' EXIT")"
if grep -nE '\b(DROP|DELETE|TRUNCATE|ALTER|UPDATE|INSERT|REPLACE|CREATE|RENAME|REPAIR|FLUSH|GRANT|REVOKE|SHUTDOWN)\b' <<<"$code" >"$tmp/mutations.txt"; then
  fail "verbe SQL de mutation dans le script : $(tr '\n' ' ' <"$tmp/mutations.txt")"
fi
if grep -nE '\b(rm|mv|dd|shred|chmod|chown|mkfs|tar|unzip)\b' <<<"$code" >"$tmp/shell.txt"; then
  fail "commande shell de mutation dans le script : $(tr '\n' ' ' <"$tmp/shell.txt")"
fi
if grep -nE 'mysqladmin|my\.cnf|--defaults-file' <<<"$code" >"$tmp/admin.txt"; then
  fail "commande d administration MySQL dans le script : $(tr '\n' ' ' <"$tmp/admin.txt")"
fi

echo "FLEET_MYSQL_FRM_ORPHAN_CHECK_CONTRACT=PASS"
