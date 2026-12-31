set -eu
seed="${ASSISTANT_KEY_SEED:-}"
[ "${#seed}" -ge 32 ] || { echo "graine absente ou trop courte : rien n'est écrit" >&2; exit 1; }
exec psql -X -q -v VERBOSITY=terse -f /script/provision.sql
