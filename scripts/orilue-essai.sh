#!/usr/bin/env bash
# PLT-1185, PLT-1207 : essais d'Orilue par l'agent, etapes 4 et 5 de docs/operations/orilue-mcp.md. Pour un agent admin sous mandat.
#   cd homelab-infra && ORILUE=<clone d'Orilue> PYTHON=<python avec psycopg> bash ../kube-ops/scripts/orilue-essai.sh GESTE
# GESTE : membres | fictive | deux [family] | nettoyer | paul-lecture | paul-montrer | paul-ouvrir | paul-couper
#         proches-montrer N | proches-ouvrir N | proches-fermer | personne-couper COMPTE | personne-rouvrir COMPTE
# Identites et jeton restent dans un dossier temporaire aux droits 700, supprime a la sortie ; rien n'en est affiche.
set -euo pipefail
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
EMETTEUR=https://auth.smadja.dev/application/o/orilue-agent/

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
premiers_appels() ( # allow ou forbid de person_space.py : aucune identite de personne
  export ORILUE_SPACE_AGENT_ISSUER="$EMETTEUR" ORILUE_SPACE_AGENT=mcp-orilue
  exec "$PYTHON" "$ORILUE/scripts/person_space.py" "$@"
)
outils() { # parcours | coupure | ferme | deux | reste
  just kubectl -n orilue exec -i deploy/orilue-mcp -- python -I -c "$(cat "$HERE/orilue-mcp-essai.py")" "$1" <"$WORK/jeton"
}
# `kubectl exec svc/NOM` est admis (exemple de `kubectl exec --help`) : kubectl prend un pod du Service. Celui-ci ne
# selectionne que le primaire de CNPG. Meme forme jouee sur la plateforme par la preuve d'isolation (Orilue, proof_day.py).
base() { just kubectl -n databases exec -i svc/pg-shared-homelab-rw -c postgres -- psql -U postgres -d orilue -X -qAt -v ON_ERROR_STOP=1 "$@" -f -; }
# Une extension qui garde le texte SQL garderait les identites (docs/runbooks/open-space.md d'Orilue).
journaux() {
  local kept
  kept="$(base <<<"SELECT name FROM pg_settings WHERE name LIKE 'pg_stat_statements.%' OR name LIKE 'pgaudit.%' LIMIT 1;")"
  [ -z "$kept" ] || { echo "ARRET : $kept est actif, regler d'abord qui lit ces journaux" >&2; exit 1; }
}
nettoyer() { # les espaces des deux personnes fictives, et eux seuls ; sans effet s'ils n'existent pas
  local rang subject person rest
  for rang in 1 2; do
    identites "fictive $rang"
    subject="$(sed -n 's/^ORILUE_SPACE_AGENT_SUBJECT=//p' "$WORK/space")"
    person="$(base <<<"SELECT principal_id FROM orilue.external_identity WHERE subject = '$subject' AND issuer = '$EMETTEUR';")"
    if [ -n "$person" ]; then
      base -v person="$person" <"$ORILUE/scripts/erase_person.sql"
      base -v person="$person" -v apply=1 <"$ORILUE/scripts/erase_person.sql"
    fi
    # Relu en base, par les deux emetteurs : « 0 » exact, une reponse vide n'est pas une preuve.
    rest="$(base <<<"SELECT (SELECT count(*) FROM orilue.external_identity WHERE subject = '$subject')
      + (SELECT count(*) FROM orilue.principal WHERE id::text = '$person');")"
    [ "$rest" = 0 ] || { echo "ECHEC reste de la personne fictive $rang : ${rest:-aucune reponse}" >&2; exit 1; }
  done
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
    subject="$(sed -n 's/^ORILUE_SPACE_AGENT_SUBJECT=//p' "$WORK/space")"
    base <<<"SELECT 'REVOQUE=' || to_char(max(revoked_at) AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"+00:00\"')
      FROM orilue.agent_delegation JOIN orilue.external_identity USING (principal_id) WHERE subject = '$subject';" | tee -a "$WORK/coupure"
    "$PYTHON" -I "$HERE/orilue-mcp-essai.py" verdict <"$WORK/coupure"
    ;;
  deux)
    journaux
    ouverts="$(base <<<"SELECT count(*) FROM orilue.agent_opening;")"
    [ "$ouverts" = 0 ] || { echo "ARRET : premiers appels deja permis : jouer avant proches-ouvrir ; apres un essai interrompu, proches-fermer puis nettoyer" >&2; exit 1; }
    for rang in 2 1; do # l'espace de la personne 1 reste dans $WORK/space : c'est elle qui sera coupee
      identites "fictive $rang ${2:-}"
      mv "$WORK/jeton" "$WORK/jeton.$rang"
    done
    cat "$WORK/jeton.1" "$WORK/jeton.2" >"$WORK/jeton"
    connus="$(base <<<"SELECT count(*) FROM orilue.external_identity WHERE issuer = '$EMETTEUR';")"
    trap 'rm -rf "$WORK"; code=0; for geste in proches-fermer nettoyer; do bash "$HERE/orilue-essai.sh" $geste || { echo "ORILUE_NETTOYAGE=FAIL : relancer le geste $geste" >&2; code=1; }; done; [ $code = 0 ] || exit 1' EXIT
    outils ferme
    premiers_appels allow --spaces "$((connus + 2))" --apply
    outils deux
    espace close --apply
    outils reste
    echo "ORILUE_DEUX=PASS"
    ;;
  proches-montrer) premiers_appels allow --spaces "${2:?nombre de personnes}" ;;
  proches-ouvrir) premiers_appels allow --spaces "${2:?nombre de personnes}" --apply ;;
  proches-fermer) premiers_appels forbid --apply ;;
  personne-couper) identites "compte ${2:?compte Authentik}"; espace close --apply ;;
  personne-rouvrir) journaux; identites "compte ${2:?compte Authentik}"; espace open --rights "context.read direction.write" --days 90 --apply ;;
  # Lecture seule, 24 heures : la carte d'accord se verifie ainsi sans qu'aucune ecriture soit possible.
  paul-lecture) journaux; identites paul; espace open --rights "context.read" --days 1 --apply ;;
  paul-montrer) journaux; identites paul; espace open --rights "context.read direction.write" --days 90 ;;
  paul-ouvrir) journaux; identites paul; espace open --rights "context.read direction.write" --days 90 --apply ;;
  paul-couper) identites paul; espace close --apply ;;
  *) sed -n '2,6p' "$0"; exit 2 ;;
esac
