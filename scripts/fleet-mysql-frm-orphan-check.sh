#!/usr/bin/env bash
# PLT-605 : diagnostic en lecture seule d'un .frm MySQL 5.7 reste dans un datadir 8.4.
# Orphelin = table presente dans le dictionnaire 8.4 ET fichier .frm present (8.4 ne le lit pas).
# Aucune suppression ; run_sql refuse toute requete non SELECT avant execution.
set -uo pipefail

usage() {
  cat <<'EOF'
Usage : bash scripts/fleet-mysql-frm-orphan-check.sh [options]
  --datadir DIR --socket PATH --host H --port P --user U --password-env NAME
  --database DB --table NAME --mysql-bin PATH --expect-version V
  (defauts : datadir /var/lib/mysql/data, socket /var/run/mysqld/mysqld.sock, user root,
   mot de passe MYSQL_ROOT_PASSWORD, schema fleet, table mdm_android_configuration_profiles,
   client mysql, version attendue 8.4)
Dans le conteneur MySQL de Fleet (identite operateur) :
  kubectl -n fleet exec -i fleet-mysql-fast-0 -- bash -s -- --datadir /var/lib/mysql/data \
    < scripts/fleet-mysql-frm-orphan-check.sh
Sortie : lignes KEY=value, `CHECK <id> PASS|FAIL`, puis
FLEET_MYSQL_FRM_ORPHAN_CHECK=PASS|FAIL|BLOCKED (code de retour 0, 1, 2).
EOF
}
say() { printf '%s\n' "$*"; }
check() { printf 'CHECK %s %s\n' "$1" "$2"; }
blocked() { say "blocked_reason=$1"; say "FLEET_MYSQL_FRM_ORPHAN_CHECK=BLOCKED"; exit 2; }
check_state() { # check_state <id> <valeur> <attendu>
  if [ "$2" = "$3" ]; then check "$1" PASS; else check "$1" FAIL; fi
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
  if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then usage; exit 0; fi
  [ "$#" -ge 2 ] || { echo "ERROR: $1 sans valeur" >&2; usage >&2; exit 2; }
  name="${1#--}"; name="${name//-/_}"
  case "$name" in
    datadir) datadir=$2 ;; socket) socket=$2 ;; host) host=$2 ;; port) port=$2 ;;
    user) user=$2 ;; password_env) password_env=$2 ;; database) database=$2 ;;
    table) table=$2 ;; mysql_bin) mysql_bin=$2 ;; expect_version) expect_version=$2 ;;
    *) echo "ERROR: option inconnue : $1" >&2; usage >&2; exit 2 ;;
  esac
  shift 2
done

[[ "$database" =~ ^[A-Za-z0-9_]+$ ]] || { echo "ERROR: schema '$database' invalide" >&2; exit 2; }
[[ "$table" =~ ^[A-Za-z0-9_]+$ ]] || { echo "ERROR: table '$table' invalide" >&2; exit 2; }
[[ "$expect_version" =~ ^[0-9]+\.[0-9]+$ ]] || { echo "ERROR: version '$expect_version' invalide" >&2; exit 2; }
command -v "$mysql_bin" >/dev/null 2>&1 || blocked "client_mysql_absent:$mysql_bin"
[ -d "$datadir" ] || blocked "datadir_absent:$datadir"
[ -r "$datadir" ] || blocked "datadir_illisible:$datadir"

password="${!password_env-}"
[ -n "$password" ] || blocked "mot_de_passe_absent:$password_env"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-frm-orphan.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
err_file="$tmp/mysql.err"
conn=(--user "$user")
if [ -n "$host" ]; then conn+=(--host "$host" --port "$port"); else conn+=(--socket "$socket"); fi

select_only() { # une seule instruction SELECT, sans ecriture de fichier
  case "$1" in
    *';'* | *\\* | *[[:space:]][Ii][Nn][Tt][Oo][[:space:]]*) return 1 ;;
    'SELECT '*) return 0 ;;
  esac
  return 1
}
# Les requetes envoyees et refusees sont notees dans des fichiers : run_sql tourne dans $(...),
# une variable modifiee ici serait perdue avec le sous-shell.
run_sql() { # run_sql STATEMENT : stdout = resultat, stderr = trace SQL
  local stmt=$1 out rc
  if ! select_only "$stmt"; then
    printf '%s\n' "$stmt" >>"$tmp/refused"
    printf 'sql_refused=%s\n' "$stmt" >&2
    return 1
  fi
  printf '%s\n' "$stmt" >>"$tmp/sent"
  printf 'sql=%s\n' "$stmt" >&2
  out="$(MYSQL_PWD="$password" "$mysql_bin" --no-defaults -N -B "${conn[@]}" -e "$stmt" 2>"$err_file")"
  rc=$?
  if [ "$rc" != 0 ]; then
    printf 'mysql_error=%s\n' "$(head -n 3 "$err_file" | tr '\n' ' ')" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

# 1. version du serveur : le regle du diagnostic vaut pour le dictionnaire 8.4
version_out="$(run_sql 'SELECT VERSION()')" || blocked "mysql_injoignable"
server_version="$(printf '%s' "$version_out" | head -n 1 | tr -d '\r')"
say "server_version=$server_version"
case "$server_version" in
  "$expect_version".*) ;;
  *) blocked "version_non_${expect_version//./_}" ;;
esac

# 2. dictionnaire 8.4 : la table existe-t-elle ?
table_out="$(run_sql "SELECT table_type, engine, create_time FROM information_schema.tables WHERE table_schema = '$database' AND table_name = '$table'")" \
  || blocked "mysql_lecture_dictionnaire_non"
dictionary_present=no
dictionary_type="" dictionary_engine="" dictionary_create_time=""
if [ -n "${table_out//[[:space:]]/}" ]; then
  dictionary_present=yes
  IFS=$'\t' read -r dictionary_type dictionary_engine dictionary_create_time <<<"$table_out"
fi

# 3. fichiers du datadir : le .frm herite existe-t-il ?
frm_files_before="$(find "$datadir" -type f -name '*.frm' 2>/dev/null | LC_ALL=C sort)"
frm_file="$datadir/$database/$table.frm"
frm_file_present=no
[ -f "$frm_file" ] && frm_file_present=yes
ibd_file="$datadir/$database/$table.ibd"
ibd_file_present=no
[ -f "$ibd_file" ] && ibd_file_present=yes

# 4. verdict : orphelin seulement si la table ET le fichier sont presents
frm_orphan=no
case "$dictionary_present/$frm_file_present" in
  yes/yes)
    frm_orphan=yes
    frm_orphan_reason="mysql_${expect_version//./_}_does_not_read_frm_files"
    verdict="table presente et fichier .frm present : .frm orphelin (MySQL $expect_version ne le lit pas)" ;;
  yes/no)
    frm_orphan_reason=fichier_frm_absent
    verdict="table presente, fichier .frm absent : aucun .frm orphelin confirme" ;;
  no/yes)
    frm_orphan_reason=table_absente
    verdict="table absente, fichier .frm present : aucun .frm orphelin confirme" ;;
  *)
    frm_orphan_reason=table_et_fichier_absents
    verdict="table absente et fichier .frm absent : aucun .frm orphelin confirme" ;;
esac
say "dictionary_table=$database.$table"
say "dictionary_table_present=$dictionary_present"
say "dictionary_table_type=$dictionary_type"
say "dictionary_table_engine=$dictionary_engine"
say "dictionary_table_create_time=$dictionary_create_time"
say "frm_file=$frm_file"
say "frm_file_present=$frm_file_present"
say "frm_orphan=$frm_orphan"
say "frm_orphan_reason=$frm_orphan_reason"
say "ibd_file_present=$ibd_file_present"

# 5. controles : requetes reellement envoyees et refusees, .frm inchanges
sql_sent=$(grep -c . "$tmp/sent")
mutations=$(grep -vc '^SELECT ' "$tmp/sent")
read_only=yes
if [ -s "$tmp/refused" ] || [ "$sql_sent" -eq 0 ] || [ "$mutations" -ne 0 ]; then read_only=no; fi
frm_files_after="$(find "$datadir" -type f -name '*.frm' 2>/dev/null | LC_ALL=C sort)"
frm_list_unchanged=yes
[ "$frm_files_before" = "$frm_files_after" ] || frm_list_unchanged=no

check "fleet_mysql_server_version_${expect_version//./_}" PASS
check_state fleet_mysql_dictionary_table "$dictionary_present" yes
check_state fleet_mysql_frm_file_present "$frm_file_present" yes
check_state fleet_mysql_frm_orphan "$frm_orphan" yes
check_state fleet_mysql_read_only "$read_only" yes
check_state fleet_mysql_frm_list_unchanged "$frm_list_unchanged" yes
say "sql_sent=$sql_sent"
say "read_only=$read_only"
say "mutations=$mutations"
say "resume=$database.$table, dictionnaire $expect_version : $verdict."

status=PASS
code=0
if [ "$dictionary_present" != yes ] || [ "$frm_orphan" != yes ] ||
  [ "$read_only" != yes ] || [ "$frm_list_unchanged" != yes ]; then
  status=FAIL
  code=1
fi
say "FLEET_MYSQL_FRM_ORPHAN_CHECK=$status"
exit "$code"
