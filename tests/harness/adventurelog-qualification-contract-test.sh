#!/usr/bin/env bash
# PLT-826 : contrat de qualification AdventureLog (parcours Personal Experiences).
# `scripts/adventurelog-readiness.py` ne lit ni cluster, ni secret, ni Doppler : il verifie
# le contrat qualifie (version, licence, image epinglee, OIDC, ACL, export/restore, Immich)
# et les portes d'admission (base PostGIS structuree, arbre declare, autorite d'agenda,
# parcours, sources hors perimetre). Ce test rejoue la porte sur le depot, ses cas d'echec
# sur des arbres fabriques dans un tmp, puis la recette fictive. Statique : aucun reseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/plt826.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "ADVENTURELOG_QUALIFICATION=FAIL $*" >&2; exit 1; }

checker="$repo_root/scripts/adventurelog-readiness.py"

# --- le depot reel ----------------------------------------------------------------
out="$tmp/real.out"
if ! python3 -I "$checker" --root "$repo_root" >"$out" 2>"$tmp/real.err"; then
  cat "$tmp/real.err" >&2
  fail "reason=readiness_failed"
fi
cat "$out"

for point in version_licence image_pin platforms oidc_redirect acl export_restore immich_references postgis_requirement; do grep -q "^FACT $point " "$out" || fail "reason=missing_fact point=$point"; done
for gate in base_postgis deployed_tree agenda_authority journey_authorities no_scrape_sources; do grep -q "^GATE $gate " "$out" || fail "reason=missing_gate gate=$gate"; done
if grep -qE "^FACT .* FAIL|^GATE .* FAIL" "$out"; then fail "reason=qualified_point_or_gate_failed"; fi
# Une admission NO_GO impose qu'aucune reference AdventureLog ne soit declaree.
if grep -q "^ADVENTURELOG_ADMISSION=NO_GO" "$out" && grep -rqi "adventurelog" "$repo_root/k8s/applications"; then fail "reason=declared_while_not_admitted"; fi

# --- cas d'echec sur des arbres fabriques ----------------------------------------
fixture="$tmp/fixture"
cluster="$fixture/k8s/infrastructure/database/pg-shared-homelab"
mkdir -p "$cluster"
cat >"$cluster/cluster.yaml" <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
spec:
  imageName: ghcr.io/cloudnative-pg/postgresql:18.4-standard-trixie@sha256:0000000000000000000000000000000000000000000000000000000000000000
YAML
cp "$cluster/cluster.yaml" "$tmp/base.yaml"

make_app() { # <nom> <marqueur> [descripteur]
  local folder="$fixture/k8s/applications/catalog/$1"
  mkdir -p "$folder"
  printf 'name: %s\nnamespace: %s\n# %s\n' "$1" "$1" "$2" >"$folder/${3:-argocd-app.yaml}"
}

run_gate() { python3 -I "$checker" --root "$1" 2>/dev/null || true; }

make_app rustical-pilot "agenda CalDAV, autorite des rendez-vous"
make_app miniflux "flux RSS selectionnes"
make_app karakeep "articles retenus"
make_app immich "bibliotheque de photos"

# La base partagee sans PostGIS n'est pas admise.
base_out="$(run_gate "$fixture")"
grep -q "^GATE base_postgis NO_GO" <<<"$base_out" || fail "reason=postgis_gate_not_no_go"
grep -q "^ADVENTURELOG_ADMISSION=NO_GO" <<<"$base_out" || fail "reason=admission_not_no_go"

# Une mention textuelle de PostGIS n'ouvre pas la porte : seule la declaration structuree compte.
printf '  description: base avec postgis\n' >>"$cluster/cluster.yaml"
grep -q "^GATE base_postgis NO_GO" <<<"$(run_gate "$fixture")" || fail "reason=postgis_mention_opened_gate"

# La porte base s'ouvre avec l'image CNPG PostGIS, ou quand le cluster declare l'extension.
sed 's#/postgresql:18.4-#/postgis:18.4-3.6.4-#' "$tmp/base.yaml" >"$cluster/cluster.yaml"
grep -q "^GATE base_postgis PASS" <<<"$(run_gate "$fixture")" || fail "reason=postgis_image_not_recognized"
{ cat "$tmp/base.yaml"; printf '  postgresql:\n    extensions:\n      - name: postgis\n        image: {reference: ghcr.io/cloudnative-pg/postgis-extension:3.6.4-18-trixie}\n'; } >"$cluster/cluster.yaml"
grep -q "^GATE base_postgis PASS" <<<"$(run_gate "$fixture")" || fail "reason=postgis_gate_not_open"

# Une application declaree dans l'arbre deploye passe alors la coherence.
make_app adventurelog "experiences"
grep -q "^GATE deployed_tree PASS" <<<"$(run_gate "$fixture")" || fail "reason=deployed_tree_refused"

rm -rf "$fixture/k8s/applications/catalog/adventurelog"; cp "$tmp/base.yaml" "$cluster/cluster.yaml"
make_app adventurelog "experiences"
grep -q "^GATE deployed_tree FAIL" <<<"$(run_gate "$fixture")" || fail "reason=deployed_tree_leak_not_detected"

# Le descripteur de l'autre cluster (autre forme contractuelle) compte aussi.
rm -rf "$fixture/k8s/applications/catalog/adventurelog"; make_app adventurelog "experiences" argocd-app.oracle-a1.yaml
grep -q "^GATE deployed_tree FAIL" <<<"$(run_gate "$fixture")" || fail "reason=oke_descriptor_leak_not_detected"

# Une seconde autorite d'agenda, puis une source hors perimetre, sont refusees.
rm -rf "$fixture/k8s/applications/catalog/adventurelog"
make_app calendrier-bis "autre surface CalDAV"
grep -q "^GATE agenda_authority FAIL" <<<"$(run_gate "$fixture")" || fail "reason=second_agenda_not_detected"
rm -rf "$fixture/k8s/applications/catalog/calendrier-bis"
# Le client MCP est admis s'il vise RustiCal ; pas vers un autre serveur, ni sous un autre nom, ni sans adresse.
agenda_verdict() { # <nom> <adresse, vide si absente>
  local folder="$fixture/k8s/applications/catalog/$1" verdict
  make_app "$1" "client CalDAV"
  [[ -z "$2" ]] || printf 'env:\n  - {name: CALDAV_BASE_URL, value: "%s"}\n' "$2" >"$folder/client.yaml"
  verdict="$(run_gate "$fixture" | awk '$2 == "agenda_authority" {print $3}')"
  rm -rf "$folder"
  echo "$verdict"
}
rustical_url="https://calendar.smadja.dev/caldav"
[[ "$(agenda_verdict mcp-gateway "$rustical_url")" == PASS ]] || fail "reason=agenda_client_refused"
[[ "$(agenda_verdict mcp-gateway "https://autre.example/caldav")" == FAIL ]] || fail "reason=foreign_agenda_client_admitted"
[[ "$(agenda_verdict mcp-gateway "")" == FAIL ]] || fail "reason=agenda_client_without_url_admitted"
[[ "$(agenda_verdict client-bis "$rustical_url")" == FAIL ]] || fail "reason=unnamed_agenda_client_admitted"
mkdir -p "$fixture/k8s/applications/catalog/scraper"
printf 'source: ffrandonnee\n' >"$fixture/k8s/applications/catalog/scraper/feed.yaml"
grep -q "^GATE no_scrape_sources FAIL" <<<"$(run_gate "$fixture")" || fail "reason=forbidden_source_not_detected"

# --- la recette fictive ------------------------------------------------------------
ics="$repo_root/tests/fixtures/personal-experience/itinerary.ics"
[[ -f "$ics" ]] && grep -q "^BEGIN:VCALENDAR" "$ics" || fail "reason=fixture_not_a_calendar"
[[ "$(grep -c "^BEGIN:VEVENT" "$ics")" == "4" ]] || fail "reason=fixture_steps"
for step in IDEE PROPOSITION AGENDA SOUVENIR; do grep -q "CATEGORIES:PLT-826,$step" "$ics" || fail "reason=fixture_missing_step step=$step"; done
grep -q "X-PLT-826-FICTIONAL:TRUE" "$ics" || fail "reason=fixture_not_fictitious"
if grep -Eq "^(ATTENDEE|ORGANIZER|LOCATION|GEO):" "$ics" || grep -Eo "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}" "$ics" | grep -v "@rehearsal.invalid" | grep -q .; then fail "reason=fixture_carries_personal_data"; fi

echo "ADVENTURELOG_QUALIFICATION=PASS"
