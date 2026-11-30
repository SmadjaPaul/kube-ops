#!/usr/bin/env bash
# Contrat de la sauvegarde logique MySQL d'invoice-ninja (PLT-668).
# Hors ligne : faux mysqldump qui rejoue la decision de mysqldump 9.7
# (client/mysqldump.cc : do_flush_tables_read_lock est appele si
# opt_lock_all_tables || opt_source_data || (opt_single_transaction &&
# (flush_logs || server_with_gtids_and_opt_purge_not_off))) et le refus 1227
# du compte de sauvegarde, qui n'a que GRANT ALL ON ninja.*.
# Usage : bash tests/harness/invoice-backup-test.sh
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/invoice-backup-harness.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

backup_command="$(yq -r '.spec.jobTemplate.spec.template.spec.containers[0].command[2]' \
  "$repo_root/k8s/applications/business/invoice-ninja/backup-logical.yaml")"

printf '%s\n' "$backup_command" | bash -n
for expected in '--no-tablespaces' 'mysqladmin ping' 'test -w' '.mysql-latest.sql.tmp.$$'; do
  [[ "$backup_command" == *"$expected"* ]] || {
    printf 'ASSERTION_FAILED missing=%s\n' "$expected" >&2
    exit 1
  }
done

dump_command="$(awk '/^[[:space:]]*mysqldump / {capture=1} capture {print} capture && /ninja >/ {exit}' <<<"$backup_command")"
[[ "$dump_command" != *'--connect-timeout'* ]] || {
  echo 'ASSERTION_FAILED mysqldump has unsupported --connect-timeout option' >&2
  exit 1
}

# PLT-668 : sans --set-gtid-purged=OFF, mysqldump 9.7 verrouille les tables
# (FLUSH TABLES WITH READ LOCK) quand --single-transaction est employe sur un
# serveur GTID actif. Ce FLUSH exige un droit global RELOAD ou FLUSH_TABLES ;
# le compte de sauvegarde n'a que GRANT ALL ON ninja.* : le Job echoue en 1227.
# Le controle est d'abord comportemental (le faux mysqldump refuse), puis
# textuel sur l'option porteuse.

mkdir -p "$tmp/bin"
cat >"$tmp/bin/mysqladmin" <<'SH'
#!/usr/bin/env sh
exit 0
SH
# Faux mysqldump : rejoue la condition de flush de mysqldump 9.7
# (client/mysqldump.cc, do_flush_tables_read_lock). MySQL 9.7 a gtid_mode=ON
# par defaut, donc un serveur GTID actif et --set-gtid-purged != OFF (defaut
# AUTO)declenchent FLUSH /*!40101 LOCAL */ TABLES, refuse en 1227 au compte
# de sauvegarde (droit global RELOAD ou FLUSH_TABLES manquant).
cat >"$tmp/bin/mysqldump" <<'SH'
#!/usr/bin/env sh
single_transaction=0
source_data=0
lock_all_tables=0
flush_logs=0
set_gtid_purged=AUTO
for arg in "$@"; do
  case "$arg" in
    --single-transaction) single_transaction=1 ;;
    --source-data | --master-data) source_data=1 ;;
    --lock-all-tables) lock_all_tables=1 ;;
    --flush-logs) flush_logs=1 ;;
    --set-gtid-purged=*) set_gtid_purged="${arg#--set-gtid-purged=}" ;;
  esac
done
flush_required=0
if [ "$lock_all_tables" -eq 1 ]; then flush_required=1; fi
if [ "$source_data" -eq 1 ]; then flush_required=1; fi
if [ "$single_transaction" -eq 1 ]; then
  if [ "$flush_logs" -eq 1 ]; then flush_required=1; fi
  if [ "$set_gtid_purged" != "OFF" ]; then flush_required=1; fi
fi
if [ "$flush_required" -eq 1 ]; then
  printf '%s\n' "mysqldump: Couldn't execute 'FLUSH /*!40101 LOCAL */ TABLES': Access denied; you need (at least one of) the RELOAD or FLUSH_TABLES privilege(s) for this operation (1227)" >&2
  exit 2
fi
printf '%s\n' 'synthetic invoice-ninja schema'
SH
chmod +x "$tmp/bin/mysqladmin" "$tmp/bin/mysqldump"

# Controle negatif : le modele doit reproduire le refus observe dans le Job.
if PATH="$tmp/bin:$PATH" mysqldump --single-transaction --quick ninja >/dev/null 2>"$tmp/flush.err"; then
  echo 'ASSERTION_FAILED the mysqldump model does not reproduce the FLUSH denial' >&2
  exit 1
fi
grep -qF 'FLUSH /*!40101 LOCAL */ TABLES' "$tmp/flush.err" || {
  echo 'ASSERTION_FAILED the mysqldump model did not report the FLUSH refusal' >&2
  exit 1
}

portable_command="${backup_command//\/backup/$tmp/backup}"
if ! PATH="$tmp/bin:$PATH" /bin/sh -ec "$portable_command"; then
  echo 'ASSERTION_FAILED the logical backup command failed (mysqldump refused a FLUSH the backup user cannot do)' >&2
  exit 1
fi

[[ "$dump_command" == *'--set-gtid-purged=OFF'* ]] || {
  echo 'ASSERTION_FAILED mysqldump must not require the global FLUSH_TABLES privilege (--set-gtid-purged=OFF missing)' >&2
  exit 1
}

[[ "$(cat "$tmp/backup/logical-backups/mysql-latest.sql")" == 'synthetic invoice-ninja schema' ]] || {
  echo 'ASSERTION_FAILED backup artifact was not atomically published' >&2
  exit 1
}
if find "$tmp/backup/logical-backups" -name '.mysql-latest.sql.tmp.*' -print -quit | grep -q .; then
  echo 'ASSERTION_FAILED temporary backup artifact was not cleaned' >&2
  exit 1
fi

printf '%s\n' 'INVOICE_BACKUP_CONTRACT_TEST=PASS'
