#!/usr/bin/env bash
# PLT-821 : contrat de la fondation SQL-first d'Orilue.
# Refuse : projection, droit, ecriture, job, reseau, secret, base ou role hors contrat. Statique, sans
# cluster ni reseau ; fixtures en mktemp, chaque fixture negative est refusee pour son propre code.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
command -v yq >/dev/null || { echo "ERROR: yq is required" >&2; exit 2; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/orilue-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

adr=docs/architecture/orilue-sql-first.md
app=k8s/applications/platform/orilue
db=k8s/infrastructure/database/pg-shared-homelab

check() { # <code> <commande...> : la commande doit reussir, sinon violation
  local code="$1"
  shift
  "$@" >/dev/null 2>&1 || echo "VIOLATION $code" >>"$tmp/violations.txt"
}
violation() { echo "VIOLATION $1" >>"$tmp/violations.txt"; }

analyze() { # <racine> : analyse l'arbre (reel ou fixture) et remplit $tmp/violations.txt
  local root="$1"
  : >"$tmp/violations.txt"
  # Le contrat des sources vit dans l'ADR, entre deux marqueurs : il reste versionne avec la decision.
  awk '/^<!-- BEGIN CONTRAT SOURCES -->$/{f=1;next} /^<!-- FIN CONTRAT SOURCES -->$/{f=0} f' \
    "$root/$adr" | sed -e '/^```/d' -e '/^[[:space:]]*$/d' >"$tmp/contracts.yaml"
  check contract-version yq -e '.version == 1' "$tmp/contracts.yaml"; check bad-mode yq -e '[.sources[] | select(.mode != "fdw" and .mode != "dlt" and .mode != "sql")] | length == 0' "$tmp/contracts.yaml"
  check incomplete-source yq -e '[.sources[] | select((.id == null) or (.owner == null) or (.mode == null) or (.freshness == null) or (.corrections == null) or (.deletions == null))] | length == 0' "$tmp/contracts.yaml"; check no-alternative yq -e '[.sources[] | select(.mode == "dlt" and .alternative == null)] | length == 0' "$tmp/contracts.yaml"
  check write-granted yq -e '[.grants[] | select(.write != false)] | length == 0' "$tmp/contracts.yaml"; check no-select yq -e '[.grants[] | select((.privileges | contains(["SELECT"]) or (.privileges | join(" ")) == "CONNECT USAGE EXECUTE") | not)] | length == 0' "$tmp/contracts.yaml"
  for word in miniflux sparkyfitness grist postgres_fdw dlt DuckLake Kafka Airflow Dagster; do
    grep -q "$word" "$root/$adr" || violation "adr-missing-$word"
  done
  # Le SQL : projections declarees = tables distantes, budget de requetes, ecritures confinees.
  yq eval-all -r 'select(.kind == "ConfigMap") | .data."extract.sql"' "$root/$app/pipeline.yaml" >"$tmp/extract.sql"
  yq eval-all -r 'select(.kind == "ConfigMap") | .data."transform.sql"' "$root/$app/pipeline.yaml" >"$tmp/transform.sql"
  # PLT-1003 : transform.sql est compare en entier a sa forme canonique. Un commentaire, un identifiant
  # quote ou une instruction en plus est refuse, sans interpreter le SQL avec grep.
  local expected_transform="CREATE OR REPLACE VIEW mart.miniflux_daily AS SELECT date_trunc('day', published_at) AS day, feed_id, count(*) AS entries_90d, max(published_at) AS last_published_at FROM landing.miniflux_entries WHERE published_at >= now() - interval '90 days' AND published_at <= now() GROUP BY 1, 2;
CREATE OR REPLACE VIEW mart.source_freshness AS SELECT source_id, max(extracted_at) AS extracted_at, count(*) AS rows FROM landing.miniflux_entries GROUP BY source_id;"
  [ "$(cat "$tmp/transform.sql")" = "$expected_transform" ] || violation mart-window-filter
  yq eval-all -r '.projections[] | .table + " " + (.columns | join(" "))' "$tmp/contracts.yaml" |
    while read -r table cols; do
      want=$(tr ' ' '\n' <<<"$cols" | grep -v '^$' | sort | tr '\n' ' ')
      got=$(sed -n "s/^ *CREATE FOREIGN TABLE IF NOT EXISTS fdw\.$table (\(.*\)) SERVER miniflux OPTIONS (schema_name .public., table_name .entries.);$/\1/p" "$tmp/extract.sql" |
        tr ',' '\n' | grep -v '^$' | awk '{print $1}' | sort | tr '\n' ' ')
      [ "$got" = "$want" ] || violation "projection-mismatch $table"
    done
  grep -qi statement_timeout "$tmp/extract.sql" || violation no-statement-timeout
  grep -q orilue_src_miniflux "$tmp/extract.sql" || violation unused-source-role
  for f in extract transform; do
    if [ -n "$(grep -inE '(insert[[:space:]]+into|update|delete[[:space:]]+from)' "$tmp/$f.sql" |
      grep -vE '(landing|mart)\.' || true)" ]; then
      violation write-outside-landing
    fi
  done
  if grep -inE 'create[[:space:]]+table[^(]*\((credential|secret|password|token|session|cookie)' "$tmp/extract.sql" >/dev/null; then
    violation credentials-table
  fi
  # Le declencheur : un seul CronJob, suspendu, image epinglee, ressources, aucun secret en clair.
  yq eval-all -e 'select(.kind == "CronJob")' "$root/$app/pipeline.yaml" >"$tmp/cronjob.yaml"
  check no-cronjob test -s "$tmp/cronjob.yaml"; check no-suspend yq -e '.spec.suspend == true' "$tmp/cronjob.yaml"
  check unpinned-image yq -e '.spec.jobTemplate.spec.template.spec.containers[0].image | test("@sha256:[0-9a-f]{64}$")' "$tmp/cronjob.yaml"; check no-resources yq -e '.spec.jobTemplate.spec.template.spec.containers[0].resources.requests != null and .spec.jobTemplate.spec.template.spec.containers[0].resources.limits != null' "$tmp/cronjob.yaml"
  check weak-security-context yq -e '.spec.jobTemplate.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation == false and .spec.jobTemplate.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem == true' "$tmp/cronjob.yaml"; check literal-secret yq -e '[(.spec.jobTemplate.spec.template.spec.containers[0].env // [])[] | select((.name | test("(?i)PASSWORD|SECRET|TOKEN|KEY")) and .value != null)] | length == 0' "$tmp/cronjob.yaml"
  # Le reseau : entree fermee, sortie limitee aux endpoints du cluster.
  yq eval-all -e 'select(.kind == "CiliumNetworkPolicy")' "$root/$app/networkpolicy.yaml" >"$tmp/cnp.yaml"
  check no-networkpolicy test -s "$tmp/cnp.yaml"; check ingress-open yq -e '(.spec.ingress | length == 1) and (.spec.ingress[0] | length == 0)' "$tmp/cnp.yaml"
  check no-egress-deny yq -e '([.spec.egressDeny[].toEntities[]?] | contains(["kube-apiserver"])) and ([.spec.egressDeny[].toCIDRSet[]?.cidr] | contains(["10.0.0.0/8"]))' "$tmp/cnp.yaml"
  check egress-too-wide yq -e '([.spec.egress[] | select(.toCIDRSet != null or .toFQDNs != null or .toEntities != null)] | length == 0) and ([.spec.egress[].toEndpoints[]?.matchLabels."k8s:io.kubernetes.pod.namespace" | select(. != "databases" and . != "kube-system" and . != "wellness" and . != "vikunja")] | length == 0)' "$tmp/cnp.yaml"
  # PLT-1181 : chaque conteneur est borne comme le premier, et les sources ne rendent que leur mot de passe de lecture.
  check weak-source-container yq -e '[.spec.jobTemplate.spec.template.spec.containers[] | select((.image | test("@sha256:[0-9a-f]{64}$") | not) or .resources.limits == null or .securityContext.readOnlyRootFilesystem != true or .securityContext.allowPrivilegeEscalation != false)] | length == 0' "$tmp/cronjob.yaml"
  check bad-source-secret yq eval-all -e '[select(.kind == "ExternalSecret") | .spec.data[] | select([.remoteRef.key + "/" + .remoteRef.property | test("^((sparkyfitness|vikunja)-orilue-db/password|(sparkyfitness-db|vikunja-postgresql)-ca/ca\.crt)$")] | contains([false]))] | length == 0' "$root/$app/sources.yaml"
  for src in sparkyfitness vikunja; do
    SRC="$src" check weak-source-tls yq eval-all -e '[select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[] | select(.name == strenv(SRC)) | .args[0] | select(contains("PGSSLMODE=verify-full PGSSLROOTCERT=/ca-" + strenv(SRC) + "/ca.crt psql"))] | length == 1' "$tmp/cronjob.yaml"
  done
  # Les secrets : le store k8s-databases ne livre que pg-orilue*.
  yq eval-all -e 'select(.kind == "ExternalSecret")' "$root/$app/externalsecret.yaml" >"$tmp/eso.yaml"
  check bad-refresh yq -e '.spec.refreshInterval == "1h"' "$tmp/eso.yaml"; check bad-secret-read yq -e '[.spec.data[].remoteRef.key | select((test("^pg-orilue")) | not)] | length == 0' "$tmp/eso.yaml"
  # Le cluster partage : les deux roles, la base proprietaire de son role, l'extension FDW.
  yq eval-all -e 'select(.kind == "Cluster")' "$root/$db/cluster.yaml" >"$tmp/cluster.yaml"
  yq eval-all -e 'select(.kind == "Database")' "$root/$db/orilue-database.yaml" >"$tmp/database.yaml"
  check no-managed-role yq -e '([.spec.managed.roles[].name] | contains(["orilue"])) and ([.spec.managed.roles[].name] | contains(["orilue_src_miniflux"]))' "$tmp/cluster.yaml"; check owner-mismatch yq -e '.spec.owner == "orilue" and .spec.cluster.name == "pg-shared-homelab"' "$tmp/database.yaml"
  check no-extension yq -e '[.spec.extensions[].name] | contains(["postgres_fdw"])' "$tmp/database.yaml"
  check role-secret-mismatch yq -e 'select(.kind == "ExternalSecret" and .metadata.name == "pg-orilue--src") | .spec.target.template.data.username == "orilue_src_miniflux"' "$root/$db/orilue-database.yaml"
  if grep -inE 'GRANT (INSERT|UPDATE|DELETE|TRUNCATE|ALL)' "$root/$db/orilue-database.yaml" >/dev/null; then
    violation write-grant
  fi
  want=$(yq -r '.projections[0].columns | join(", ")' "$tmp/contracts.yaml")
  if grep -q 'GRANT SELECT ON' "$root/$db/orilue-database.yaml" || ! grep -qF "GRANT SELECT ($want) ON TABLE public.entries TO orilue_src_miniflux" "$root/$db/orilue-database.yaml"; then violation column-grant-mismatch; fi
  sort -u "$tmp/violations.txt" -o "$tmp/violations.txt"
}

fixture() { # <racine> : copie les fichiers du contrat, chemins relatifs preserves
  local root="$1" f
  for f in "$adr" "$app/pipeline.yaml" "$app/networkpolicy.yaml" "$app/externalsecret.yaml" "$app/sources.yaml" \
    "$db/orilue-database.yaml" "$db/cluster.yaml"; do
    mkdir -p "$root/$(dirname "$f")"
    cp "$repo_root/$f" "$root/$f"
  done
}

expect_refused() { # <code> <fichier> <sed-expression>
  local code="$1" file="$2" expression="$3"
  fixture "$tmp/bad"
  sed "$expression" "$repo_root/$file" >"$tmp/bad/$file"
  analyze "$tmp/bad" >/dev/null
  grep -q "^VIOLATION $code" "$tmp/violations.txt" ||
    { echo "SELF-TEST FAIL: the variant $code was not refused for the right reason:" >&2
      cat "$tmp/violations.txt" >&2; exit 1; }
}

analyze "$repo_root"
if [ -s "$tmp/violations.txt" ]; then
  cat "$tmp/violations.txt" >&2
  echo "ORILUE_SQL_FIRST=FAIL" >&2
  exit 1
fi

# Fixtures negatives : chaque code doit etre atteignable.
expect_refused "projection-mismatch" "$adr" 's/columns: \[id, feed_id, published_at, title, url\]/columns: [id, feed_id, published_at, title, url, content]/'
expect_refused "write-outside-landing" "$app/pipeline.yaml" 's/INSERT INTO landing.miniflux_entries/INSERT INTO miniflux.entries/'
expect_refused "bad-secret-read" "$app/externalsecret.yaml" 's|key: pg-orilue|key: pg-miniflux|'
expect_refused "column-grant-mismatch" "$db/orilue-database.yaml" 's/GRANT SELECT (id, /GRANT SELECT (content, id, /'
expect_refused "bad-source-secret" "$app/sources.yaml" 's/key: vikunja-orilue-db/key: vikunja-postgresql-app/'
expect_refused "bad-source-secret" "$app/sources.yaml" 's/key: sparkyfitness-db-ca, property: ca\.crt/key: sparkyfitness-db-ca, property: ca.key/'
expect_refused "weak-source-tls" "$app/pipeline.yaml" 's|PGSSLMODE=verify-full PGSSLROOTCERT=/ca-vikunja|PGSSLMODE=require PGSSLROOTCERT=/ca-vikunja|'
expect_refused "no-egress-deny" "$app/networkpolicy.yaml" 's|cidr: 10.0.0.0/8|cidr: 192.0.2.0/24|'
expect_refused "mart-window-filter" "$app/pipeline.yaml" 's/ WHERE published_at >= now().*90 days//'
expect_refused "mart-window-filter" "$app/pipeline.yaml" 's/ AND published_at <= now()//'
expect_refused "mart-window-filter" "$app/pipeline.yaml" 's/GROUP BY 1, 2;/GROUP BY 1, 2 UNION ALL SELECT NULL, NULL, count(*), max(published_at) FROM landing.miniflux_entries WHERE TRUE OR published_at >= now() - interval '\''90 days'\'' AND published_at <= now() GROUP BY 1, 2;/'
expect_refused "mart-window-filter" "$app/pipeline.yaml" 's/GROUP BY 1, 2;/GROUP BY 1, 2\
        UNION ALL SELECT NULL, NULL, count(*), max(published_at) FROM landing.miniflux_entries WHERE TRUE OR published_at IS NOT NULL GROUP BY 1, 2;/'
# PLT-1003 : definition conforme en commentaire, vue executee non bornee sous identifiant quote.
expect_refused "mart-window-filter" "$app/pipeline.yaml" 's|^    CREATE OR REPLACE VIEW mart\.miniflux_daily .*|    /*\
&\
    */\
    CREATE OR REPLACE VIEW mart."miniflux_daily" AS SELECT date_trunc('\''day'\'', published_at), feed_id, count(*), max(published_at) FROM landing.miniflux_entries GROUP BY 1, 2;|'

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$0" || { echo "ORILUE_SQL_FIRST=FAIL reason=shellcheck" >&2; exit 1; }
fi

echo "ORILUE_SQL_FIRST=PASS (self-test ok, 4 sources in the contract)"
