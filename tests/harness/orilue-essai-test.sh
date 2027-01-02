#!/usr/bin/env bash
# PLT-1185, PLT-1207 : scripts/orilue-essai.sh rend FAIL si la coupure est lente, s'il reste une identite fictive ou si l'essai a
# deux echoue, et referme alors les premiers appels. Le vrai script et son vrai verdict ; `just` et person_space.py sont factices. Aucun acces au cluster.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/orilue/scripts"
echo 'import sys; print("OUTIL", *sys.argv[1:])' >"$work/orilue/scripts/person_space.py"
: >"$work/orilue/scripts/erase_person.sql"
cat >"$work/bin/just" <<'J'
#!/usr/bin/env bash
case "$3" in
  auth) printf 'ORILUE_SPACE_%s=x\n' API_ISSUER API_SUBJECT AGENT_ISSUER AGENT_SUBJECT AGENT; echo ORILUE_JETON=x ;;
  orilue) [ "${!#}" != "${ECHOUE:-}" ] || exit 1
    [[ "${!#}" =~ ^(parcours|ferme|deux|reste)$ ]] || printf 'PRET\nDERNIER_ACCEPTE=2027-01-%s+00:00\nPREMIER_REFUS=2027-01-%s+00:00\n' "$ACCEPTE" "$REFUS" ;;
  databases)
    sql="$(cat)"
    case "$sql" in
      *REVOQUE*) echo "REVOQUE=2027-01-02T23:59:58.000000+00:00" ;;
      *agent_opening*) echo "${OUVERTS:-0}" ;;
      *"issuer ="*count* | *count*"issuer ="*) echo 1 ;;
      *count*) echo "$RESTE" ;;
    esac ;;
esac
J
chmod +x "$work/bin/just"

cas() { # nom, code attendu, ligne attendue, ACCEPTE, REFUS, RESTE
  local code=0
  ACCEPTE="$4" REFUS="$5" RESTE="$6" PATH="$work/bin:$PATH" ORILUE="$work/orilue" PYTHON=python3 \
    bash scripts/orilue-essai.sh fictive >"$work/sortie" 2>&1 || code=$?
  if [ "$code" != "$2" ] || ! grep -q "^$3" "$work/sortie" || ! grep -q '^ORILUE_NETTOYAGE=' "$work/sortie"; then
    echo "ORILUE_ESSAI_TEST=FAIL $1 (code $code)"
    cat "$work/sortie"
    exit 1
  fi
}
vite=(02T23:59:57.500000 02T23:59:58.100000)  # revocation factice : 02T23:59:58
cas "coupure rapide" 0 ORILUE_COUPURE=PASS "${vite[@]}" 0
cas "a la limite, mesure comprise" 0 ORILUE_COUPURE=PASS 03T00:00:02.900000 03T00:00:04.200000 0
cas "coupure lente" 1 ORILUE_COUPURE=FAIL 03T00:00:02.900000 03T00:00:04.300000 0
cas "appel accepte apres 5 s" 1 ORILUE_COUPURE=FAIL 03T00:00:03.100000 03T00:00:04.100000 0
cas "refus avant la revocation" 1 ORILUE_COUPURE=FAIL 02T23:59:56.000000 02T23:59:57.000000 0
cas "identite restante" 1 ORILUE_NETTOYAGE=FAIL "${vite[@]}" 1
cas "base muette" 1 ORILUE_NETTOYAGE=FAIL "${vite[@]}" ""
deux() { # nom, code attendu, motif attendu, nombre de fermetures attendu
  local code=0
  PATH="$work/bin:$PATH" ORILUE="$work/orilue" PYTHON=python3 RESTE=0 bash scripts/orilue-essai.sh deux family >"$work/sortie" 2>&1 || code=$?
  if [ "$code" != "$2" ] || ! grep -q "$3" "$work/sortie" || [ "$(grep -c '^OUTIL forbid --apply$' "$work/sortie")" != "$4" ]; then
    echo "ORILUE_ESSAI_TEST=FAIL $1 (code $code)"
    cat "$work/sortie"
    exit 1
  fi
}
deux "a deux" 0 ORILUE_DEUX=PASS 1
deux "deux places de plus que les personnes connues" 0 '^OUTIL allow --spaces 3 --apply$' 1
ECHOUE=deux deux "une personne voit l'autre" 1 ORILUE_NETTOYAGE=PASS 1
ECHOUE=reste deux "la coupure ne tient pas" 1 ORILUE_NETTOYAGE=PASS 1
OUVERTS=1 deux "deja ouvert aux proches" 1 '^ARRET' 0
PATH="$work/bin:$PATH" ORILUE="$work/orilue" PYTHON=python3 bash scripts/orilue-essai.sh paul-lecture >"$work/sortie" 2>&1 || true
grep -qx 'OUTIL open --rights context.read --days 1 --apply' "$work/sortie" || { echo "ORILUE_ESSAI_TEST=FAIL paul-lecture"; cat "$work/sortie"; exit 1; }
echo "ORILUE_ESSAI_TEST=PASS cas=13"
