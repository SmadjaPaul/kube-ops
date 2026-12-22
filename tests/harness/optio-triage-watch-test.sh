#!/usr/bin/env bash
# PLT-759 : contrat hors reseau de la veille du triage horaire d'Optio. Le script du CronJob est execute
# avec une fausse base ; la base doit admettre le pod et les alertes doivent lire ce CronJob.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
watch="$ROOT/k8s/applications/platform/optio/triage-watch.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

yq -r 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].command[2]' \
  "$watch" >"$tmp/watch.js"
sed -i.bak \
  -e 's#await import("./src/db/client.ts")#globalThis.fakeDb#' \
  -e 's#await import("drizzle-orm")#globalThis.fakeOrm#' "$tmp/watch.js"

cat >"$tmp/run.js" <<'JS'
const fs = require("node:fs");
globalThis.fakeOrm = { sql: (strings) => strings.join("?") };
globalThis.fakeDb = { db: { execute: async (query) => {
  if (process.env.CASE_BROKEN) throw new TypeError("db");
  if (query.includes("select state")) return process.env.CASE_LAST ? [{ state: process.env.CASE_LAST }] : [];
  return process.env.CASE_FRESH ? [{}] : [];
} } };
eval(fs.readFileSync(process.argv[2], "utf8"));
JS

# case_is <code attendu> <sortie attendue> <VAR=valeur>...
case_is() {
  local want="$1" line="$2" out rc=0
  shift 2
  out="$(env "$@" node "$tmp/run.js" "$tmp/watch.js" 2>&1)" || rc=$?
  [ "$rc" = "$want" ] || fail "$line : code $rc, $want attendu"
  [ "$out" = "$line" ] || fail "sortie '$out', '$line' attendue"
}

case_is 0 "TRIAGE_WATCH=PASS" CASE_LAST=completed CASE_FRESH=1
case_is 1 "TRIAGE_WATCH=FAIL reason=last_run_failed" CASE_LAST=failed CASE_FRESH=1
case_is 1 "TRIAGE_WATCH=FAIL reason=no_recent_success" CASE_LAST=completed
case_is 1 "TRIAGE_WATCH=FAIL reason=no_recent_success" CASE_LAST=
case_is 2 "TRIAGE_WATCH=BLOCKED TypeError" CASE_BROKEN=1

yq -e 'select(.kind == "CiliumNetworkPolicy" and .metadata.name == "pg-shared-homelab-optio")
  | .spec.ingress[].fromEndpoints[] | select(.matchLabels.app == "optio-triage-watch")' \
  "$ROOT/k8s/infrastructure/database/pg-shared-homelab/optio-database.yaml" >/dev/null ||
  fail "la base n'admet pas le pod optio-triage-watch"

# Veille et alertes vont ensemble : suspendue, aucune alerte ne la lit (sinon elle sonne) ; active, les deux
# alertes critiques la lisent.
rules="$ROOT/k8s/infrastructure/monitoring/prometheus-stack/optio-rules.yaml"
suspended="$(yq -r 'select(.kind == "CronJob") | .spec.suspend // false' "$watch")"
if [ "$suspended" = true ]; then
  if grep -q 'optio-triage-watch' "$rules"; then fail "veille suspendue mais une alerte la lit encore"; fi
else
  for alert in OptioTriageUnhealthy OptioTriageWatchAbsent; do
    yq -e ".spec.groups[].rules[] | select(.alert == \"$alert\" and .labels.severity == \"critical\")
      | .expr | test(\"cronjob=\\\"optio-triage-watch\\\"\")" "$rules" >/dev/null ||
      fail "$alert absente, non critique ou sans le CronJob de veille"
  done
fi

echo "PASS: veille du triage horaire Optio"
