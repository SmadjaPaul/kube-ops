#!/usr/bin/env bash
# PLT-1185 : essai d'Orilue par l'agent, etape 4 de docs/operations/orilue-mcp.md. Pour un agent admin sous mandat.
#   cd homelab-infra && ORILUE=<clone d'Orilue> PYTHON=<python avec psycopg> bash ../kube-ops/scripts/orilue-essai.sh GESTE
# GESTE : membres | fictive | nettoyer | paul-montrer | paul-ouvrir | paul-couper
# Identites et jeton restent dans un dossier temporaire aux droits 700, supprime a la sortie ; rien n'en est affiche.
set -euo pipefail
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

authentik() { # mot pour orilue-sujet.py
  just kubectl -n auth exec -i deploy/authentik-worker -- ak shell -c "$(cat "$HERE/orilue-sujet.py")" <<<"$1" 2>"$WORK/erreurs" ||
    { grep -v '^{' "$WORK/erreurs" >&2; return 1; }  # le reste est le journal de demarrage
}
identites() { # mot ; remplit $WORK/space et $WORK/jeton
  authentik "$1" >"$WORK/tout"
  grep '^ORILUE_SPACE_' "$WORK/tout" >"$WORK/space"
  sed -n 's/^ORILUE_JETON=//p' "$WORK/tout" >"$WORK/jeton"
  [ "$(wc -l <"$WORK/space")" -eq 5 ]
}
espace() ( # arguments de person_space.py
  set -a
  # shellcheck source=/dev/null
  . "$WORK/space"
  exec "$PYTHON" "$ORILUE/scripts/person_space.py" "$@"
)
outils() { # parcours | coupure
  just kubectl -n orilue exec -i deploy/orilue-mcp -- python -I -c "$(cat "$HERE/orilue-mcp-essai.py")" "$1" <"$WORK/jeton"
}
base() { just kubectl -n databases exec -i svc/pg-shared-homelab-rw -c postgres -- psql -U postgres -d orilue -X -qAt -v ON_ERROR_STOP=1 "$@" -f -; }
# Une extension qui garde le texte SQL garderait les identites (docs/runbooks/open-space.md d'Orilue).
journaux() {
  local kept
  kept="$(base <<<"SELECT name FROM pg_settings WHERE name LIKE 'pg_stat_statements.%' OR name LIKE 'pgaudit.%' LIMIT 1;")"
  [ -z "$kept" ] || { echo "ARRET : $kept est actif, regler d'abord qui lit ces journaux" >&2; exit 1; }
}
nettoyer() { # l'espace de la personne fictive, et lui seul ; sans effet s'il n'existe pas
  identites fictive
  espace close --apply
  local subject person
  subject="$(sed -n 's/^ORILUE_SPACE_AGENT_SUBJECT=//p' "$WORK/space")"
  person="$(base <<<"SELECT principal_id FROM orilue.external_identity WHERE subject = '$subject' AND issuer LIKE '%/orilue-agent/';")"
  if [ -n "$person" ]; then
    base -v person="$person" <"$ORILUE/scripts/erase_person.sql"
    base -v person="$person" -v apply=1 <"$ORILUE/scripts/erase_person.sql"
  fi
  espace close | grep -x 'space: none' >/dev/null
  echo "ORILUE_NETTOYAGE=PASS"
}

case "${1:-}" in membres | "") ;; *) : "${ORILUE:?chemin du clone Orilue}" "${PYTHON:?python avec psycopg}" ;; esac
case "${1:-}" in
  membres) authentik membres | grep '^MEMBRE' ;;
  nettoyer) nettoyer ;;
  fictive)
    journaux
    identites fictive
    trap 'rm -rf "$WORK"; bash "$HERE/orilue-essai.sh" nettoyer || { echo "ORILUE_NETTOYAGE=FAIL : relancer le geste nettoyer" >&2; exit 1; }' EXIT
    espace open --rights "context.read direction.write" --days 1
    espace open --rights "context.read direction.write" --days 1 --apply
    outils parcours
    outils coupure >"$WORK/coupure" &
    for _ in $(seq 30); do grep -q '^PRET' "$WORK/coupure" 2>/dev/null && break; sleep 1; done
    espace close --apply
    wait $! || { cat "$WORK/coupure"; exit 1; }
    cat "$WORK/coupure"
    base <<<"SELECT 'REVOQUE=' || to_char(max(revoked_at) AT TIME ZONE 'UTC', 'HH24:MI:SS.MS') || ' UTC' FROM orilue.agent_delegation;"
    ;;
  paul-montrer) journaux; identites paul; espace open --rights "context.read direction.write" --days 90 ;;
  paul-ouvrir) journaux; identites paul; espace open --rights "context.read direction.write" --days 90 --apply ;;
  paul-couper) identites paul; espace close --apply ;;
  *) sed -n '2,5p' "$0"; exit 2 ;;
esac
