#!/usr/bin/env bash
# PLT-605 : diagnostic en lecture seule du caractere orphelin d'un fichier .frm MySQL 8.4.
#
# Contexte : Fleet est revenu a MySQL 8.4.13 ; un fichier .frm herite de MySQL 5.7
# (fleet/mdm_android_configuration_profiles.frm) bloque la conversion du datadir
# vers 9.7.4. Ce diagnostic etablit deux faits sur une instance 8.4 :
#   1. la table `mdm_android_configuration_profiles` existe dans le dictionnaire 8.4 ;
#   2. le fichier .frm present dans le datadir est orphelin : MySQL 8.4 ne lit plus
#      les .frm (la definition fait foi dans le dictionnaire transactionnel), le
#      serveur n'utilise donc pas ce fichier.
# Ce diagnostic ne supprime rien et ne modifie pas l'image : la suppression du .frm
# est un lot separe, decide par Paul (Safety : une copie verifiee avant toute
# suppression, et la donnee n'est jamais l'unique copie).
#
# Lecture seule stricte : deux SELECT (information_schema), une lecture de fichiers
# (find) sur le datadir, aucune ecriture, aucun verbe SQL de mutation, aucune
# commande shell de mutation. Le mot de passe est lu dans une variable
# d'environnement (--password-env) et n'est jamais affiche ni journalise.
#
# Usage :
#   bash scripts/fleet-mysql-frm-orphan-check.sh [options]
#     --datadir DIR        datadir MySQL inspecte (defaut /var/lib/mysql/data)
#     --socket PATH        socket du serveur local (defaut /var/run/mysqld/mysqld.sock)
#     --host H --port P    serveur TCP ; par defaut le socket local est utilise
#     --user U             utilisateur MySQL (defaut root)
#     --password-env NAME  variable d'environnement du mot de passe
#                           (defaut MYSQL_ROOT_PASSWORD)
#     --database DB        schema inspecte (defaut fleet)
#     --table NAME         table inspectee
#                           (defaut mdm_android_configuration_profiles)
#     --mysql-bin PATH     client mysql (defaut mysql)
#     --expect-version V   version mineure attendue (defaut 8.4)
#
# Exemple, dans le conteneur MySQL de Fleet (identite operateur) :
#   kubectl -n fleet exec -i fleet-mysql-fast-0 -- bash -s -- --datadir /var/lib/mysql/data \
#     < scripts/fleet-mysql-frm-orphan-check.sh
#
# Sortie : lignes KEY=value, une ligne `CHECK <id> PASS|FAIL` par fait, puis
#   FLEET_MYSQL_FRM_ORPHAN_CHECK=PASS|FAIL|BLOCKED
# PASS : la table existe dans le dictionnaire 8.4 et le .frm est orphelin (faits
#        etablis) ; FAIL : le diagnostic a tourne mais les faits ne sont pas ceux
#        attendus ; BLOCKED : l'environnement a empeche le diagnostic.
# Code de retour : 0 PASS, 1 FAIL, 2 usage ou environnement bloquant.
set -uo pipefail

usage() {
  sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed -e 's/^# \{0,1\}//' -e '/^set -uo/d'
}

say() { printf '%s\n' "$*"; }
check() { printf 'CHECK %s %s\n' "$1" "$2"; }

blocked() { # blocked <raison> : l'environnement a empeche le diagnostic
  say "blocked_reason=$1"
  say "FLEET_MYSQL_FRM_ORPHAN_CHECK=BLOCKED"
  exit 2
}

datadir=/var/lib/mysql/data
socket=/var/run/mysqld/mysqld.sock
host=""
port=3306
user=root
password_env=MYSQL_ROOT_PASSWORD
database=fleet
table=mdm_android_configuration_profiles
mysql_bin=mysql
expect_version=8.4

while [ "$#" -gt 0 ]; do
  case "$1" in
    --datadir | --socket | --host | --port | --user | --password-env | --database | --table | --mysql-bin | --expect-version)
      [ "$#" -ge 2 ] || { echo "ERROR: $1 sans valeur" >&2; usage >&2; exit 2; }
      case "$1" in
        --datadir) datadir=$2 ;;
        --socket) socket=$2 ;;
        --host) host=$2 ;;
        --port) port=$2 ;;
        --user) user=$2 ;;
        --password-env) password_env=$2 ;;
        --database) database=$2 ;;
        --table) table=$2 ;;
        --mysql-bin) mysql_bin=$2 ;;
        --expect-version) expect_version=$2 ;;
      esac
      shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "ERROR: option inconnue : $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$database" ] && [ -n "$table" ] || { echo "ERROR: schema et table obligatoires" >&2; exit 2; }
[[ "$database" =~ ^[A-Za-z0-9_]+$ ]] || { echo "ERROR: schema '$database' invalide" >&2; exit 2; }
[[ "$table" =~ ^[A-Za-z0-9_]+$ ]] || { echo "ERROR: table '$table' invalide" >&2; exit 2; }
[[ "$expect_version" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "ERROR: version attendue '$expect_version' invalide" >&2; exit 2; }

command -v "$mysql_bin" >/dev/null 2>&1 || blocked "client_mysql_absent:$mysql_bin"
[ -d "$datadir" ] || blocked "datadir_absent:$datadir"
[ -r "$datadir" ] || blocked "datadir_illisible:$datadir"

password="${!password_env-}"
[ -n "$password" ] || blocked "mot_de_passe_absent:$password_env"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-frm-orphan.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
err_file="$tmp/mysql.err"

if [ -n "$host" ]; then
  conn=(--host "$host" --port "$port" --user "$user")
else
  conn=(--socket "$socket" --user "$user")
fi

sql_statements=()
run_sql() { # run_sql STATEMENT : stdout = resultat, stderr = trace SQL
  local stmt=$1 out rc
  sql_statements+=("$stmt")
  printf 'sql=%s\n' "$stmt" >&2
  out="$(MYSQL_PWD="$password" "$mysql_bin" --no-defaults -N -B "${conn[@]}" -e "$stmt" 2>"$err_file")"
  rc=$?
  if [ "$rc" != 0 ]; then
    printf 'mysql_error=%s\n' "$(head -n 3 "$err_file" | tr '\n' ' ')" >&2
    return 1
  fi
  printf '%s\n' "$out"
  return 0
}

# --- 1. version du serveur : le regle du diagnostic vaut pour le dictionnaire 8.4
version_out="$(run_sql 'SELECT VERSION()')" || blocked "mysql_injoignable"
server_version="$(printf '%s' "$version_out" | head -n 1 | tr -d '\r')"
say "server_version=$server_version"
case "$server_version" in
  "$expect_version".*) ;;
  *) blocked "version_non_${expect_version//./_}" ;;
esac

# --- 2. dictionnaire 8.4 : la table existe-t-elle ?
table_out="$(run_sql "SELECT table_type, engine, create_time FROM information_schema.tables WHERE table_schema = '$database' AND table_name = '$table'")" \
  || blocked "mysql_lecture_dictionnaire_non"
dictionary_present=no
dictionary_type=""
dictionary_engine=""
dictionary_create_time=""
if [ -n "${table_out//[[:space:]]/}" ]; then
  dictionary_present=yes
  IFS=$'\t' read -r dictionary_type dictionary_engine dictionary_create_time <<<"$table_out"
fi

# --- 3. fichiers du datadir : le .frm herite existe-t-il ?
frm_files_before="$(find "$datadir" -type f -name '*.frm' 2>/dev/null | LC_ALL=C sort)"
frm_file="$datadir/$database/$table.frm"
frm_file_present=no
[ -f "$frm_file" ] && frm_file_present=yes
ibd_file="$datadir/$database/$table.ibd"
ibd_file_present=no
[ -f "$ibd_file" ] && ibd_file_present=yes

# --- 4. verdict : le .frm est orphelin (8.4 ne lit pas les .frm)
frm_orphan=no
frm_orphan_reason=""
if [ "$frm_file_present" = yes ]; then
  frm_orphan=yes
  frm_orphan_reason="mysql_${expect_version//./_}_does_not_read_frm_files"
fi

say "dictionary_table=$database.$table"
say "dictionary_table_present=$dictionary_present"
say "dictionary_table_type=$dictionary_type"
say "dictionary_table_engine=$dictionary_engine"
say "dictionary_table_create_time=$dictionary_create_time"
say "frm_file=$frm_file"
say "frm_file_present=$frm_file_present"
say "frm_orphan=$frm_orphan"
say "frm_orphan_reason=$frm_orphan_reason"
say "ibd_file=$ibd_file"
say "ibd_file_present=$ibd_file_present"

# --- 5. controles : seul du SELECT, .frm inchanges pendant le diagnostic
read_only=yes
mutations=0
for stmt in "${sql_statements[@]}"; do
  case "$stmt" in
    SELECT\ *) ;;
    *) read_only=no; mutations=$((mutations + 1)) ;;
  esac
done
frm_files_after="$(find "$datadir" -type f -name '*.frm' 2>/dev/null | LC_ALL=C sort)"
frm_list_unchanged=yes
[ "$frm_files_before" = "$frm_files_after" ] || frm_list_unchanged=no

check "fleet_mysql_server_version_${expect_version//./_}" PASS
if [ "$dictionary_present" = yes ]; then
  check fleet_mysql_dictionary_table PASS
else
  check fleet_mysql_dictionary_table FAIL
fi
if [ "$frm_file_present" = yes ]; then
  check fleet_mysql_frm_file_present PASS
else
  check fleet_mysql_frm_file_present FAIL
fi
if [ "$frm_orphan" = yes ]; then
  check fleet_mysql_frm_orphan PASS
else
  check fleet_mysql_frm_orphan FAIL
fi
if [ "$read_only" = yes ]; then
  check fleet_mysql_read_only PASS
else
  check fleet_mysql_read_only FAIL
fi
if [ "$frm_list_unchanged" = yes ]; then
  check fleet_mysql_frm_list_unchanged PASS
else
  check fleet_mysql_frm_list_unchanged FAIL
fi

say "mutations=$mutations"
if [ "$dictionary_present" = yes ]; then
  say "resume=la table $database.$table existe dans le dictionnaire $expect_version ; le fichier .frm est orphelin (MySQL $expect_version ne lit pas les .frm, la definition fait foi dans le dictionnaire) ; aucune commande de mutation executee."
else
  say "resume=la table $database.$table est absente du dictionnaire $expect_version ; aucun .frm orphelin confirme ; aucune commande de mutation executee."
fi

status=PASS
code=0
if [ "$dictionary_present" != yes ] || [ "$frm_orphan" != yes ] ||
  [ "$read_only" != yes ] || [ "$frm_list_unchanged" != yes ]; then
  status=FAIL
  code=1
fi
say "FLEET_MYSQL_FRM_ORPHAN_CHECK=$status"
exit "$code"
