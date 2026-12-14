#!/usr/bin/env bash
# PRD-204 : registre secret-free des jetons du chantier Maison.
#
# Le registre (docs/operations/maison-token-registry.md) recense chaque jeton du
# chantier Maison : son proprietaire, son emplacement logique, son echeance et son
# mode de renouvellement. Il distingue la date DECLAREE (fixee par l'emetteur a
# l'emission, ou par la regle de duree qu'il applique) de la date RELUE (lue dans
# le systeme vivant, a la date de relecture). Aucune valeur de jeton n'y figure :
# le registre ne porte que des noms, des emplacements et des dates.
#
# Ce que le contrat refuse :
#   - une entree sans proprietaire, sans emplacement logique, sans echeance
#     declaree ou sans mode de renouvellement ;
#   - une date relue sans la date de relecture, ou l'inverse ;
#   - une valeur qui ressemble a un secret (cle privee, jeton de forge, JWT,
#     chaine a forte entropie) ;
#   - une echeance declaree contredite par la regle d'alerte qui l'arme ;
#   - un identifiant de credential du chantier Maison absent du registre ;
#   - un runbook d'alerte qui ne renvoie pas vers le registre.
#
# Statique : aucun reseau, aucune ecriture dans le depot, aucun port fixe. Les
# fixtures negatives sont baties dans un bac a sable `mktemp`.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
registry_rel="docs/operations/maison-token-registry.md"
rule_rel="k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml"
runbook_rel="docs/operations/alert-runbooks.md"

# Arbres applicatifs du chantier Maison (Home Assistant, Music Assistant, Polyfin).
readonly MAISON_ROOTS=(
  "k8s/applications/automation/hassio"
  "k8s/applications/automation/music-assistant"
  "k8s/applications/media/polyfin"
)

# Colonnes du registre, dans l'ordre : une entree les porte toutes.
readonly COLUMNS=(
  "Entrée"
  "Propriétaire"
  "Emplacement logique"
  "Échéance déclarée"
  "Échéance relue"
  "Relecture le"
  "Renouvellement"
  "Preuve"
)

# Identifiants lus dans les manifestes du chantier Maison qui ne sont pas des
# jetons du chantier : un identifiant de client n'est pas un secret ; les
# identifiants R2 de la chaine de sauvegarde et le secret genere par CNPG ont un
# autre proprietaire et un autre cycle de vie (docs/operations/cnpg-cluster-inventory.md).
readonly EXCLUDED_IDENTIFIERS=(
  "APP_HASSIO_OAUTH_CLIENT_ID"
  "R2_CNPG_WRITER_ACCESS_KEY_ID"
  "R2_CNPG_WRITER_SECRET_ACCESS_KEY"
  "R2_S3_ENDPOINT"
  "polyfin-cnpg-r2-credentials"
  "polyfin-db-app"
)

# Identifiants du chantier Maison dont la source n'est pas un ExternalSecret des
# applications : le bundle de secrets Home Assistant (declare en commentaire),
# le client OIDC Polyfin (lu par Authentik et par le serveur Polyfin), la copie
# du jeton Home Assistant dans mcp-gateway.
readonly EXTRA_IDENTIFIERS=(
  "APP_HASSIO_SECRETS"
  "APP_POLYFIN_OIDC_CLIENT_SECRET"
  "mcp-gateway-ha"
)

fail() {
  echo "MAISON_TOKEN_REGISTRY=FAIL $*" >&2
  exit 1
}

# cells <ligne> : cellules d'une ligne de tableau, une par ligne.
cells() {
  printf '%s\n' "$1" | awk -F'|' '{
    for (i = 2; i < NF; i++) { c = $i; gsub(/^[ \t]+|[ \t]+$/, "", c); print c }
  }'
}

# table_rows <fichier> : lignes de donnees du tableau (entete et separateur exclus).
table_rows() {
  grep -E '^\|' "$1" | grep -vE '^\|[[:space:]]*:?-{2,}' | tail -n +2
}

# maison_identifiers : identifiants de credential declares par les manifestes du
# chantier Maison (cles Doppler des ExternalSecret, Secrets montes par les
# workloads).
maison_identifiers() {
  local roots=() root
  for root in "${MAISON_ROOTS[@]}"; do roots+=("$repo_root/$root"); done
  {
    grep -rh -A3 'remoteRef:' "${roots[@]}" 2>/dev/null | sed -n 's/^[[:space:]]*key:[[:space:]]*//p'
    grep -rh -A3 'secretKeyRef:\|secretRef:' "${roots[@]}" 2>/dev/null | sed -n 's/^[[:space:]]*name:[[:space:]]*//p'
  } | sed -e 's/[[:space:]]*$//' -e '/^$/d' | LC_ALL=C sort -u
}

# registry_problems <registre> <regle> : raisons du refus, une par ligne (vide si
# le registre respecte le contrat).
registry_problems() {
  local registry="$1" rule="$2"
  local out=""

  # 1. En-tete : les colonnes, dans l'ordre.
  local header expected
  header="$(grep -E '^\|' "$registry" | head -1)"
  expected="$(printf '%s\n' "${COLUMNS[@]}")"
  if [[ "$(cells "$header")" != "$expected" ]]; then
    out+="entete de tableau inattendu"$'\n'
  fi

  # 2. Lignes : une entree complete, des dates lisibles, une relecture declaree.
  local rows
  rows="$(table_rows "$registry" | awk -F'|' '
    function trim(s) { gsub(/^[ \t]+/, "", s); gsub(/[ \t]+$/, "", s); return s }
    function iso(s) { return s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ }
    function valeur(s,   lo, up, dg) {
      gsub(/`/, "", s)
      # Un chemin ou un nom de fichier n est pas une valeur : ils sont longs,
      # mixtes et ponctues par construction.
      if (s ~ /[\/.]/) return 0
      if (length(s) < 20) return 0
      lo = (s ~ /[a-z]/); up = (s ~ /[A-Z]/); dg = (s ~ /[0-9]/)
      return (lo && up && dg)
    }
    {
      n = NF - 2
      if (n != 8) { print "ligne " NR " : " n " colonnes, 8 attendues"; next }
      for (i = 2; i < NF; i++) c[i-1] = trim($i)
      for (i = 1; i <= 8; i++) if (c[i] == "") print "ligne " NR " : cellule " i " vide"
      if (!iso(c[4]) && c[4] != "aucune" && c[4] !~ /^[0-9]+ (j|an|mois) /)
        print "ligne " NR " : echeance declaree illisible (" c[4] ")"
      if (!iso(c[5]) && c[5] != "non relue")
        print "ligne " NR " : echeance relue illisible (" c[5] ")"
      if (!iso(c[6]) && c[6] != "non relue")
        print "ligne " NR " : date de relecture illisible (" c[6] ")"
      if (iso(c[5]) != iso(c[6]))
        print "ligne " NR " : echeance relue et date de relecture doivent aller ensemble"
      for (i = 1; i <= 8; i++) {
        m = split(c[i], tok, " ")
        for (t = 1; t <= m; t++) if (valeur(tok[t]))
          print "ligne " NR " : cellule " i " porte une valeur qui ressemble a un secret"
      }
    }')"
  out+="$rows"

  # 3. Couverture : chaque credential du chantier Maison figure au registre.
  local ids id
  ids="$(maison_identifiers)"
  for id in $ids "${EXTRA_IDENTIFIERS[@]}"; do
    [[ " ${EXCLUDED_IDENTIFIERS[*]} " == *" $id "* ]] && continue
    grep -qF -- "$id" "$registry" || out+="identifiant absent du registre : $id"$'\n'
  done

  # 4. L'echeance declaree du jeton `reconciler` est celle que la regle d'alerte
  #    arme : une regle armee sur une date qui n'est plus celle du jeton reste
  #    silencieuse au bon moment.
  local epoch rule_date registry_date
  epoch="$(grep -oE 'vector\([0-9]+ - time\(\)\)' "$rule" | grep -oE '[0-9]+' | head -1)"
  if [[ -z "$epoch" ]]; then
    out+="la regle d'alerte ne porte pas d'echeance chiffree"$'\n'
  else
    rule_date="$(date -u -d "@$epoch" +%F 2>/dev/null || echo '')"
    registry_date="$(awk -F'|' '$2 ~ /reconciler/ { c = $5; gsub(/^[ \t]+|[ \t]+$/, "", c); print c }' "$registry")"
    if [[ -n "$rule_date" && "$registry_date" != "$rule_date" ]]; then
      out+="echeance declaree du jeton reconciler ($registry_date) differte de la regle d'alerte ($rule_date)"$'\n'
    fi
    if [[ -n "$rule_date" ]] && ! grep -qF "expires on $rule_date" "$rule"; then
      out+="la description de la regle d'alerte ne porte pas la date $rule_date"$'\n'
    fi
  fi

  # 5. Le runbook de l'alerte renvoie vers le registre du depot.
  if ! grep -qF "maison-token-registry.md" "$repo_root/$runbook_rel"; then
    out+="le runbook de l'alerte ne renvoie pas vers le registre"$'\n'
  fi

  # 6. Aucune valeur : les materiaux de secret connus sont refuses.
  local pattern
  for pattern in \
    '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
    '(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}' \
    'github_pat_[A-Za-z0-9_]{20,}' \
    'AKIA[0-9A-Z]{16}' \
    'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.' \
    'xox[baprs]-[A-Za-z0-9-]{10,}'; do
    if grep -Eq -- "$pattern" "$registry"; then
      out+="le registre porte une valeur qui ressemble a un secret"$'\n'
      break
    fi
  done

  printf '%s' "$out"
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/maison-token-registry.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

registry="$repo_root/$registry_rel"
rule="$repo_root/$rule_rel"
[[ -f "$registry" ]] || fail "registre absent : $registry_rel"
[[ -f "$rule" ]] || fail "regle d'alerte absente : $rule_rel"

problems="$(registry_problems "$registry" "$rule")"
if [[ -n "$problems" ]]; then
  printf '%s\n' "$problems" >&2
  fail "le registre ne respecte pas le contrat"
fi

# --- fixtures negatives ------------------------------------------------------
# Une entree sans proprietaire : le refus doit nommer la cellule vide.
awk 'BEGIN { seen = 0 }
  { if ($0 ~ /^\|/ && $0 !~ /^\|[[:space:]]*:?-{2,}/) {
      seen++
      if (seen == 2) { n = split($0, c, "|"); out = "|" c[2] "|" " " "|"; for (i = 4; i <= n - 1; i++) out = out c[i] "|"; print out; next }
    }
    print }' "$registry" >"$tmp/sans-proprietaire.md"

# Une entree qui porte une valeur : le refus doit nommer la cellule.
fake="Xk7Qm2Zp9Rt4$(printf 'Vw6Ny8Bc3Df5Gh1J')"
awk -v fake="$fake" 'BEGIN { seen = 0 }
  { if ($0 ~ /^\|/ && $0 !~ /^\|[[:space:]]*:?-{2,}/) {
      seen++
      if (seen == 2) { n = split($0, c, "|"); out = "|" c[2] "|" c[3] "|" fake "|"; for (i = 5; i <= n - 1; i++) out = out c[i] "|"; print out; next }
    }
    print }' "$registry" >"$tmp/avec-valeur.md"

# Une echeance declaree contredite par la regle d'alerte : le refus doit la nommer.
sed 's/| 2027-02-21 |/| 2028-02-21 |/' "$registry" >"$tmp/date-contradictoire.md"

for fixture in "sans-proprietaire:cellule 2 vide" "avec-valeur:porte une valeur qui ressemble a un secret" "date-contradictoire:differte de la regle"; do
  name="${fixture%%:*}"
  expected="${fixture#*:}"
  out="$(registry_problems "$tmp/$name.md" "$rule")"
  [[ -n "$out" ]] || fail "self-test : la fixture $name a ete acceptee"
  grep -qF -- "$expected" <<<"$out" || fail "self-test : la fixture $name n'a pas produit la raison attendue ($expected) : $out"
done

echo "MAISON_TOKEN_REGISTRY=PASS entries=$(table_rows "$registry" | wc -l | tr -d ' ')"
