#!/usr/bin/env bash
# PLT-1185 : scripts/orilue-essai.sh rend FAIL si la coupure est lente ou s'il reste une identite fictive. Le vrai script et
# son vrai verdict ; `just` et person_space.py sont factices. Aucun acces au cluster.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/orilue/scripts"
echo 'print("space: none")' >"$work/orilue/scripts/person_space.py"
: >"$work/orilue/scripts/erase_person.sql"
cat >"$work/bin/just" <<'J'
#!/usr/bin/env bash
case "$3" in
  auth) printf 'ORILUE_SPACE_%s=x\n' API_ISSUER API_SUBJECT AGENT_ISSUER AGENT_SUBJECT AGENT; echo ORILUE_JETON=x ;;
  orilue) [ "${!#}" = parcours ] || printf 'PRET\nDERNIER_ACCEPTE=2027-01-%s+00:00\nPREMIER_REFUS=2027-01-%s+00:00\n' "$ACCEPTE" "$REFUS" ;;
  databases)
    sql="$(cat)"
    case "$sql" in
      *REVOQUE*) echo "REVOQUE=2027-01-02T23:59:58.000000+00:00" ;;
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
echo "ORILUE_ESSAI_TEST=PASS cas=7"
